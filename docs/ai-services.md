# Serviços de IA privados (namespace `ai`)

Documentação operacional do portal de agentes, OmniRoute, memória compartilhada e da entrada do Firecrawl no catálogo. Todos os serviços são **LAN-only**: acesso pela LAN `192.168.88.0/24` ou pelo tailnet via subnet router Tailscale; não há exposição pública.

## Visão geral

| Serviço | Hostname | Namespace | Função |
| --- | --- | --- | --- |
| AI Hub | `hub.guiosoft.info` | `ai` | Portal estático com catálogo e prompts para agentes, `catalog.json` e `status.json` ao vivo |
| OmniRoute | `router.guiosoft.info` | `ai` | Roteador OpenAI-compatible (`/v1`), dashboard administrativo e MCP Streamable HTTP (`/api/mcp/stream`) |
| Memória compartilhada | `memory.guiosoft.info` | `ai` | `mcp-memory-service`: MCP em `/mcp`, REST em `/api`, dashboard e SQLite-vec em PVC |
| Firecrawl | `firecrawl.guiosoft.info` | `firecrawl` | API de scraping/crawling self-hosted; aparece no catálogo e no status do hub |

Fluxo de reconciliação dos serviços novos:

```text
clusters/guiosoft-info
  └─ flux-system/ai-namespace  (namespace ai)
       └─ flux-system/ai-secrets  (SOPS -> Secrets memory-secrets e omniroute-secrets)
            └─ flux-system/ai-apps (hub, memory, omniroute, redis, probes e PrometheusRule)
```

O Firecrawl continua no namespace `firecrawl`; o namespace `ai` apenas o descreve no catálogo e monitora com um Probe.

## Acesso, DNS e TLS

- **Split-DNS LAN (MikroTik)**: `hub`, `router`, `memory` e `firecrawl` `.guiosoft.info` apontam para `192.168.88.9`.
- **Bloqueio público (Cloudflare Tunnel)**: cada hostname tem regra explícita `http_status:404` antes do wildcard `*.guiosoft.info` no Terraform. Sem Tailscale, a rota pública continua `404`.
- **TLS**: os Ingress usam certificados `mkcert` da LAN. No namespace `ai`, os Secrets TLS (`hub-tls`, `router-tls`, `memory-tls`) foram criados manualmente e **não** estão no Git; devem ser recriados em um rebuild/DR antes de validar os Ingress. O certificado do Firecrawl segue o padrão existente do namespace dele.
- **Tailscale**: o host `guiosoft-info` é subnet router de `192.168.88.0/24`; clientes externos acessam os mesmos hostnames pelo tailnet usando Split DNS `guiosoft.info -> 192.168.88.1`. Setup, aprovação de rota, firewall (`tailscale0`) e rollback estão em `docs/networking.md`.

No host, `curl` contra os certificados `mkcert` pode retornar erro 60 se a CA local não estiver confiada no sistema; os scripts de smoke usam `curl -k`/`-sk` de propósito para a LAN.

## AI Hub (`hub.guiosoft.info`)

O portal é um site estático gerado de `kubernetes/apps/ai/hub/catalog.yaml`:

```text
kubernetes/apps/ai/hub/catalog.yaml
  -> scripts/ai-hub-build.py
  -> kubernetes/apps/ai/hub/generated/index.html
  -> kubernetes/apps/ai/hub/generated/catalog.json
```

Endpoints:

- `/` — página HTML com instruções, exemplos, prompts e status;
- `/catalog.json` — mesmo catálogo em JSON, legível por agentes;
- `/status.json` — sidecar `status.py` consulta `probe_success{job="..."}` no Prometheus a cada ~60 s.

Regras do catálogo: sem segredos, sem credenciais reais e sem entrada em runtime. Os prompts e exemplos usam variáveis de ambiente/placeholders. O nginx e o sidecar são não-root, com filesystem read-only e imagens pinadas por digest.

Operação:

```bash
make ai-hub-build      # regenera index.html e catalog.json a partir do catalog.yaml
make ai-hub-validate   # testes offline, kustomize/dry-run, Terraform/Ingress/Probes e site gerado
make ai-hub-status     # recursos do namespace ai
make ai-hub-test       # smoke LAN + status.json + Firecrawl + bloqueio público 404
```

Prompts atuais no catálogo:

- OmniRoute como provider OpenAI-compatible e OmniRoute MCP via Streamable HTTP;
- Firecrawl MCP no OpenCode (instalação fixa, `FIRECRAWL_API_URL`, sem `npx` em runtime);
- memória compartilhada via MCP Streamable HTTP (inclui comando SSH para resgatar `MEMORY_API_KEY` do SOPS sem imprimir o valor).

### Adicionar um serviço ao catálogo

1. Adicione/atualize a entrada em `kubernetes/apps/ai/hub/catalog.yaml` com os campos obrigatórios do schema: `id`, `name`, `summary`, `hostname`, `url`, `protocol`, `auth` (`required`, `note`), `endpoints`, `examples`, `dashboard` (`null` ou URL) e `probe_job` (`null` ou nome do job do Probe). Opcionalmente inclua `prompts` (lista de `{title, prompt}`).
2. Não coloque chaves, tokens, senhas nem URLs internas de credenciais no catálogo; descreva como o consumidor obtém a credencial fora do portal.
3. Garanta que o hostname tenha Ingress no cluster, regra `http_status:404` antes do wildcard em `terraform/cloudflare/main.tf` e entrada no split-DNS do MikroTik.
4. Se `probe_job` não for nulo, crie/ajuste o `Probe` correspondente no namespace `ai` (ou aponte para um job existente).
5. Rode `make ai-hub-build` para atualizar os arquivos gerados, commite-os e valide com `make ai-hub-validate`; depois valide ao vivo com `make ai-hub-test` e aguarde o Flux reconciliar `ai-apps`.

## OmniRoute (`router.guiosoft.info`)

Componentes no namespace `ai`:

- Deployment `omniroute` (1 réplica, `strategy: Recreate`, imagem pinada, PVC `omniroute-data` de 10Gi);
- Deployment `redis` interno (1 réplica, PVC `redis-data` de 1Gi, usado para rate limit/estado; não exposto por Ingress);
- Service/Ingress `omniroute` na porta única `20128` (dashboard + API `/v1`);
- Secret SOPS `omniroute-secrets` com `JWT_SECRET`, `API_KEY_SECRET`, `STORAGE_ENCRYPTION_KEY`, `INITIAL_PASSWORD`, `OMNIROUTE_WS_BRIDGE_SECRET`, `OMNIROUTE_API_KEY`, `OPENROUTER_API_KEY` e demais chaves de provider;
- ConfigMap `omniroute-config` com `REQUIRE_API_KEY=true`, `OMNIROUTE_MEMORY_MB=1024`, `NODE_OPTIONS=--max-old-space-size=1024`, Redis interno e `OMNIROUTE_PROVIDER_ENV_KEYS=true`.

Endpoints:

- `https://router.guiosoft.info/` — dashboard (login admin);
- `https://router.guiosoft.info/v1` — API OpenAI-compatible (`/v1/models`, `/v1/chat/completions`);
- `https://router.guiosoft.info/healthz` — health check usado pelo Probe;
- `https://router.guiosoft.info/api/mcp/stream` — endpoint MCP Streamable HTTP (requer Bearer e MCP habilitado).

Autenticação:

- `REQUIRE_API_KEY=true`; `/v1` sem chave retorna `401`.
- `OMNIROUTE_API_KEY` (Secret SOPS) é a chave de bootstrap/master (`manage`), usada para administração e para o MCP.
- Para consumidores, crie uma API key própria no dashboard/API do OmniRoute, uma por consumidor, e entregue fora do Git/portal. Nunca reutilize a chave master em arquivos versionados.
- O dashboard exige login próprio. O `INITIAL_PASSWORD` do Secret SOPS só semeia o hash no primeiro boot (SQLite); não existe senha padrão utilizável e alterar o Secret depois não muda a senha já criada. Para recuperar/trocar a senha admin use o fluxo administrativo do OmniRoute, sem expor a chave no chat.

