# Serviços de IA no K3s — roteiro

Data: 2026-12-16
Status: aguardando aprovação
ADR relacionado: [`docs/adr/ADR-ai-services-private-platform.md`](../../adr/ADR-ai-services-private-platform.md)

## Intenção

Reunir num namespace `ai` os serviços que sustentam agentes na LAN — roteador de
modelos, serviço de memória e um portal que explica como configurá-los — junto
do Firecrawl que já existe, sem transformar o cluster numa vitrine pública.

O portal (`hub.guiosoft.info`) é a interface de integração: um agente numa
máquina da LAN (ou remota, via Tailscale) descobre os serviços, lê instruções
de configuração e testa o próprio acesso; você lê o mesmo catálogo com o status
atual de cada serviço. Nenhum segredo mora no portal.

## Decisões já tomadas

| # | Decisão | Consequência |
|---|---|---|
| D1 | Novo namespace `ai` para OmniRoute, memory e portal. Firecrawl **permanece** em `firecrawl` (sem migração de PVC/Postgres). | Catálogo trata Firecrawl como serviço de IA mesmo em outro namespace; migração futura só com plano de cópia de dados. |
| D2 | Hostnames: `hub.guiosoft.info`, `router.guiosoft.info`, `memory.guiosoft.info`. Todos LAN-only. | Split-DNS no MikroTik → `192.168.88.9`; Ingress Traefik `websecure` com mkcert; regra `http_status:404` antes do wildcard no Terraform. Nada de Cloudflare Access. |
| D3 | Portal estático (nginx unprivileged), gerado de um catálogo YAML no Git para HTML + `catalog.json`. | Sem banco/escrita em runtime; locks/push = PR + Flux; página nunca contém segredos. |
| D4 | Status ao vivo desde a v1, por sidecar que consulta o Prometheus in-cluster a cada ~60 s e escreve `status.json` em `emptyDir`; a página lê da mesma origem. | Sem RBAC novo nem exposição do Prometheus; arquivo ausente/Falha do Prometheus ⇒ status "desconhecido", portal continua servindo. |
| D5 | OmniRoute (`cheaper-inference/OmniRoute`) como gateway OpenAI-compatible, com Redis e volume persistente. `REQUIRE_API_KEY=true`. | Chaves de provedores e API keys dos consumidores em Secret SOPS+age; portas 20128 (dashboard), 20129 (`/v1`), 20132 (live-ws) definidas na fase 2. |
| D6 | Memory: `mcp-memory-service` (doobidoo) com Streamable HTTP `/mcp`, REST e dashboard; SQLite-vec em PVC; API key. | Um container + PVC; embeddings locais ou via endpoint OpenAI-compatible, decidido por medição na fase 3. |
| D7 | Credenciais manuais, uma API key por consumidor, emitidas pelo admin. Keycloak fora do escopo. | Catálogo diz como pedir, nunca o valor; sem self-service. |
| D8 | Acesso externo: Tailscale como subnet router no host Debian (`guiosoft-info`), `--advertise-routes=192.168.88.0/24`, rota aprovada e Split DNS `guiosoft.info → 192.168.88.1`. | Reverte a remoção anterior do Tailscale (Fase 0 do roadmap): exige ADR, ajuste no preflight do Ansible e liberação no firewall do host. MikroTik permanece intocado. |
| D9 | Observabilidade reusa o stack atual (Prometheus, Alertmanager, Grafana, Loki, Tempo, Alloy, OTel Collector, blackbox-exporter). | ServiceMonitors/Probes, dashboards e PrometheusRules versionados via Flux; sem novo stack. |
| D10 | Firecrawl mantém endpoint LAN atual (`http://firecrawl.guiosoft.info`); entra no catálogo e no status. | Nenhuma mudança em `firecrawl`; sem migração para `ai` agora. |
| D11 | Continuidade da memória atual (Memento no Mac) é best-effort: um prompt único lê o Memento e escreve no `mcp-memory-service`. | Se não funcionar, não bloqueia nada; as memórias seguem locais no Memento. |

### Por que Tailscale e não WireGuard no MikroTik

Observado em `ssh mikrotik` (read-only, 2026-12-16):

