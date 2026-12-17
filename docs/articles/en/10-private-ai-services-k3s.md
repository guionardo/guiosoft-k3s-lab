# Private AI services on K3s: a portal, router, and memory for agents

After moving observability, GitOps, backups, and Firecrawl to K3s, one layer was still missing for everyday AI-agent use. Each tool kept its own model configuration and memory, and Firecrawl looked like an isolated case. There was no shared place to discover services, learn how to configure them, and share capabilities without exposing anything to the Internet.

This article describes what was built in the `ai` namespace: a static portal that teaches agents how to configure each service, OmniRoute as an OpenAI-compatible gateway, `mcp-memory-service` for shared memory, and Firecrawl's inclusion in the same catalog and status view. It also records the decisions, the tests performed, and the adjustments that only surfaced during operation — including the ones that have not been fully validated yet.

## What problem does this layer solve?

AI tools with MCP (Model Context Protocol) support can talk to servers exposing tools, resources, and prompts. But every client needs to know where those servers are, which transport to use, how to authenticate, and how to validate the connection. Copying separate instructions to each machine works until an address changes.

On the model side, each agent often keeps its own provider key. That makes switching providers, tracking usage, and respecting rate limits harder. An OpenAI-compatible gateway centralizes that relationship: the client talks to a single `/v1` API and the router forwards the request to the configured provider.

Shared memory solves another problem: decisions, facts, and preferences should not be trapped in one session or one computer. An MCP server backed by a vector database lets one agent store information and another retrieve it through semantic search.

The main constraint was exposure. These services hold provider keys and memory data. They should not be open to the Internet or depend on a dedicated identity provider at this stage. The choice was to keep them reachable only on the LAN and, when needed, through the tailnet via Tailscale.

## Architecture

The `ai` namespace contains the portal, OmniRoute with its internal Redis, and the memory service. Firecrawl remains in the `firecrawl` namespace, without data migration, but appears in the portal catalog and status.

```mermaid
flowchart LR
    LAN["LAN 192.168.88.0/24"] --> DNS["MikroTik split-DNS"]
    EXT["Outside the LAN"] -->|Tailscale subnet router| TS["tailscale0"]
    DNS --> TR["Traefik websecure"]
    TS --> TR
    TR --> HUB["hub.guiosoft.info"]
    TR --> RTR["router.guiosoft.info"]
    TR --> MEM["memory.guiosoft.info"]
    TR --> FC["firecrawl.guiosoft.info"]
    subgraph AI["ai namespace"]
      HUB
      RTR
      MEM
    end
    subgraph FCN["firecrawl namespace"]
      FC
    end
    HUB -.->|status.json| PROM["Prometheus / blackbox"]
```

The hostnames follow the LAN-only pattern already used in the lab: MikroTik split-DNS points `hub`, `router`, `memory`, and `firecrawl` `.guiosoft.info` to `192.168.88.9`; the Traefik Ingress uses `mkcert` certificates; and the Cloudflare Tunnel returns `http_status:404` before the public wildcard.

| Service | Endpoint | Authentication | Persistence |
| --- | --- | --- | --- |
| AI Hub | `https://hub.guiosoft.info` | none (LAN/tailnet) | catalog in Git; `status.json` in `emptyDir` |
| OmniRoute | `https://router.guiosoft.info` (`/v1`, dashboard, MCP) | per-consumer API key; admin login | `omniroute-data` PVC + internal Redis |
| Memory | `https://memory.guiosoft.info` (`/mcp`, `/api`, dashboard) | Bearer/X-API-Key API key | `memory-data` PVC with SQLite-vec |
| Firecrawl | `http://firecrawl.guiosoft.info` | no API key in the current profile | existing namespace and stack |

## Decisions that shaped the design

**Static portal with no application state.** The catalog lives in `catalog.yaml` in the repository, and a script generates `index.html` and `catalog.json`. The HTML is served by an unprivileged nginx pinned by digest, with no database or runtime writes. A Python sidecar queries Prometheus Probes and writes `status.json` every minute. If Prometheus fails, the portal keeps serving and the status becomes `unknown`; no secrets enter the catalog.

**One hostname and one port for OmniRoute.** Dashboard and `/v1` share `router.guiosoft.info` on port `20128`; the auxiliary WebSocket stays on loopback. The internal Redis handles rate limiting and state. `REQUIRE_API_KEY=true` ensures inference calls without a credential receive `401`.

**MCP in OmniRoute is separate from the model API.** The Streamable HTTP MCP endpoint lives at `/api/mcp/stream`; `/v1` is only the OpenAI-compatible API. The `mcpEnabled=true`/`mcpTransport=streamable-http` setting persists in the PVC's SQLite database, outside Git. That belongs in the restore runbook: an old backup may come back with MCP disabled.

