# Serviços de IA privados no K3s: portal, roteador e memória para agentes

Depois de levar observabilidade, GitOps, backup e o Firecrawl para o K3s, faltava uma camada para o uso cotidiano de agentes de IA. Cada ferramenta guardava sua própria configuração de modelos e memória, e o Firecrawl aparecia como um caso isolado. Faltava um lugar comum para descobrir serviços, saber como configurá-los e compartilhar capacidades sem expor nada na Internet.

Neste artigo mostro o que foi construído no namespace `ai`: um portal estático que ensina agentes a configurar cada serviço, o OmniRoute como gateway OpenAI-compatible, o `mcp-memory-service` para memória compartilhada e a inclusão do Firecrawl no mesmo catálogo e status. Também registro as decisões, os testes realizados e os ajustes que só apareceram durante a operação — inclusive os que ainda não foram validados por completo.

## Qual problema essa camada resolve?

Ferramentas de IA com suporte a MCP (Model Context Protocol) podem conversar com servidores que expõem ferramentas, recursos e prompts. Mas cada cliente precisa saber onde estão esses servidores, qual transporte usar, como autenticar e como validar a conexão. Copiar instruções separadas para cada máquina funciona até o dia em que um endereço muda.

Do lado dos modelos, é comum cada agente guardar uma chave de provedor diferente. Isso dificulta trocar de provedor, acompanhar consumo e respeitar limites de uso. Um gateway OpenAI-compatible centraliza essa relação: o cliente fala com uma única API `/v1` e o roteador encaminha a requisição ao provedor configurado.

A memória compartilhada resolve outro problema: decisões, fatos e preferências não ficam presos a uma sessão ou a um computador. Um servidor MCP com banco vetorial permite gravar uma informação por um agente e recuperá-la por outro, usando busca semântica.

A restrição principal era de exposição. Esses serviços guardam chaves de provedores e dados de memória. Eles não deveriam ficar abertos na Internet nem depender de um provedor de identidade dedicado nesta etapa. A escolha foi mantê-los acessíveis apenas na LAN e, quando necessário, pelo tailnet via Tailscale.

## Arquitetura

O namespace `ai` reúne o portal, o OmniRoute com seu Redis interno e o serviço de memória. O Firecrawl permanece no namespace `firecrawl`, sem migração de dados, mas aparece no catálogo e no status do portal.

```mermaid
flowchart LR
    LAN["LAN 192.168.88.0/24"] --> DNS["MikroTik split-DNS"]
    EXT["Fora da LAN"] -->|Tailscale subnet router| TS["tailscale0"]
    DNS --> TR["Traefik websecure"]
    TS --> TR
    TR --> HUB["hub.guiosoft.info"]
    TR --> RTR["router.guiosoft.info"]
    TR --> MEM["memory.guiosoft.info"]
    TR --> FC["firecrawl.guiosoft.info"]
    subgraph AI["namespace ai"]
      HUB
      RTR
      MEM
    end
    subgraph FCN["namespace firecrawl"]
      FC
    end
    HUB -.->|status.json| PROM["Prometheus / blackbox"]
```

Os hostnames seguem o padrão LAN-only já usado no laboratório: split-DNS no MikroTik aponta `hub`, `router`, `memory` e `firecrawl` `.guiosoft.info` para `192.168.88.9`; o Ingress do Traefik usa certificados `mkcert`; e o Cloudflare Tunnel devolve `http_status:404` antes do wildcard público.

| Serviço | Endpoint | Autenticação | Persistência |
| --- | --- | --- | --- |
| AI Hub | `https://hub.guiosoft.info` | nenhuma (LAN/tailnet) | catálogo no Git; `status.json` em `emptyDir` |
| OmniRoute | `https://router.guiosoft.info` (`/v1`, dashboard, MCP) | API key por consumidor; login de admin | PVC `omniroute-data` + Redis interno |
| Memória | `https://memory.guiosoft.info` (`/mcp`, `/api`, dashboard) | API key Bearer/X-API-Key | PVC `memory-data` com SQLite-vec |
| Firecrawl | `http://firecrawl.guiosoft.info` | sem API key no perfil atual | namespace e stack existentes |

