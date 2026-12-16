# Cloudflare com Terraform

Esta pasta mantém sob Terraform os recursos Cloudflare usados pelo homelab, sem recriar o que já existe.

## Recursos declarados

- Cloudflare Tunnel existente (`cloudflare_zero_trust_tunnel_cloudflared`);
- configuração remota do Tunnel (`cloudflare_zero_trust_tunnel_cloudflared_config`);
- wildcard DNS `*.guiosoft.info` apontando para o Tunnel (`cloudflare_dns_record`);
- leitura do token do connector (`data.cloudflare_zero_trust_tunnel_cloudflared_token`).

A configuração remota do Tunnel mantém o fluxo:

```text
registry.guiosoft.info  -> http_status:404
firecrawl.guiosoft.info -> http_status:404
auth.guiosoft.info      -> http_status:404
grafana.guiosoft.info   -> http_status:404
hub.guiosoft.info       -> http_status:404
router.guiosoft.info    -> http_status:404
memory.guiosoft.info    -> http_status:404
*.guiosoft.info         -> var.cloudflare_tunnel_origin_url
fallback                -> http_status:404
```

As regras `http_status:404` dos hostnames LAN-only ficam **antes** do wildcard para que um Ingress no k3s nunca exponha esses serviços pela Internet. O acesso na LAN usa split-DNS do MikroTik direto ao Traefik.

Firecrawl é LAN-only desde 2026-09-14. A antiga aplicação Cloudflare Access e os Service Tokens de Hermes/OpenCode foram removidos; não há recursos nem outputs de Access neste diretório.

## Segurança

Nunca grave o API token em `.tf`, `.tfvars`, no repositório ou em arquivos versionados. Exporte-o somente no ambiente ou leia-o de um arquivo fora do repositório com permissão restrita, por exemplo `~/.config/cloudflare/api_token` (`600`):

```bash
export CLOUDFLARE_API_TOKEN="$(cat ~/.config/cloudflare/api_token)"
```

O token de IaC precisa somente de:

```text
Account permissions
  Cloudflare Tunnel              Edit

Zone permissions
  DNS                            Edit

Account resources
  Include -> somente o account do homelab

Zone resources
  Include -> guiosoft.info
```

A permissão de registros é **Zone → DNS → Edit**. Não confunda com **DNS Settings** (`Configurações de DNS`), que controla configurações da zona e não permite ler/editar registros DNS. Não são necessárias permissões de Access, nem `Cloudflare Tunnel: Read` separado (incluso em `Edit`).

Use TTL curto (por exemplo, 1–2 dias) ao criar um token só para uma janela de bootstrap/DR e revogue-o ao final. Para token operacional, prefira TTL finito com rotação. Client IP Address Filtering só deve ser usado se o IP público de saída for estável.

Valide a credencial sem imprimir o segredo:

```bash
test -n "${CLOUDFLARE_API_TOKEN:-}" || {
  echo "CLOUDFLARE_API_TOKEN não definido" >&2
  exit 1
}

curl -fsS \
  -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
  https://api.cloudflare.com/client/v4/user/tokens/verify
```

`terraform.tfvars`, state e diretórios `.terraform` já são ignorados pelo `.gitignore` do repositório.

### Estado Terraform é sensível

O output `tunnel_token` é marcado como `sensitive`, mas seu valor fica no state/output. Portanto:

- nunca versionar `terraform.tfstate`, backups de state ou planos;
- manter o state local com permissões restritas;
- tratar qualquer cópia/backup do state como segredo.

### Bootstrap em conta existente

No Cloudflare Dashboard, crie um **Custom API Token** com as permissões acima. Depois:

```bash
export CLOUDFLARE_API_TOKEN="$(cat ~/.config/cloudflare/api_token)"
make tf-cloudflare-discovery   # conta, zona, Tunnel e wildcard IDs; não imprime token
```

Preencha `terraform/cloudflare/terraform.tfvars` com os IDs descobertos e rode:

```bash
make tf-cloudflare-bootstrap   # init + import idempotente + plan
make tf-cloudflare-apply       # somente depois de revisar o plan
```

Ao final, revogue o token temporário se ele foi criado apenas para a janela de bootstrap.

## Preparação

```bash
cd terraform/cloudflare
cp terraform.tfvars.example terraform.tfvars
```

Preencha no arquivo local:

- `cloudflare_account_id`;
- `cloudflare_zone_id`;
- `cloudflare_tunnel_name`;
- `cloudflare_tunnel_id` e `cloudflare_wildcard_record_id` quando for adotar/importar recursos existentes.

Os IDs `cloudflare_tunnel_id` e `cloudflare_wildcard_record_id` são lidos apenas por `scripts/cloudflare-import.sh`; em conta nova podem ficar vazios. O ID do registro DNS é o ID do recurso na API, não o hostname.

## Regra principal de migração

**Nunca execute `terraform apply` antes de importar os recursos existentes e revisar um `terraform plan`.**

Terraform deve primeiro aprender que os recursos declarados correspondem aos recursos que já existem.

## Inicialização