- hEX lite RB750r2 (MIPSBE, 1 core 850 MHz, 64 MB RAM, 16 MB flash) em
  RouterOS **6.49.23** — `/interface/wireguard` não existe; WireGuard exige
  RouterOS v7, que a MikroTik não recomenda abaixo de 64 MB e cuja instalação
  neste board é arriscada.
- `ether1` em `192.168.1.2/24` com gateway `192.168.1.1` — NAT duplo. Um
  WireGuard no roteador exigiria redirecionamento UDP no equipamento upstream.
- O host já dispõe de `/dev/net/tun` e é o nó único do K3s; o MikroTik
  permanece só com firewall/split-DNS.

Riscos assumidos: o plano de controle do Tailscale é externo, dispositivos
externos precisam estar no tailnet; a remoção do Tailscale foi decisão anterior
consciente e a reversão deve ficar registrada.

## Desenho

```mermaid
flowchart LR
    subgraph LAN["LAN 192.168.88.0/24"]
        Agent["Agentes (Mac, OpenBot, estações)"]
        MT["MikroTik DNS *.guiosoft.info → .9"]
    end
    subgraph Host["guiosoft-info (Debian 13, K3s)"]
        TS["Tailscale subnet router\n192.168.88.0/24"]
        TR["Traefik websecure\n(mkcert)"]
        subgraph AI["ns ai"]
            HUB["hub (nginx estático + sidecar status)"]
            RTR["OmniRoute + Redis"]
            MEM["mcp-memory-service"]
        end
        subgraph FC["ns firecrawl (existente)"]
            FCS["firecrawl-api e dependências"]
        end
        subgraph MON["ns monitoring"]
            PROM["Prometheus + blackbox"]
            GRAF["Grafana / Loki / Tempo"]
        end
    end
    Ext["Fora da LAN"] -->|Tailscale| TS --> TR
    Agent --> MT -->|split-DNS| TR
    TR --> HUB & RTR & MEM & FCS
    HUB -.->|status.json via API interna| PROM
    PROM --> GRAF
```

### Contratos por serviço

| Serviço | Endpoint LAN | Protocolo | Auth | Persistência |
|---|---|---|---|---|
| hub | `https://hub.guiosoft.info` | HTTP estático (HTML, `catalog.json`, `status.json`) | nenhuma (LAN-only / tailnet) | Git (catálogo); `emptyDir` para status |
| OmniRoute | `https://router.guiosoft.info` (dashboard/API; portas a resolver na fase 2) | HTTP OpenAI-compatible `/v1` | API key por consumidor (`REQUIRE_API_KEY=true`) + login de admin | PVC `/app/data` + Redis |
| memory | `https://memory.guiosoft.info` (`/mcp`, `/api`, dashboard) | MCP Streamable HTTP + REST | API key/bearer | PVC SQLite-vec |
| firecrawl | `http://firecrawl.guiosoft.info` | HTTP Firecrawl API | conforme decisão vigente (LAN-only) | já existente |

### Como o catálogo funciona

- Fonte: `catalog.yaml` versionado no repo (nome, hostname, protocolo, como
  obter credencial, exemplos `curl`/OpenCode/MCP, link do dashboard no Grafana).
- Geração: build reproduzível no PR/CI gera `index.html` e `catalog.json`; a
  imagem nginx é pinada por digest como as demais.
- `catalog.json` é o contrato para agentes (URLs, exemplos, requisitos); a
  página humana é a mesma informação renderizada.
- Teste de consistência: os hostnames do catálogo precisam existir como Ingress
  no repositório e como regra de bloqueio no Terraform; divergência falha no
  `make`.
- Conteúdo é superfície de confiança para agentes: só é gerado de YAML do Git,
  sem entrada de runtime, sem segredos e sem conteúdo de terceiros embutido.

## Roteiro

### Fase 0 — Decisões e registros

- [x] decidir namespace, hostnames, portal, autenticação, acesso externo e memory service;
- [ ] aprovar este roteiro e o ADR;
- [ ] registrar Tailscale e a reversão associada no ADR e na documentação de rede.

Critério: ADR aceito; nenhum manifesto aplicado.

### Fase 1 — Fundação `ai` e portal