**Memory with local embeddings.** `mcp-memory-service` runs with SQLite-vec on a 5 GiB PVC and local ONNX embeddings (`all-MiniLM-L6-v2`). The decision came from measurements, not preference: the service used around 261 MiB in operation and about 266 MiB peak in this environment, a cost compatible with the node. OAuth, mDNS, and anonymous access were disabled.

**Manual keys in SOPS.** Provider keys, OmniRoute secrets, and the memory API key live in SOPS+age Secrets under `kubernetes/secrets/ai/`. Consumers receive credentials outside Git and outside the portal. OmniRoute's `INITIAL_PASSWORD` only seeds the hash on first startup; there is no usable default password.

**Firecrawl outside the `ai` namespace.** Moving Firecrawl would mean handling its existing stack without an immediate benefit. It was included in the catalog, status, and portal prompts as an AI service in another namespace — a decision that keeps the migration scope under control.

**Tailscale instead of WireGuard on the MikroTik.** The router is an hEX lite running RouterOS 6.49.23, without WireGuard and behind double NAT. The Debian host already has `/dev/net/tun`, so Tailscale acts as a subnet router for `192.168.88.0/24`. The Ansible preflight, which used to require the absence of `tailscale0`, now validates the TUN device, the service, and the backend. The host firewall allows `tailscale0` from `100.64.0.0/10` only on administrative ports (22, 80, 443, and 6443).

## How the rollout was staged

The work was split into phases with validation and rollback before moving forward:

1. decisions recorded in an ADR and a versioned plan;
2. foundation of the `ai` namespace with Flux (`ai-namespace` → `ai-secrets` → `ai-apps`) and the portal;
3. OmniRoute, Redis, SOPS Secrets, Ingress, Probe, and catalog;
4. `mcp-memory-service`, best-effort migration of 45 memories from Memento, and write/read/persistence validation;
5. full Firecrawl entry in the catalog and status;
6. Grafana dashboard, alert rules, log collection in Loki, and inclusion of the PVCs in backup/DR;
7. Tailscale, firewall, and network documentation;
8. closure with `docs/ai-services.md`, status/validation targets, and a reconstruction checklist.

Each step was tested separately. Validation included `make ai-hub-test`, `make ai-router-test`, and `make ai-memory-test`, plus `make ai-validate`, which currently runs 20 offline tests and checks the catalog, Ingress, Terraform `404` rules, Probes, and manifests.

## Observed evidence

In the state validated on December 16–17, 2026:

- `status.json` returned `up` for `hub`, `router`, `memory`, and `firecrawl`;
- `ai-hub`, `memory`, `omniroute`, and `redis` were `1/1`, with `Running` Pods and no restarts; the three PVCs were `Bound`;
- OmniRoute returned `401` without a key on `/v1/models` and `/v1/chat/completions`; with the correct key, `/v1/models` returned 200 and chat returned `choices`; the MCP endpoint exposed 110 `omniroute_*` tools;
- memory returned `200` on `/api/health`, rejected `/mcp` and `/api` without a key with `401`, completed `initialize`/`tools/list` with 27 tools, and passed a `memory_store` → `memory_search` round-trip with later cleanup;
- memory survived a Pod restart; the Memento migration finished with 45 of 45 memories;
- the **AI Services - Homelab** dashboard loaded in Grafana and all five PrometheusRule rules were validated, including a temporary Probe test that fired and resolved an alert;
- the consistent backup produced a PV snapshot containing both `ai/memory-data` and `ai/omniroute-data`; `restic check` found no errors.

Memory measurements also guided the limits: OmniRoute peaked at roughly 675 MiB before the heap adjustment and about 579 MiB afterward, with `OMNIROUTE_MEMORY_MB=1024`, `NODE_OPTIONS=--max-old-space-size=1024`, a 512 MiB request, and a 2 GiB limit. The memory service received a 1 GiB limit.

## What went wrong and what changed

Several corrections along the way are worth recording.

**Firecrawl MCP and the npx cache.** `npx -y firecrawl-mcp` collided in the npm cache when several sessions started at the same time (`ENOTEMPTY ... rename`). The fix was to install `firecrawl-mcp@3.43.1` at a fixed version and use the absolute binary path in the client, keeping `FIRECRAWL_API_URL` pointing to the self-hosted instance. The old example was also removed from the catalog.

**OmniRoute MCP was not at `/v1`.** The OpenAI-compatible API and MCP are different surfaces. The correct endpoint is `/api/mcp/stream`, and the server needed to be enabled at runtime; the setting persisted in SQLite. After restoring an old PVC, MCP must be re-enabled or the `PATCH /api/settings` request repeated.