MCP do OmniRoute:

- A configuração `mcpEnabled=true` e `mcpTransport=streamable-http` fica persistida no SQLite do PVC, **fora do Git**.
- Após restaurar um backup antigo do PVC, se o MCP aparecer desabilitado, reabilite em `/dashboard/mcp` ou via:
  ```http
  PATCH /api/settings
  Authorization: Bearer <chave master/admin>
  Content-Type: application/json

  {"mcpEnabled":true,"mcpTransport":"streamable-http"}
  ```
- Verifique com `initialize`/`tools/list` no endpoint `/api/mcp/stream` (as tools retornam prefixo `omniroute_*`). `/v1` é a API de modelos, não MCP.

Rotação de chaves do OmniRoute:

1. Edite o Secret SOPS no host que possui a chave age privada (nunca grave plaintext no Git).
2. Reconcilie `ai-secrets` e reinicie o Deployment para recarregar env/Secret:
   ```bash
   flux -n flux-system reconcile kustomization ai-secrets --with-source
   kubectl -n ai rollout restart deployment/omniroute
   ```
3. **Não altere `STORAGE_ENCRYPTION_KEY` sem planejar a perda das conexões de provider salvas no SQLite**: o OmniRoute cifra dados persistidos com essa chave. Guarde-a no SOPS e no backup/DR.
4. Chaves de provider também podem ser configuradas no dashboard; ao rotacionar, valide `/v1/models` e uma chamada de teste.

Operação:

```bash
make ai-router-status
make ai-router-test   # requer OMNIROUTE_API_KEY (ou AI_ROUTER_API_KEY) no ambiente
```

## Memória compartilhada (`memory.guiosoft.info`)

O `mcp-memory-service` (`doobidoo/mcp-memory-service:13.4.0`, pinado por digest) roda em 1 réplica `Recreate`, non-root, filesystem read-only, com PVC `memory-data` de 5Gi em `/app/data`. Usa SQLite-vec (`sqlite_vec.db`), embeddings locais ONNX (`all-MiniLM-L6-v2`), OAuth/mDNS e quality system desligados; o cache do modelo fica no PVC.

Endpoints:

- `https://memory.guiosoft.info/mcp` — MCP Streamable HTTP (JSON-RPC; `initialize`, `tools/list`, `tools/call`);
- `https://memory.guiosoft.info/api` — REST (`/api/memories`, `/api/search`, etc.);
- `https://memory.guiosoft.info/` — dashboard (pede a API key);
- `https://memory.guiosoft.info/api/health` — health público (usado pelo Probe); `/mcp` e `/api` sem chave retornam `401`.

Autenticação e chave:

- O serviço lê `MCP_API_KEY` do Secret `memory-secrets` (SOPS em `kubernetes/secrets/ai/memory-secrets.sops.yaml`). Não há chave default; `MCP_ALLOW_ANONYMOUS_ACCESS=false`.
- Nos consumidores, a variável de ambiente é `MEMORY_API_KEY`, enviada como `Authorization: Bearer $MEMORY_API_KEY` (ou `X-API-Key`). No OpenCode use `Bearer {env:MEMORY_API_KEY}`.
- No host, para exportar no shell sem imprimir o valor:
  ```bash
  export MEMORY_API_KEY="$(ssh guionardo@guiosoft-info.local "cd ~/guiosoft-k3s-lab && sops --decrypt --extract '[\"stringData\"][\"MCP_API_KEY\"]' kubernetes/secrets/ai/memory-secrets.sops.yaml")"
  ```
  Nunca rode o comando dentro de uma captura que exiba a saída em chat/logs e nunca grave o valor no Git.
- O desenho atual usa uma chave de serviço compartilhada por consumidores; entregue-a por canal seguro. Se for necessária revogação individual por consumidor, será preciso adicionar uma camada de autenticação/proxy ou instâncias separadas.