## Decisões que moldaram o desenho

**Portal estático, sem estado de aplicação.** O catálogo fica em `catalog.yaml` no repositório e um script gera `index.html` e `catalog.json`. O HTML é servido por nginx unprivileged pinado por digest, sem banco nem escrita em runtime. Um sidecar em Python consulta os Probes do Prometheus e grava `status.json` a cada minuto. Se o Prometheus falhar, o portal continua respondendo e o status fica `unknown`; nenhum segredo entra no catálogo.

**Um único hostname e uma única porta para o OmniRoute.** Dashboard e `/v1` convivem em `router.guiosoft.info` na porta `20128`; o WebSocket auxiliar fica em loopback. O Redis interno atende rate limit e estado. O `REQUIRE_API_KEY=true` garante que chamadas de inferência sem credencial recebam `401`.

**MCP no OmniRoute é separado da API de modelos.** O endpoint MCP Streamable HTTP fica em `/api/mcp/stream`; `/v1` é apenas a API OpenAI-compatible. A configuração `mcpEnabled=true`/`mcpTransport=streamable-http` fica persistida no SQLite do PVC, fora do Git. Isso precisa entrar no runbook de restauração: um backup antigo pode voltar com o MCP desabilitado.

**Memória com embeddings locais.** O `mcp-memory-service` roda com SQLite-vec em um PVC de 5 GiB e embeddings locais ONNX (`all-MiniLM-L6-v2`). A decisão foi tomada por medição, não por preferência: o serviço consumiu cerca de 261 MiB em operação e cerca de 266 MiB de pico neste ambiente, um custo compatível com o nó. OAuth, mDNS e acesso anônimo ficaram desligados.

**Chaves manuais em SOPS.** Chaves de provedores, segredos do OmniRoute e a API key da memória ficam em Secrets SOPS+age em `kubernetes/secrets/ai/`. Os consumidores recebem suas credenciais fora do Git e do portal. O `INITIAL_PASSWORD` do OmniRoute só semeia o hash na primeira inicialização; não existe senha padrão utilizável.

**Firecrawl fora do namespace `ai`.** Mover o Firecrawl exigiria lidar com sua stack existente sem ganho imediato. Ele foi incluído no catálogo, no status e nos prompts do portal como um serviço de IA em outro namespace — decisão que mantém o escopo da migração sob controle.

**Tailscale em vez de WireGuard no MikroTik.** O roteador é um hEX lite com RouterOS 6.49.23, sem WireGuard e atrás de NAT duplo. O host Debian já tem `/dev/net/tun`, então o Tailscale atua como subnet router para `192.168.88.0/24`. O preflight do Ansible, que antes exigia ausência de `tailscale0`, passou a validar o TUN, o serviço e o backend. O firewall do host libera `tailscale0` de `100.64.0.0/10` apenas nas portas administrativas (22, 80, 443 e 6443).

## O caminho de implantação

O trabalho foi dividido em fases com validação e rollback antes de avançar:

1. decisões registradas em ADR e roteiro versionados;
2. fundação do namespace `ai` com Flux (`ai-namespace` → `ai-secrets` → `ai-apps`) e o portal;
3. OmniRoute, Redis, Secrets SOPS, Ingress, Probe e catálogo;
4. `mcp-memory-service`, migração best-effort de 45 memórias do Memento e validações de escrita, leitura e persistência;
5. entrada completa do Firecrawl no catálogo e no status;
6. dashboard Grafana, regras de alerta, coleta de logs no Loki e inclusão dos PVCs no backup/DR;
7. Tailscale, firewall e documentação de rede;
8. fechamento com `docs/ai-services.md`, targets de status/validação e checklist de reconstrução.

