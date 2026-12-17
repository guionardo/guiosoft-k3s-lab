# Estado atual e decisões de escopo

Atualizado em 2026-12-17 após a publicação dos serviços de IA no namespace `ai` (portal, OmniRoute, memória compartilhada, Firecrawl no catálogo/status, observabilidade/DR e subnet router Tailscale). A validação externa do acesso pelo tailnet (rota/Split DNS) e a execução completa do backup Restic→R2/rehearsal DR dos PVCs de `ai` permanecem pendentes. A atualização anterior (2026-11-06) cobriu a publicação do registry OCI LAN-only (Zot).

## Host

- Debian 13 (trixie)
- Intel Core i5-8500, 6 cores
- 16 GB RAM
- K3s `v1.36.4+k3s1` single-node operacional
- Docker preservado temporariamente para rollback de workloads antigos, sem Firecrawl ativo
- `cloudflared.service` parado e desabilitado após cutover para Kubernetes; instalação/configuração local preservadas temporariamente como rollback
- Tailscale instalado como subnet router (`tailscale0`, `192.168.88.0/24`), backend `Running`; instalação/firewall aplicados, validação externa de rota/Split DNS pendente
- NFS/RPC, PCP e Cockpit desabilitados
- Avahi mantido deliberadamente por enquanto
- política nftables dedicada `inet guiosoft_host` ativa; regra `tailscale0` confirmada em trial, revalidação após reboot pendente

## Cluster K3s

O cluster está operacional com node `guiosoft-info` em estado `Ready`, CoreDNS, metrics-server, local-path-provisioner, Traefik/ServiceLB e os workloads atuais saudáveis.

O `kubectl` administrativo funciona sem `sudo`. O target `make kubeconfig-external` gera kubeconfig com o `InternalIP` do node (`192.168.88.9`) e o acesso a partir de outra máquina da LAN já foi validado.

O local-path provisioner grava fisicamente abaixo de:

```text
/mnt/store1/k3s/local-path
```

## GitOps com Flux

O Flux v2.9.5 foi adotado como controlador GitOps e o bootstrap no GitHub foi concluído no path:

```text
clusters/guiosoft-info
```

O acesso runtime do Flux ao repositório usa SSH/deploy key. O `flux-system` reconcilia sua própria configuração a partir da branch `main`.

As principais áreas atualmente sob Flux são:

- `cloudflared`, com namespace e Secret SOPS independentes;
- Firecrawl, com namespace e Secret SOPS independentes;
- stack de observabilidade via HelmRelease.

A reconciliação do `cloudflared` segue:

```text
cloudflare-namespace
        ↓
cloudflare-secrets
        ↓
cloudflared
```

A identidade privada age usada pelo Flux permanece fora do Git e é disponibilizada como Secret runtime `sops-age` no namespace `flux-system`. O manifesto `cloudflared-token.sops.yaml` mantém `apiVersion`, `kind` e `metadata` em claro e cifra apenas `data`.

Em 2026-09-14 foi executado um teste real de recuperação: o Secret `cloudflared-tunnel-token` foi apagado manualmente, `cloudflare-secrets` foi reconciliado e o Secret foi recriado a partir do Git cifrado. O Tunnel permaneceu operacional e `https://k3s-test.guiosoft.info/` respondeu HTTP 200 após a recuperação.

Esse teste valida a cadeia:

```text
Git cifrado -> Flux -> SOPS/age -> Kubernetes Secret -> workload operacional
```

O Firecrawl também está sob Flux e já teve self-healing validado após drift controlado de réplicas.

A observabilidade foi adotada a partir dos releases Helm existentes, sem recriação deliberada. A ordem foi:

```text
Alloy -> OpenTelemetry Collector -> Tempo -> Loki -> kube-prometheus-stack
```

Os cinco HelmReleases estão ativos (`suspend: false`) e foram validados individualmente com `Ready=True`, preservando releases, versões, workloads e PVCs existentes.

A validação funcional continuou cobrindo:

```text
app -> OpenTelemetry Collector -> Tempo
app logs -> Alloy -> Loki
Prometheus -> targets/métricas/alertas
Grafana -> Prometheus/Tempo/Loki
```

## Cloudflare Tunnel no Kubernetes

O connector do Cloudflare Tunnel foi migrado do host para o namespace `cloudflare` no K3s e agora é reconciliado pelo Flux.

Estado atual:

- Deployment `cloudflared` com 2 réplicas;
- imagem `cloudflare/cloudflared:2026.9.1`;
- token do Tunnel armazenado como Kubernetes Secret cifrado no Git com SOPS + age;
- namespace, Secret e workload reconciliados pelo Flux;
- `/ready` usado por readiness/liveness probes;
- endpoint `/metrics` exposto por Service `cloudflared-metrics` e selecionado por `ServiceMonitor`;
- ServiceAccount token não é montado no Pod;
- filesystem do container é read-only, sem privilege escalation e com capabilities removidas;
- duas réplicas fornecem redundância de processo/Pod, mas não de node enquanto o cluster permanecer single-node.

Durante o cutover, o origin remoto do wildcard deixou de usar loopback e passou a ser acessível tanto pelo connector antigo do host quanto pelos Pods:

```text
*.guiosoft.info -> Cloudflare Tunnel -> http://192.168.88.9:80 -> Traefik
```

A mudança foi aplicada isoladamente via Terraform e validada ainda com o connector systemd ativo. Em seguida, o connector Kubernetes foi iniciado em paralelo, registrou quatro conexões QUIC saudáveis, recebeu a configuração remota e passou nos connectivity pre-checks. Só então o serviço systemd foi parado/desabilitado.

Após o cutover exclusivo para Kubernetes foram validados repetidamente:

```text
k3s-test público     -> HTTP 200
Firecrawl público    -> HTTP 404
Firecrawl LAN        -> HTTP 200
```

A unidade/configuração antiga do host não foi removida ainda. O rollback imediato durante a janela de observação é:

```bash
sudo systemctl enable --now cloudflared
```

## Workloads

### Firecrawl

O Firecrawl é o primeiro workload real migrado para K3s. Os cinco componentes estão em execução:

- API;
- PostgreSQL/NuQ;
- Playwright;
- RabbitMQ;
- Redis.

As imagens estão pinadas por digest. No perfil atual PostgreSQL/NuQ, Redis e RabbitMQ são deliberadamente efêmeros via `emptyDir` e não existem PVCs Firecrawl.

A antiga stack Docker Compose está parada; containers e volumes foram preservados apenas durante a janela de rollback.

O acesso é LAN-only via split-horizon DNS no MikroTik:

```text
firecrawl.guiosoft.info -> 192.168.88.9
```

Hermes e OpenCode/MCP foram validados consumindo esse caminho interno.

No Cloudflare Tunnel existe uma regra explícita anterior ao wildcard:

```text
firecrawl.guiosoft.info -> http_status:404
```

Assim, o hostname continua utilizável na LAN, mas é bloqueado na rota pública. A antiga aplicação Cloudflare Access e os Service Tokens Hermes/OpenCode foram removidos declarativamente.

### Serviços de IA (namespace `ai`)

O namespace `ai` roda o portal `hub.guiosoft.info`, o OmniRoute em `router.guiosoft.info` (API OpenAI-compatible `/v1`, dashboard, MCP Streamable HTTP `/api/mcp/stream` e Redis interno), o `mcp-memory-service` em `memory.guiosoft.info` (MCP `/mcp`, REST `/api`, dashboard e SQLite-vec) e integra o Firecrawl no catálogo/status via Probe. Todos são LAN-only (split-DNS no MikroTik + regra `http_status:404` no Tunnel + TLS mkcert), com acesso remoto previsto via Tailscale.

Estado principal:

- Deployments `ai-hub` (nginx + sidecar de status), `memory`, `omniroute` e `redis` saudáveis; PVCs `memory-data` (5Gi), `omniroute-data` (10Gi) e `redis-data` (1Gi) `Bound`;
- catálogo/prompts em `kubernetes/apps/ai/hub/catalog.yaml` com geração versionada (`index.html`, `catalog.json`); portal inclui prompts de setup para OmniRoute, Firecrawl e memória;
- Probes `ai-hub`, `ai-router`, `ai-memory` e `ai-firecrawl`; PrometheusRule `ai-services` com 5 alertas; dashboard Grafana versionado **AI Services - Homelab**; logs do namespace `ai` no Loki;
- Secrets SOPS `kubernetes/secrets/ai/memory-secrets.sops.yaml` e `omniroute-secrets.sops.yaml`; certificados mkcert `hub-tls`, `router-tls` e `memory-tls` criados manualmente no namespace `ai` (fora do Git);
- `memory-data` e `omniroute-data` incluídos no snapshot Restic de PVs e no recovery set de DR; round-trip Restic local validado; restore real R2/rehearsal isolado ainda pendente;
- Tailscale subnet router instalado e ativo; regra `tailscale0` aplicada e confirmada no firewall, com o timer de rollback encerrado. Falta validar rota/Split DNS e acesso externo real; o OmniRoute mantém a configuração de MCP no SQLite do PVC (reabilitar `mcpEnabled=true`/`streamable-http` após restore antigo).

Runbook operacional, APIs, credenciais, adição de serviço ao catálogo e checklist de reconstrução: `docs/ai-services.md`.

### Registry OCI (LAN-only)

O registry OCI roda no namespace `registry`: Deployment `zot` (Zot v2.1.22 pinado por digest), Service `zot` na porta 5000 e Ingress `registry.guiosoft.info` via Traefik com o certificado autoassinado padrão, pinado ao entrypoint `websecure`. É reconciliado pelo Flux na cadeia `registry-namespace -> registry-secrets -> registry`.

| Workload | PVC | Classificação |
| --- | --- | --- |
| `zot` (ns `registry`) | `registry-data`, 20Gi `local-path` | **cache descartável** — fora do snapshot de PVs; imagens são reconstruídas do git e reenviadas por push |

A autenticação usa htpasswd (`pusher`/`puller`) com Secret cifrado via SOPS + age. A retenção mantém as 10 tags pushed mais recentes por repositório, com GC a cada 24h, e a PrometheusRule `registry/registry-storage` alerta com menos de 15% livre em `/mnt/store1`.

Como o Firecrawl, o hostname é LAN-only: a regra de bloqueio no Tunnel está declarada no Terraform (**pendente de apply**) e hoje a rota pública já responde `404` no Traefik por causa do pin `websecure`. O split-DNS `registry.guiosoft.info -> 192.168.88.9` está configurado no MikroTik e o playbook do k3s foi executado no host, de modo que o containerd do nó confia no registry e pods puxam imagens dele. Dívida registrada: o `puller` consegue push (o zot não impõe separação leitura/escrita). Operação e diagnóstico em `docs/registry.md`.

### Lab e observabilidade

O namespace `lab` mantém o workload `k3s-test` e a aplicação Go instrumentada com OpenTelemetry.

A observabilidade inclui:

- Prometheus / Alertmanager / Grafana;
- Tempo;
- OpenTelemetry Collector;
- Loki;
- Grafana Alloy;
- node-exporter;
- métricas customizadas, traces distribuídos, logs correlacionados e alertas validados.

A stack de observabilidade agora também está sob reconciliação GitOps por Flux via HelmRelease. As versões adotadas foram preservadas:

```text
kube-prometheus-stack 89.2.0
tempo 2.2.3
opentelemetry-collector 0.172.1
loki 18.5.0
alloy 1.12.1
```

Um incident drill controlado já confirmou o fluxo de detecção, correlação e recuperação.

## Cloudflare

A infraestrutura Cloudflare relevante está sob Terraform. O Tunnel é remotamente gerenciado e sua regra geral atual é:

```text
*.guiosoft.info -> http://192.168.88.9:80
```

O wildcard permite que Ingresses Kubernetes publicados explicitamente sejam alcançados pelo Tunnel. Hostnames sem Ingress retornam 404 no Traefik.