**The memory key.** There is no default value: the key is `MCP_API_KEY` from the `memory-secrets` Secret. For developers on the LAN, the portal prompt includes an SSH command that extracts the value from SOPS on the host without printing it to the terminal; the client variable is `MEMORY_API_KEY`, used as `{env:MEMORY_API_KEY}` in OpenCode. The current design uses a shared service key; if individual revocation per consumer is required, a proxy or separate instances will be needed.

**Tailscale: an API token is not a node auth key.** The first attempt failed with `key cannot be used for node auth`. The value was an API access token (`tskey-api-...`), not a node auth key (`tskey-auth-...`). The Ansible role now validates the prefix before calling `tailscale up`, uses a temporary root-only file instead of passing the key as an argument, and displays a sanitized error. The firewall was applied in a trial with automatic five-minute rollback and confirmed before the deadline.

**Backups: stale lock, missing retention, and wrong grouping.** The backup test exposed a Restic lock from September that blocked `forget --prune`, causing R2 to accumulate about 18 GiB. In addition, PV snapshots (`k3s-persistent-volumes`) had no retention in any script, and `restic forget` without `--group-by host,tags` kept each daily archive in its own group. The fixes: `restic unlock` before operations, `7 daily / 4 weekly / 2 monthly` retention for the control plane and `4 weekly / 2 monthly` for PVs, a single weekly `restic prune`, and `HOME=/root` in the services. The repository dropped to 5.37 GiB across 361 objects (14 snapshots), confirmed by listing the bucket directly; the R2 dashboard still displayed the old value because aggregated metrics lag behind.

## Operation and rotation

The full runbook lives in `docs/ai-services.md`. The most-used host commands are:

```bash
make ai-validate        # offline validation: tests, manifests, catalog x Ingress/Terraform/Probes
make ai-status          # deployments, pods, PVCs, Ingress, Probes, Flux, and Firecrawl
make ai-hub-test        # status.json, Firecrawl scrape, and public block
make ai-router-test     # requires OMNIROUTE_API_KEY
make ai-memory-test     # requires MEMORY_API_KEY
make backup-run         # local backup + upload to R2
make restic-r2-check    # remote repository integrity
make restic-r2-maintenance # manual retention/prune/check
make dr-readiness       # read-only DR audit
```

To rotate a key, edit the corresponding SOPS Secret, reconcile `ai-secrets`, and restart the Deployment. In OmniRoute, **do not change `STORAGE_ENCRYPTION_KEY` without planning for the loss of provider connections stored in SQLite**. For memory, rotating `MCP_API_KEY` requires updating `MEMORY_API_KEY` in every consumer. The portal itself stores no credentials: it only contains the catalog, examples, and prompts.

## Limits and what was not validated yet

The design has explicit limits. LAN-only access does not replace per-user authentication; Firecrawl, for example, has no API key in the current profile and relies on the network boundary. OmniRoute and memory are single-writer SQLite services running with one `Recreate` replica; there is no high availability. OmniRoute depends on the keys and terms of service of the configured providers.

At the time this text was closed, the actual external Tailscale validation from outside the LAN (approved route, Split DNS, and `dig`/`curl` of the hostnames), the targeted restore of the `ai` databases from R2, and complete onboarding in a clean client using only the portal prompts were still pending. The isolated-host DR rehearsal and revalidating the firewall with `tailscale0` after a reboot had also not been executed. The article distinguishes those points from what was actually tested.

The biggest lesson was that “service is running” is only the beginning. A catalog and status view help the next agent integrate, but the platform becomes trustworthy only when every credential, persisted setting, and volume has a path for rotation, backup, and restore — and when the limits of what has been validated are written down.

## References

- [AI services runbook](https://github.com/guionardo/guiosoft-k3s-lab/blob/main/docs/ai-services.md)
- [ADR — Private AI services in the homelab](https://github.com/guionardo/guiosoft-k3s-lab/blob/main/docs/adr/ADR-ai-services-private-platform.md)
- [Implementation plan](https://github.com/guionardo/guiosoft-k3s-lab/blob/main/docs/superpowers/specs/2026-12-16-ai-services-platform-design.md)
- [OmniRoute](https://github.com/cheaper-inference/OmniRoute)
- [mcp-memory-service](https://github.com/doobidoo/mcp-memory-service)
- [Model Context Protocol](https://modelcontextprotocol.io/)
- [Tailscale subnet routers](https://tailscale.com/kb/1019/subnets)
- [SOPS](https://getsops.io/) and [Flux](https://fluxcd.io/)
- [Firecrawl](https://docs.firecrawl.dev/)