Cada etapa foi testada separadamente. A validação incluía `make ai-hub-test`, `make ai-router-test` e `make ai-memory-test`, além de `make ai-validate`, que hoje roda 20 testes offline e confere catálogo, Ingress, regras `404` no Terraform, Probes e manifests.

## Evidências observadas

No estado validado em 16 e 17 de dezembro de 2026:

- `status.json` retornava `up` para `hub`, `router`, `memory` e `firecrawl`;
- `ai-hub`, `memory`, `omniroute` e `redis` estavam `1/1`, com Pods `Running` sem restarts; os três PVCs estavam `Bound`;
- OmniRoute respondia `401` sem chave em `/v1/models` e `/v1/chat/completions`; com a chave correta, `/v1/models` retornou 200 e o chat retornou `choices`; o endpoint MCP expunha 110 ferramentas `omniroute_*`;
- a memória respondia `200` em `/api/health`, negava `/mcp` e `/api` sem chave com `401`, completava `initialize`/`tools/list` com 27 ferramentas e passava por um round-trip `memory_store` → `memory_search` com limpeza posterior;
- a memória sobreviveu a um restart do Pod; a migração do Memento terminou com 45 memórias de 45;
- o dashboard **AI Services - Homelab** foi carregado no Grafana e as cinco regras da PrometheusRule foram validadas, incluindo um teste com Probe temporário que disparou e resolveu o alerta;
- o backup consistente incluiu um snapshot de PV contendo `ai/memory-data` e `ai/omniroute-data`; o `restic check` não encontrou erros.

As medições de memória também orientaram os limites: o OmniRoute teve pico aproximado de 675 MiB antes de ajustar o heap e cerca de 579 MiB depois, com `OMNIROUTE_MEMORY_MB=1024`, `NODE_OPTIONS=--max-old-space-size=1024`, request de 512 MiB e limite de 2 GiB. O serviço de memória ficou com limite de 1 GiB.

## O que deu errado e o que mudou

O caminho teve correções importantes que valem registro.

**Firecrawl MCP e o cache do npx.** O comando `npx -y firecrawl-mcp` colidia no cache do npm quando várias sessões iniciavam ao mesmo tempo (`ENOTEMPTY ... rename`). A correção foi instalar `firecrawl-mcp@3.43.1` de forma fixa e usar o binário absoluto no cliente, mantendo `FIRECRAWL_API_URL` apontando para a instância self-hosted. O exemplo antigo também saiu do catálogo.

**O MCP do OmniRoute não estava em `/v1`.** A API OpenAI-compatible e o MCP são superfícies diferentes. O endpoint correto é `/api/mcp/stream`, e o servidor precisava ser habilitado em runtime; a configuração persistiu no SQLite. Depois de restaurar um PVC antigo, é preciso reabilitar o MCP ou refazer o `PATCH /api/settings`.

**A chave da memória.** Não existe valor default: a chave é o `MCP_API_KEY` do Secret `memory-secrets`. Para desenvolvedores na LAN, o prompt do portal inclui um comando SSH que extrai o valor do SOPS no host sem imprimir no terminal; a variável do cliente é `MEMORY_API_KEY`, usada como `{env:MEMORY_API_KEY}` no OpenCode. O desenho atual usa uma chave de serviço compartilhada; se for necessária revogação individual por consumidor, será preciso adicionar um proxy ou instâncias separadas.

**Tailscale: API token não é node auth key.** A primeira tentativa falhou com `key cannot be used for node auth`. O valor era um API access token (`tskey-api-...`), não uma auth key de nó (`tskey-auth-...`). O papel Ansible passou a validar o prefixo antes de chamar `tailscale up`, a usar um arquivo temporário root-only em vez de passar a chave no argumento e a exibir o erro sanitizado. O firewall foi aplicado em trial com rollback automático de cinco minutos e confirmado antes do prazo.