```bash
terraform init
terraform fmt -check
terraform validate
```

## Import dos recursos existentes

Na conta atual, `make tf-cloudflare-bootstrap` executa os imports de forma idempotente. Os comandos manuais equivalentes são:

```bash
terraform import \
  cloudflare_zero_trust_tunnel_cloudflared.homelab \
  "${CLOUDFLARE_ACCOUNT_ID}/${CLOUDFLARE_TUNNEL_ID}"

terraform import \
  cloudflare_zero_trust_tunnel_cloudflared_config.homelab \
  "${CLOUDFLARE_ACCOUNT_ID}/${CLOUDFLARE_TUNNEL_ID}"

terraform import \
  cloudflare_dns_record.wildcard \
  "${CLOUDFLARE_ZONE_ID}/${CLOUDFLARE_WILDCARD_RECORD_ID}"
```

## Validação

Depois dos imports:

```bash
terraform plan
```

O objetivo é chegar a **zero mudanças inesperadas** para os recursos já importados.

Se o plano mostrar alteração de nome do Tunnel, configuração de ingress, conteúdo do wildcard, proxy ou TTL, não aplique. Ajuste primeiro a configuração Terraform para refletir o estado real desejado.

Os recursos existentes possuem `prevent_destroy = true` como proteção adicional contra destruição acidental.

## Próximos recursos

Outros registros DNS específicos podem ser importados individualmente. Não devemos importar toda a zona de uma vez; a migração continua incremental para manter rollback simples.

## Reconstrução em outro host

A Cloudflare não depende do host: Tunnel, ingress e wildcard já existem na conta. Reconstruir em outra máquina é **adotar** esses recursos e obter o token do connector — sem abrir o dashboard.

```bash
export CLOUDFLARE_API_TOKEN="$(cat ~/.config/cloudflare/api_token)"
make tf-cloudflare-discovery        # account/zone/tunnel/record ids (não imprime token)
# preencha terraform.tfvars com os ids; o token nunca entra em arquivo
make tf-cloudflare-bootstrap        # init + import idempotente + plan
make tf-cloudflare-apply            # só se o plan mostrar mudanças desejadas
make tf-cloudflare-token            # token do connector, para o Secret do cloudflared
```

Validação depois do apply:

```bash
for host in naoexiste registry firecrawl auth grafana hub router memory; do
  printf '%-28s %s\n' "${host}.guiosoft.info" \
    "$(curl -s -o /dev/null -w '%{http_code}' "https://${host}.guiosoft.info")"
done
# 404 em todos = bloqueio LAN-only ativo (e fallback do domínio inexistente)
```

O bloqueio LAN-only de `registry`, `firecrawl`, `auth`, `grafana`, `hub`, `router` e `memory` mora no ingress do Tunnel (Terraform), não em Access.

O `make tf-cloudflare-discovery` lista os registros DNS desses hostnames LAN-only. Registro que aparecer ali é drift manual (não é gerenciado pelo Terraform): apague no dashboard se o split-DNS já resolve pela LAN, ou deixe com o mesmo conteúdo do wildcard.

O state é local e ignorado pelo git: em host novo **não copie** `terraform.tfstate`, rode o `import` — assim o state passa a descrever a conta real, e não um snapshot antigo.

Conta nova, sem Tunnel existente: deixe `cloudflare_tunnel_id` e `cloudflare_wildcard_record_id` vazios, rode `make tf-cloudflare-init`, `make tf-cloudflare-plan` e `make tf-cloudflare-apply` (sem o `import`, que exige recursos existentes). O apply cria Tunnel, configuração e wildcard; `make tf-cloudflare-token` entrega o token para o primeiro host.

O que o Terraform **não** cobre e continua manual: split-DNS no MikroTik, certificados mkcert, Secrets do Kubernetes e os Ingress de cada aplicação.

## Fontes

- Cloudflare API Tokens / criação, TTL e Client IP filtering: https://developers.cloudflare.com/fundamentals/api/get-started/create-token/
- Cloudflare API token permissions: https://developers.cloudflare.com/fundamentals/api/reference/permissions/
- Cloudflare Tunnel via API / permissões: https://developers.cloudflare.com/cloudflare-one/networks/connectors/cloudflare-tunnel/get-started/create-remote-tunnel-api/
- Cloudflare Tunnel tokens e permissões: https://developers.cloudflare.com/tunnel/reference/tunnel-tokens/
- Cloudflare Terraform Provider v5.24: https://developers.cloudflare.com/api/terraform/
- Cloudflare provider `cloudflare_zero_trust_tunnel_cloudflared`: https://registry.terraform.io/providers/cloudflare/cloudflare/latest/docs/resources/zero_trust_tunnel_cloudflared
- Cloudflare provider `cloudflare_zero_trust_tunnel_cloudflared_config`: https://registry.terraform.io/providers/cloudflare/cloudflare/latest/docs/resources/zero_trust_tunnel_cloudflared_config
- Cloudflare provider `cloudflare_dns_record`: https://registry.terraform.io/providers/cloudflare/cloudflare/latest/docs/resources/dns_record