Entregas: namespace `ai`; wiring Flux (`ai-namespace → ai-secrets → ai-apps`);
catálogo YAML com Firecrawl; gerador HTML/`catalog.json`; Deployment nginx
unprivileged pinado por digest; Service + Ingress mkcert `hub.guiosoft.info`;
regra `404` no Terraform; entrada de split-DNS no MikroTik; sidecar de status
com Probe blackbox; `probe` de `hub`; teste catálogo×Ingress; make targets.

Validação: `curl` na LAN responde `200` na página e `catalog.json` com Firecrawl;
de fora da LAN (sem Tailscale) `404`; `status.json` muda quando um probe falha;
`terraform plan` sem drift depois do apply; Flux `Ready`; pod sem root.

Rollback: remover Kustomizations; apagar regra de DNS e Ingress. Nada com estado.

### Fase 2 — OmniRoute

Entregas: Deployment OmniRoute + Redis + PVC; Secret SOPS com chaves de
provedores e API keys dos consumidores; `REQUIRE_API_KEY=true`; senha de admin
(secret); Ingress `router.guiosoft.info`; regra `404` no Terraform; split-DNS;
entrada no catálogo; Probes; dashboard/alertas básicos; definir como dashboard e
API convivem no hostname (path routing ou nomes distintos) e se live-ws fica
interno.

Validação: `POST /v1/chat/completions` via LAN com key própria funciona; sem
key → `401`; dashboard exige login; `404` público; `/v1/models` listado;
consumo de memória medido e `OMNIROUTE_MEMORY_MB` ajustado ao headroom;
smoke de restart e de recuperação do Secret.

Riscos: RAM (~4,5 GiB livres na medição de 2026-12-16), termos/quotas dos free
tiers, terceiro mantendo suas chaves. Rollback: desligar Deployment e remover
Ingress; chaves de provedores devem poder ser revogadas.

### Fase 3 — Memory service

Entregas: `mcp-memory-service` (imagem pinada) + PVC; Secret SOPS com API key;
Ingress `memory.guiosoft.info`; regra `404`; split-DNS; entrada no catálogo com
snippet MCP; Probe; decidir embeddings (locais vs endpoint OpenAI-compatible do
OmniRoute) por medição; política de backup do PVC; migration best-effort do
Memento via prompt único (registrar resultado, sem bloquear).

Validação: `mcp-memory-service` acessível sobre `/mcp` com bearer; escrita e
busca round-trip por um agente da LAN; sem credencial → negado; dado sobrevive
a restart; `404` público; memória usada medida; log no Loki sem conteúdo
sensível.

Riscos: modelo de embeddings local consome RAM/CPU; se não couber, usar
endpoint externo via OmniRoute ou desligar embeddings até haver modelo.
Rollback: escalar a zero e manter PVC.

### Fase 4 — Firecrawl no catálogo e status

Entregas: entrada completa do Firecrawl (URL, exemplo `curl`/OpenCode, como
obter credencial), Probe blackbox e status no `status.json`; garantir que a
página pública continue sem exposição do serviço.

Validação: `catalog.json` cobre hub, router, memory e firecrawl; smoke de cada
serviço via instruções do portal; `probe_success` reflete indisponibilidade
simulada.

### Fase 5 — Observabilidade e backup

Entregas: ServiceMonitors quando houver `/metrics` (ou Probes blackbox);
dashboard(s) no Grafana via Flux; PrometheusRules (erro/latência do router,
disco dos PVCs, restarts, probe dos hostnames); Alloy/Loki coletando `ns ai`;
inclusão dos PVCs novos no Restic/DR (verificar allowlist do recovery set);
alertas testados.

Validação: targets `up=1`; alerta de teste dispara e resolve; logs aparecem no
Loki; backup e restore de PVC exercitados.

### Fase 6 — Acesso externo com Tailscale

Entregas: role/papel Ansible para instalar Tailscale no host; `tailscale up
--advertise-routes=192.168.88.0/24`; aprovação da rota e Split DNS
`guiosoft.info → 192.168.88.1` no tailnet; regra no firewall nftables do host
para `tailscale0`; atualização do preflight (que hoje afirma ausência de
`tailscale0`) e do `docs/networking.md`; teste de agentes externos com auth key
(expirável) e do seu Mac.