**Backup: lock stale, retenção ausente e agrupamento errado.** O teste de backup expôs um lock do Restic de setembro que bloqueava `forget --prune`, fazendo o R2 acumular cerca de 18 GiB. Além disso, os snapshots de PVs (`k3s-persistent-volumes`) não tinham retenção em nenhum script, e o `restic forget` sem `--group-by host,tags` mantinha cada archive diário em um grupo próprio. As correções: `restic unlock` antes das operações, retenção `7 daily / 4 weekly / 2 monthly` para control plane e `4 weekly / 2 monthly` para PVs, um único `restic prune` semanal e `HOME=/root` nos services. O repositório caiu para 5,37 GiB em 361 objetos (14 snapshots), confirmado por listagem direta no bucket; o dashboard do R2 ainda mostrava o valor antigo por defasagem das métricas agregadas.

## Operação e rotação

O runbook completo está em `docs/ai-services.md`. Os comandos mais usados no host são:

```bash
make ai-validate        # validação offline: testes, manifests, catálogo x Ingress/Terraform/Probes
make ai-status          # deployments, pods, PVCs, Ingress, Probes, Flux e Firecrawl
make ai-hub-test        # status.json, scrape Firecrawl e bloqueio público
make ai-router-test     # requer OMNIROUTE_API_KEY
make ai-memory-test     # requer MEMORY_API_KEY
make backup-run         # backup local + envio ao R2
make restic-r2-check    # integridade do repositório remoto
make restic-r2-maintenance # retenção/prune/check manuais
make dr-readiness       # auditoria read-only de DR
```

Para rotacionar uma chave, edite o Secret SOPS correspondente, reconcilie `ai-secrets` e reinicie o Deployment. No OmniRoute, **não altere `STORAGE_ENCRYPTION_KEY` sem planejar a perda das conexões de provider salvas no SQLite**. Na memória, a rotação de `MCP_API_KEY` exige atualizar `MEMORY_API_KEY` em todos os consumidores. O portal em si não guarda credenciais: ele apenas contém catálogo, exemplos e prompts.

## Limites e o que ainda não estava validado

O desenho tem limites explícitos. O acesso LAN-only não substitui autenticação por usuário; o Firecrawl, por exemplo, está sem API key no perfil atual e depende da fronteira de rede. O OmniRoute e a memória são single-writer sobre SQLite e rodam com uma réplica `Recreate`; não há alta disponibilidade. O OmniRoute depende das chaves e dos termos de uso dos provedores configurados.

No fechamento deste texto, a validação externa real do Tailscale de fora da LAN (rota aprovada, Split DNS e `dig`/`curl` dos hostnames), o restore direcionado dos bancos de `ai` a partir do R2 e o onboarding completo em um cliente limpo usando somente os prompts do portal ainda estavam pendentes. O rehearsal de DR em host isolado e a revalidação do firewall com `tailscale0` após reboot também não haviam sido executados. O artigo distingue esses pontos do que foi efetivamente testado.

O maior aprendizado foi que “serviço no ar” é só o começo. Catálogo e status ajudam o próximo agente a se integrar, mas a plataforma só fica confiável quando cada credencial, configuração persistida e volume tem um caminho de rotação, backup e restauração — e quando os limites do que foi validado estão escritos.

## Referências

- [Runbook dos serviços de IA](https://github.com/guionardo/guiosoft-k3s-lab/blob/main/docs/ai-services.md)
- [ADR — Serviços de IA privados no homelab](https://github.com/guionardo/guiosoft-k3s-lab/blob/main/docs/adr/ADR-ai-services-private-platform.md)
- [Roteiro de implementação](https://github.com/guionardo/guiosoft-k3s-lab/blob/main/docs/superpowers/specs/2026-12-16-ai-services-platform-design.md)
- [OmniRoute](https://github.com/cheaper-inference/OmniRoute)
- [mcp-memory-service](https://github.com/doobidoo/mcp-memory-service)
- [Model Context Protocol](https://modelcontextprotocol.io/)
- [Tailscale subnet routers](https://tailscale.com/kb/1019/subnets)
- [SOPS](https://getsops.io/) e [Flux](https://fluxcd.io/)
- [Firecrawl](https://docs.firecrawl.dev/)