Workloads classificados como LAN-only e cobertos pelo wildcard devem possuir regra explícita de bloqueio no Tunnel antes do wildcard, como já ocorre com o Firecrawl.

## Firewall e hardening

A superfície do host foi classificada antes de aplicar qualquer default-deny. O MikroTik possui somente a regra padrão de `srcnat masquerade` e nenhum `dstnat`/port-forward direto para `192.168.88.9`.

A política do host usa uma tabela nftables isolada:

```text
table inet guiosoft_host
```

Ela possui hook apenas em `INPUT`, não executa `flush ruleset` e não toma posse das chains/tabelas de FORWARD/NAT gerenciadas por K3s, Flannel ou Docker.

A política atual:

- aceita loopback;
- aceita conexões `established,related`;
- descarta estado inválido;
- preserva ICMP/ICMPv6 e DHCP;
- permite `22`, `80`, `443` e `6443/TCP` pela LAN `192.168.88.0/24`;
- permite `tailscale0` de `100.64.0.0/10` nas mesmas portas administrativas (22, 80, 443, 6443);
- mantém mDNS 5353 para Avahi;
- confia nas interfaces `cni0` e `flannel.1` para tráfego local do cluster;
- mantém 8472/UDP fechado para a LAN enquanto o cluster for single-node;
- aplica `policy drop` ao restante do INPUT.

A persistência usa `guiosoft-host-firewall.service`, separado do `nftables.service` global. Um reboot real confirmou carregamento correto da policy e preservação de SSH LAN, kubeconfig externo, K3s, workloads, Firecrawl e Cloudflare Tunnel.

## Backup e DR

O K3s possui backup local verificável do SQLite + server token, timer systemd e retenção. A cadeia off-host usa Restic para Cloudflare R2, com `restic check` e rehearsal isolado de restore já validados. Os PVCs `ai/memory-data` e `ai/omniroute-data` estão no snapshot de PVs e no recovery set de DR; `ai/redis-data` é cache descartável (fora do recovery set isolado). A execução real Restic→R2/rehearsal com os novos PVCs ainda precisa ser exercitada em janela com root/host DR.

O restore destrutivo possui guards explícitos e só é permitido em host marcado como alvo DR. Um teste completo em segundo host/VM continua adiado até existir recurso disponível.

A identidade privada age passa a ser ainda mais crítica porque é necessária também para o Flux reconstruir secrets SOPS. Uma cópia off-host independente dessa identidade continua pendente na fase de DR.

## Secrets

SOPS + age estão configurados. A identidade privada age permanece fora do repositório e `.sops.yaml` contém somente o recipient público. O fluxo encrypt/decrypt e aplicação de Kubernetes Secret cifrado foi validado.

O token do Cloudflare Tunnel segue o mesmo padrão e está integrado ao Flux. O teste de exclusão e recriação do Secret confirmou que o cluster consegue recuperar o credential a partir do Git cifrado desde que a identidade privada age esteja disponível no `flux-system`.

## Próximos passos

1. validar o acesso externo via Tailscale (rota `192.168.88.0/24`, Split DNS `guiosoft.info -> 192.168.88.1`, `dig`/`curl` dos hostnames e `404` público sem Tailscale) e revalidar o firewall após reboot com a regra `tailscale0`;
2. executar o backup Restic→R2 real e o rehearsal DR isolado incluindo `ai/memory-data` e `ai/omniroute-data` (janela com root/host DR);
3. tornar reproduzível o bootstrap do Secret runtime `sops-age` após a instalação do Flux;
4. criar uma cópia off-host independente da identidade privada age;
5. remover o runtime antigo do Firecrawl somente após encerrar sua janela de rollback;
6. pinçar `cloudflared` também por digest após registrar o `imageID` validado em runtime;
7. revisar consumo da observabilidade após período maior de retenção/carga;
8. revisar o script legado `scripts/firecrawl-k8s.sh` que ainda espera rota pública `200` (o fluxo atual é LAN-only).