Validação: de fora da LAN, com Tailscale ativo, `dig` resolve `hub/router/memory`
para `192.168.88.9` e os `curl` respondem; sem Tailscale, os hostnames continuam
`404` pelo Cloudflare; tráfego não passa por rota pública.

Riscos: dependência do plano de controle Tailscale; chaves de dispositivo e
auth keys são sensíveis e ficam fora do Git. Rollback: desligar anúncio da rota,
remover nó do tailnet e restaurar preflight/firewall.

### Fase 7 — Fechamento

Entregas: `docs/ai-services.md` (operação, APIs, rotação de chaves, backup,
como emitir credencial, como adicionar serviço ao catálogo); atualização de
`docs/current-state.md`, `docs/roadmap.md`, `docs/agent-guide.md`; Make targets
de smoke (`make ai-status`, `make ai-validate` ou equivalente); checklist de
reconstrução.

Validação: um leigo na LAN (ou agente) consegue, só com o portal, configurar
Firecrawl, OmniRoute e memory; checklist de DR restaura os dados de memória e
router.

## Fora de escopo

- Publicar qualquer um destes serviços na Internet (Cloudflare Access ou rota
  pública); acesso externo só por Tailscale.
- Keycloak/OIDC para estes serviços; credencial é manual e por API key.
- Migrar Firecrawl para o namespace `ai` ou trocar seu banco.
- Hospedar LLM local no cluster; modelos continuam atrás do OmniRoute.
- Alta disponibilidade/multi-node, autoscaler, service mesh.
- Self-service de credenciais ou portal com banco de dados/escrita.

## Pendências a resolver na execução

1. **Embeddings do memory**: locais no container ou via endpoint do OmniRoute
   (confirmar se a versão suporta embeddings). Medir RAM na fase 3.
2. **Portas do OmniRoute**: decidir path routing no `router.guiosoft.info`
   (dashboard × `/v1`) e se a live-ws fica interna.
3. **Orçamento de memória**: medir `OmniRoute` + `memory` e fixar requests/limits.
4. **Tailscale**: definir auth keys/ACL dos agentes externos e se o host precisa
   continuar acessível por SSH via tailnet.
5. **Recovery set**: incluir os novos PVCs (memory/router) na allowlist de DR e
   documentar restauração.
6. **Teste catálogo×Ingress/Terraform** e geração do portal no PR: escolher o
   local do gerador (script/Makefile) sem adicionar toolchain nova ao host.

## Critérios de aceite globais

- Firecrawl, OmniRoute e memory acessíveis na LAN e via Tailscale, todos com
  `404` sem Tailscale pela Internet.
- Portal `hub.guiosoft.info` descreve os quatro serviços, tem `catalog.json`
  legível por agente e `status.json` ao vivo; nenhum segredo na página.
- Credenciais: uma por consumidor, em Secret SOPS; instruções no portal dizem
  como pedir, não o valor.
- Observabilidade: probes ativos para os hostnames, logs no Loki, alertas
  testados; dashboards versionados no Flux.
- Backup: PVCs do router e do memory refletidos no backup/DR e testados.
- Documentação atualizada e `make` targets de validação passando no Dev
  Container/host conforme o repo.

## Referências

- [`docs/adr/ADR-firecrawl-private-service.md`](../../adr/ADR-firecrawl-private-service.md)
- [`docs/networking.md`](../../networking.md), [`docs/agent-guide.md`](../../agent-guide.md)
- OmniRoute: https://github.com/cheaper-inference/OmniRoute (`docker-compose.selfhost.yml`, `.env.selfhost.example`)
- mcp-memory-service: https://github.com/doobidoo/mcp-memory-service (HTTP `/mcp`, REST, dashboard)
- Memento (memória atual): https://github.com/veerps57/memento
- Tailscale subnet router: https://tailscale.com/kb/1019/subnets
- Observações do ambiente (2026-12-16): node em ~68% de RAM (10,9 GiB), MikroTik hEX lite ROS 6.49.23, NAT duplo, `/dev/net/tun` presente no host.