Rotação da chave da memória:

1. Gere uma nova chave aleatória e edite `memory-secrets.sops.yaml` (`stringData.MCP_API_KEY`) com SOPS no host.
2. Reconcilie `ai-secrets` e reinicie:
   ```bash
   flux -n flux-system reconcile kustomization ai-secrets --with-source
   kubectl -n ai rollout restart deployment/memory
   ```
3. Atualize `MEMORY_API_KEY` nos clientes (por exemplo `~/.zshenv` e sessões/agentes que usam MCP); a chave antiga deixa de funcionar.

Operação/validação:

```bash
make ai-memory-status
make ai-memory-test   # requer MEMORY_API_KEY (ou AI_MEMORY_API_KEY) no ambiente
```

O teste faz health, checa `401` sem chave, `initialize`, `tools/list`, round-trip `memory_store`/`memory_search` e cleanup via REST, e confirma `404` público.

## Firecrawl (`firecrawl.guiosoft.info`)

- Continua no namespace `firecrawl`; não há migração de dados nem PVCs no perfil atual (componentes efêmeros).
- API LAN-only em `http://firecrawl.guiosoft.info`; no perfil atual `USE_DB_AUTHENTICATION=false`, sem API key. O Probe `ai-firecrawl` consulta `/` e o catálogo mostra os exemplos de `POST /v1/scrape`.
- MCP local: pacote fixo `firecrawl-mcp@3.43.1`, apontando `FIRECRAWL_API_URL=http://firecrawl.guiosoft.info`. Evite `npx -y` em runtime (concorrência no cache do npm); no OpenCode use o caminho absoluto do binário instalado (`firecrawl-mcp`).
- Regra pública `http_status:404` no Tunnel e split-DNS LAN configurados. O script legado `scripts/firecrawl-k8s.sh` pode ainda esperar rota pública `200`; trate o fluxo atual como LAN-only e use `make ai-hub-test` para o smoke oficial.

## Credenciais e segredos

- Todos os segredos da plataforma ficam em `kubernetes/secrets/ai/*.sops.yaml` (SOPS + age) ou em Secrets runtime fora do Git (por exemplo, certificados mkcert). Nunca commite valores em claro, prints de `sops --decrypt` ou chaves em `catalog.yaml`.
- Emissão é manual e pelo admin: crie a credencial no serviço, entregue por canal seguro fora do portal/Git e registre apenas o consumo (não o valor).
- Para remover acesso de um consumidor do OmniRoute, revogue a API key dele no dashboard/API; para a memória, a rotação de `MCP_API_KEY` afeta todos os consumidores atuais.
- A identidade age privada continua sendo o segredo mais crítico: sem ela, o Flux não recria `memory-secrets`/`omniroute-secrets` a partir do Git.

## Observabilidade e alertas

Recursos versionados:

- Probes blackbox no namespace `ai`: `ai-hub`, `ai-router`, `ai-memory`, `ai-firecrawl`;
- PrometheusRule `ai-services` com regras `AIProbeDown`, `AIRouterProbeHTTPError`, `AIRouterProbeHighLatency`, `AIPodRestarts` e `AIPVCUsageHigh`;
- dashboard Grafana **AI Services - Homelab** (`kubernetes/observability/ai-services-dashboard.yaml`, ConfigMap `ai-services-grafana-dashboard`);
- logs do namespace `ai` coletados pelo Alloy para o Loki; os logs não devem conter chaves nem conteúdo sensível de memória.

Validação básica:

```bash
kubectl -n ai get probes.monitoring.coreos.com
kubectl -n ai get prometheusrules.monitoring.coreos.com
curl -ks https://hub.guiosoft.info/status.json
```

## Backup, DR e reconstrução

Classificação dos dados:

| Recurso | Tipo | Estratégia |
| --- | --- | --- |
| `ai/memory-data` (5Gi) | file-oriented (SQLite-vec + cache ONNX + backups internos) | snapshot Restic de PVs + recovery set DR; o cache do modelo pode ser rebaixado |
| `ai/omniroute-data` (10Gi) | file-oriented (SQLite do OmniRoute) | snapshot Restic de PVs + recovery set DR; preservar `STORAGE_ENCRYPTION_KEY` |
| `ai/redis-data` (1Gi) | cache descartável | entra no snapshot de PVs, fica fora do recovery set isolado; perda de contadores é aceitável |
| Hub, Probes, ConfigMaps, dashboard | reproduzíveis do Git | Flux + SOPS; certificados TLS mkcert são recriados manualmente |
| Firecrawl | sem PVC no perfil atual | reproduzido pelo Flux/manifests do namespace `firecrawl` |

- `scripts/k3s-pv-backup-r2.sh` faz snapshot de `/mnt/store1/k3s/local-path` exceto `registry/registry-data`; os PVCs `ai/*` entram automaticamente.
- O recovery set isolado de DR tem 6 PVCs: os 4 de monitoring + `ai/memory-data` + `ai/omniroute-data`. `dr-neutralize.sh` escala os Deployments de `ai` para zero; `dr-pv-remap.sh` remapeia os PVCs; `dr-preflight.sh` valida a allowlist. Suba `memory` e `omniroute` **um por vez** (ambos usam `Recreate` e um único escritor SQLite) e nunca dois pods no mesmo PVC.
- O round-trip local Restic dos dois PVCs de `ai` já foi exercitado; execução completa Restic→R2 e rehearsal DR em host isolado continuam dependendo de acesso root/host DR.
- O `restic` de PVs não inclui os Secrets SOPS: em DR, a identidade age e os Secrets runtime precisam estar disponíveis para o Flux reconstruir `memory-secrets`/`omniroute-secrets`. Se o backup de OmniRoute for antigo, reabilite o MCP (`mcpEnabled=true`, `streamable-http`) após subir o serviço.

### Checklist de reconstrução

1. Garanta o K3s saudável, Flux reconciliando `main` e a identidade age disponível para o SOPS.
2. Reconcilie `ai-namespace`, `ai-secrets` e `ai-apps` (nesta ordem); confirme os Secrets `memory-secrets` e `omniroute-secrets` e o namespace `ai`.
3. Recrie os Secrets TLS mkcert (`hub-tls`, `router-tls`, `memory-tls` e o TLS do Firecrawl) no namespace correto; eles não estão no Git.
4. Garanta as regras Terraform `http_status:404` no Tunnel e o split-DNS do MikroTik para `hub`, `router`, `memory` e `firecrawl`.
5. Em restore de dados, restaure os PVCs `ai/memory-data` e `ai/omniroute-data` (e `redis-data` é opcional), remapeando caminhos conforme `docs/disaster-recovery.md`; suba os Deployments de `ai` um por vez.
6. Confirme que `STORAGE_ENCRYPTION_KEY` do OmniRoute é a mesma do banco restaurado e reabilite o MCP se o backup for antigo.
7. Para acesso externo, execute o role `tailscale` no host (auth key expirável fora do Git), aplique o firewall com `tailscale0` (`docs/networking.md`) e aprove rota/Split DNS no tailnet.
8. Valide:
   ```bash
   make ai-validate
   make ai-status
   make ai-hub-test
   make ai-router-test   # com OMNIROUTE_API_KEY no ambiente
   make ai-memory-test   # com MEMORY_API_KEY no ambiente
   ```
9. Verifique os Probes, o dashboard `AI Services - Homelab`, as regras `ai-services` e os logs do namespace `ai` no Loki.

## Referências

- Roteiro: `docs/superpowers/specs/2026-12-16-ai-services-platform-design.md`
- Decisões: `docs/adr/ADR-ai-services-private-platform.md`
- Rede/Tailscale: `docs/networking.md`
- Firewall: `docs/firewall.md`
- Backup/DR: `docs/backup.md`, `docs/disaster-recovery.md`
- Segredos: `docs/secrets.md`
