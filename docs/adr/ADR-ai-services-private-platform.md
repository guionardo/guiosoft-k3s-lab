# ADR — Serviços de IA privados no homelab

- Data: 2026-12-16
- Estado: proposto (aguardando aprovação do roteiro)
- Escopo: namespace `ai`, portal de agentes, OmniRoute, mcp-memory-service e acesso remoto
- Roteiro: [`docs/superpowers/specs/2026-12-16-ai-services-platform-design.md`](../superpowers/specs/2026-12-16-ai-services-platform-design.md)

## Contexto

O K3s já hospeda o Firecrawl LAN-only (`docs/adr/ADR-firecrawl-private-service.md`)
e um stack completo de observabilidade. Quero um namespace `ai` para os novos
serviços usados por agentes na LAN — um roteador de modelos compatível com a API
da OpenAI, um serviço de memória compartilhada e um portal que ensine agentes a
configurar cada serviço. Você (e agentes) também precisa acessar esses serviços
fora da LAN sem publicá-los na Internet.

O MikroTik da LAN é um hEX lite (RB750r2) em RouterOS 6.49.23, com 64 MB de RAM
e 16 MB de flash, sem WireGuard; `ether1` está em `192.168.1.2/24` atrás de
`192.168.1.1` (NAT duplo). O host Debian tem `/dev/net/tun` e é o nó único do
K3s. A remoção do Tailscale foi decidida na Fase 0 do roadmap e o preflight do
Ansible hoje exige ausência de `tailscale0`.

## Decisão

1. Criar o namespace `ai` para OmniRoute, `mcp-memory-service` e o portal
   estático. Firecrawl permanece em `firecrawl`; o catálogo o inclui sem
   migração de dados.
2. Expor apenas na LAN e no tailnet: `hub.guiosoft.info`, `router.guiosoft.info`
   e `memory.guiosoft.info` seguem o padrão existente — split-DNS no MikroTik
   para `192.168.88.9`, Ingress Traefik `websecure` com certificado mkcert e
   regra explícita `http_status:404` antes do wildcard no Terraform. Não usar
   Cloudflare Access nem rotas públicas para esses serviços.
3. O portal é um site estático gerado de YAML do repositório (HTML e
   `catalog.json`), servido por nginx unprivileged pinado por digest. O status
   ao vivo vem de um sidecar que consulta o Prometheus in-cluster e escreve
   `status.json` em `emptyDir`; o portal não contém segredos e não aceita
   entrada de runtime.
4. OmniRoute é adotado com `REQUIRE_API_KEY=true`, Redis e volume persistente;
   chaves de provedores e API keys de consumidores ficam em Secret SOPS+age.
5. A memória compartilhada é o `mcp-memory-service` (doobidoo), com MCP
   Streamable HTTP `/mcp`, REST, dashboard, SQLite-vec e API key; embeddings
   locais ou via endpoint OpenAI-compatible são decididos por medição na fase 3.
   A migração da memória atual do Memento é um prompt único best-effort, não
   requisito.
6. Credenciais são emitidas manualmente pelo admin, uma por consumidor; Keycloak
   fica fora deste escopo.
7. O acesso externo é feito por Tailscale como subnet router no host Debian
   (`--advertise-routes=192.168.88.0/24`, rota aprovada, Split DNS
   `guiosoft.info → 192.168.88.1`). Essa decisão **reverte a remoção anterior
   do Tailscale**: o preflight e a documentação de rede devem ser atualizados
   no mesmo change que habilitar o acesso.
8. A observabilidade reusa o stack atual; dashboards, probes e alertas são
   versionados via Flux. Os PVCs novos entram no backup/DR existente.

## Evidência disponível em 2026-12-16

- `kubectl top node`: 10 895 Mi de memória em uso (~68%), ~18% de CPU.
- Namespaces existentes incluem `firecrawl`, `monitoring`, `registry`,
  `keycloak`, `cloudflare`; cinco Deployments no `firecrawl`.
- `monitoring` tem Prometheus, Alertmanager, Grafana, Loki, Tempo, Alloy,
  OTel Collector e blackbox-exporter.
- `ssh mikrotik` (read-only): RouterOS 6.49.23, board RB750r2, 64 MB RAM,
  16 MB flash, `ether1` 192.168.1.2/24 via 192.168.1.1, sem comando
  `/interface/wireguard`, entradas DNS estáticas para firecrawl/registry/auth.
- Host: `/dev/net/tun` presente; Tailscale não instalado.
- Roteiro consultado em `docs/superpowers/specs/2026-12-16-ai-services-platform-design.md`.

## Consequências

- O repositório ganha um phaseamento com validação e rollback por fase antes
  de qualquer manifesto.
- O MikroTik não é alterado; DNS continua sendo a única configuração de rede
  manual nele (e pode ser automatizada pelo SSH já configurado).
- Reintroduzir Tailscale cria dependência do plano de controle externo e exige
  revisar o preflight que hoje afirma ausência de `tailscale0`; qualquer
  dispositivo externo precisa estar no tailnet.
- O OmniRoute guarda chaves de provedores de terceiros e consome RAM; deve ser
  pinado por digest e monitorado.
- Nenhum serviço novo fica publicamente acessível; a regra `404` no Terraform
  e o split-DNS precisam entrar no mesmo PR do serviço.

## Gatilhos de revisão

- Consumo de memória do router/memory aproximar-se do limite do host.
- Necessidade de acesso público ou compartilhamento com pessoas fora do
  tailnet → revisar Cloudflare Access como decisão separada.
- Se a migração do Memento for necessária como requisito (e não best-effort) →
  reavaliar Memento compartilhado.
- Se o RouterOS do MikroTik for substituído/atualizado, reavaliar WireGuard
  nativo e remover a dependência do Tailscale.
