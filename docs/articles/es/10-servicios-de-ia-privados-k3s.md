# Servicios de IA privados en K3s: portal, enrutador y memoria para agentes

Después de llevar la observabilidad, GitOps, los backups y Firecrawl a K3s, faltaba una capa para el uso cotidiano de agentes de IA. Cada herramienta guardaba su propia configuración de modelos y memoria, y Firecrawl parecía un caso aislado. No había un lugar común para descubrir servicios, saber cómo configurarlos y compartir capacidades sin exponer nada en Internet.

En este artículo describo lo que se construyó en el namespace `ai`: un portal estático que enseña a los agentes a configurar cada servicio, OmniRoute como gateway compatible con OpenAI, `mcp-memory-service` para memoria compartida y la inclusión de Firecrawl en el mismo catálogo y estado. También registro las decisiones, las pruebas realizadas y los ajustes que solo aparecieron durante la operación — incluidos los que todavía no se validaron por completo.

## ¿Qué problema resuelve esta capa?

Las herramientas de IA con soporte de MCP (Model Context Protocol) pueden comunicarse con servidores que exponen herramientas, recursos y prompts. Pero cada cliente necesita saber dónde están esos servidores, qué transporte usar, cómo autenticarse y cómo validar la conexión. Copiar instrucciones separadas a cada máquina funciona hasta que cambia una dirección.

Por el lado de los modelos, es común que cada agente guarde una clave de proveedor distinta. Eso dificulta cambiar de proveedor, seguir el consumo y respetar los límites de uso. Un gateway compatible con OpenAI centraliza esa relación: el cliente habla con una sola API `/v1` y el enrutador reenvía la petición al proveedor configurado.

La memoria compartida resuelve otro problema: las decisiones, los hechos y las preferencias no deben quedar atrapados en una sesión ni en una computadora. Un servidor MCP respaldado por una base vectorial permite que un agente guarde información y otro la recupere mediante búsqueda semántica.

La restricción principal era la exposición. Estos servicios guardan claves de proveedores y datos de memoria. No debían quedar abiertos en Internet ni depender de un proveedor de identidad dedicado en esta etapa. La elección fue mantenerlos accesibles solo en la LAN y, cuando fuera necesario, por la tailnet mediante Tailscale.

## Arquitectura

El namespace `ai` reúne el portal, OmniRoute con su Redis interno y el servicio de memoria. Firecrawl sigue en el namespace `firecrawl`, sin migración de datos, pero aparece en el catálogo y en el estado del portal.

```mermaid
flowchart LR
    LAN["LAN 192.168.88.0/24"] --> DNS["MikroTik split-DNS"]
    EXT["Fuera de la LAN"] -->|Tailscale subnet router| TS["tailscale0"]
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

Los hostnames siguen el patrón LAN-only ya usado en el laboratorio: el split-DNS del MikroTik apunta `hub`, `router`, `memory` y `firecrawl` `.guiosoft.info` a `192.168.88.9`; el Ingress de Traefik usa certificados `mkcert`; y el Cloudflare Tunnel devuelve `http_status:404` antes del wildcard público.

| Servicio | Endpoint | Autenticación | Persistencia |
| --- | --- | --- | --- |
| AI Hub | `https://hub.guiosoft.info` | ninguna (LAN/tailnet) | catálogo en Git; `status.json` en `emptyDir` |
| OmniRoute | `https://router.guiosoft.info` (`/v1`, dashboard, MCP) | API key por consumidor; login de admin | PVC `omniroute-data` + Redis interno |
| Memoria | `https://memory.guiosoft.info` (`/mcp`, `/api`, dashboard) | API key Bearer/X-API-Key | PVC `memory-data` con SQLite-vec |
| Firecrawl | `http://firecrawl.guiosoft.info` | sin API key en el perfil actual | namespace y stack existentes |

## Decisiones que moldearon el diseño

**Portal estático, sin estado de aplicación.** El catálogo vive en `catalog.yaml` en el repositorio y un script genera `index.html` y `catalog.json`. El HTML lo sirve un nginx unprivileged fijado por digest, sin base de datos ni escritura en runtime. Un sidecar en Python consulta los Probes de Prometheus y escribe `status.json` cada minuto. Si Prometheus falla, el portal sigue respondiendo y el estado queda `unknown`; ningún secreto entra en el catálogo.

**Un único hostname y un único puerto para OmniRoute.** El dashboard y `/v1` conviven en `router.guiosoft.info` en el puerto `20128`; el WebSocket auxiliar queda en loopback. El Redis interno atiende el rate limit y el estado. `REQUIRE_API_KEY=true` garantiza que las llamadas de inferencia sin credencial reciban `401`.

**MCP en OmniRoute es independiente de la API de modelos.** El endpoint MCP Streamable HTTP está en `/api/mcp/stream`; `/v1` es solo la API compatible con OpenAI. La configuración `mcpEnabled=true`/`mcpTransport=streamable-http` queda persistida en el SQLite del PVC, fuera de Git. Eso debe estar en el runbook de restauración: un backup antiguo puede volver con MCP deshabilitado.

**Memoria con embeddings locales.** `mcp-memory-service` se ejecuta con SQLite-vec en un PVC de 5 GiB y embeddings locales ONNX (`all-MiniLM-L6-v2`). La decisión salió de mediciones, no de una preferencia: el servicio consumió alrededor de 261 MiB en operación y unos 266 MiB de pico en este entorno, un costo compatible con el nodo. OAuth, mDNS y el acceso anónimo quedaron desactivados.

**Claves manuales en SOPS.** Las claves de proveedores, los secretos de OmniRoute y la API key de la memoria están en Secrets SOPS+age en `kubernetes/secrets/ai/`. Los consumidores reciben sus credenciales fuera de Git y del portal. El `INITIAL_PASSWORD` de OmniRoute solo siembra el hash en el primer arranque; no existe una contraseña predeterminada utilizable.

**Firecrawl fuera del namespace `ai`.** Mover Firecrawl implicaría lidiar con su stack existente sin un beneficio inmediato. Se lo incluyó en el catálogo, el estado y los prompts del portal como un servicio de IA en otro namespace — una decisión que mantiene acotado el alcance de la migración.

**Tailscale en lugar de WireGuard en el MikroTik.** El router es un hEX lite con RouterOS 6.49.23, sin WireGuard y detrás de NAT doble. El host Debian ya tiene `/dev/net/tun`, así que Tailscale actúa como subnet router para `192.168.88.0/24`. El preflight de Ansible, que antes exigía la ausencia de `tailscale0`, pasó a validar el TUN, el servicio y el backend. El firewall del host permite `tailscale0` desde `100.64.0.0/10` solo en los puertos administrativos (22, 80, 443 y 6443).

## Cómo se hizo el despliegue por etapas

El trabajo se dividió en fases con validación y rollback antes de avanzar:

1. decisiones registradas en un ADR y en un plan versionado;
2. fundación del namespace `ai` con Flux (`ai-namespace` → `ai-secrets` → `ai-apps`) y el portal;
3. OmniRoute, Redis, Secrets SOPS, Ingress, Probe y catálogo;
4. `mcp-memory-service`, migración best-effort de 45 memorias de Memento y validaciones de escritura, lectura y persistencia;
5. entrada completa de Firecrawl en el catálogo y el estado;
6. dashboard de Grafana, reglas de alerta, recolección de logs en Loki e inclusión de los PVCs en backup/DR;
7. Tailscale, firewall y documentación de red;
8. cierre con `docs/ai-services.md`, targets de estado/validación y checklist de reconstrucción.

Cada etapa se probó por separado. La validación incluyó `make ai-hub-test`, `make ai-router-test` y `make ai-memory-test`, además de `make ai-validate`, que hoy ejecuta 20 pruebas offline y verifica catálogo, Ingress, reglas `404` de Terraform, Probes y manifests.

## Evidencia observada

En el estado validado el 16 y 17 de diciembre de 2026:

- `status.json` devolvía `up` para `hub`, `router`, `memory` y `firecrawl`;
- `ai-hub`, `memory`, `omniroute` y `redis` estaban `1/1`, con Pods `Running` sin reinicios; los tres PVCs estaban `Bound`;
- OmniRoute respondía `401` sin clave en `/v1/models` y `/v1/chat/completions`; con la clave correcta, `/v1/models` devolvió 200 y el chat devolvió `choices`; el endpoint MCP exponía 110 herramientas `omniroute_*`;
- la memoria respondía `200` en `/api/health`, rechazaba `/mcp` y `/api` sin clave con `401`, completaba `initialize`/`tools/list` con 27 herramientas y superaba un round-trip `memory_store` → `memory_search` con limpieza posterior;
- la memoria sobrevivió a un reinicio del Pod; la migración de Memento terminó con 45 memorias de 45;
- el dashboard **AI Services - Homelab** se cargó en Grafana y las cinco reglas de la PrometheusRule se validaron, incluida una prueba con un Probe temporal que disparó y resolvió una alerta;
- el backup consistente incluyó un snapshot de PV con `ai/memory-data` y `ai/omniroute-data`; `restic check` no encontró errores.

Las mediciones de memoria también orientaron los límites: OmniRoute tuvo un pico aproximado de 675 MiB antes de ajustar el heap y alrededor de 579 MiB después, con `OMNIROUTE_MEMORY_MB=1024`, `NODE_OPTIONS=--max-old-space-size=1024`, request de 512 MiB y límite de 2 GiB. El servicio de memoria quedó con un límite de 1 GiB.

## Qué salió mal y qué cambió

El camino tuvo correcciones importantes que vale la pena registrar.

**Firecrawl MCP y la caché de npx.** El comando `npx -y firecrawl-mcp` chocaba en la caché de npm cuando varias sesiones arrancaban al mismo tiempo (`ENOTEMPTY ... rename`). La corrección fue instalar `firecrawl-mcp@3.43.1` de forma fija y usar el binario absoluto en el cliente, manteniendo `FIRECRAWL_API_URL` apuntando a la instancia self-hosted. El ejemplo antiguo también salió del catálogo.

**El MCP de OmniRoute no estaba en `/v1`.** La API compatible con OpenAI y MCP son superficies diferentes. El endpoint correcto es `/api/mcp/stream`, y el servidor debía habilitarse en runtime; la configuración persistió en SQLite. Después de restaurar un PVC antiguo, hay que volver a habilitar MCP o repetir el `PATCH /api/settings`.

**La clave de la memoria.** No hay valor default: la clave es `MCP_API_KEY` del Secret `memory-secrets`. Para desarrolladores en la LAN, el prompt del portal incluye un comando SSH que extrae el valor del SOPS en el host sin imprimirlo en la terminal; la variable del cliente es `MEMORY_API_KEY`, usada como `{env:MEMORY_API_KEY}` en OpenCode. El diseño actual usa una clave de servicio compartida; si se requiere revocación individual por consumidor, hará falta un proxy o instancias separadas.

**Tailscale: un API token no es una node auth key.** El primer intento falló con `key cannot be used for node auth`. El valor era un API access token (`tskey-api-...`), no una auth key de nodo (`tskey-auth-...`). El rol de Ansible pasó a validar el prefijo antes de llamar a `tailscale up`, a usar un archivo temporal root-only en lugar de pasar la clave como argumento y a mostrar el error sanitizado. El firewall se aplicó en un trial con rollback automático de cinco minutos y se confirmó antes del plazo.

**Backup: lock stale, retención ausente y agrupación incorrecta.** La prueba de backup expuso un lock de Restic de septiembre que bloqueaba `forget --prune`, haciendo que R2 acumulara unos 18 GiB. Además, los snapshots de PVs (`k3s-persistent-volumes`) no tenían retención en ningún script, y `restic forget` sin `--group-by host,tags` mantenía cada archive diario en su propio grupo. Las correcciones: `restic unlock` antes de las operaciones, retención `7 daily / 4 weekly / 2 monthly` para el control plane y `4 weekly / 2 monthly` para PVs, un único `restic prune` semanal y `HOME=/root` en los services. El repositorio bajó a 5,37 GiB en 361 objetos (14 snapshots), confirmado listando el bucket directamente; el dashboard de R2 todavía mostraba el valor anterior por la demora de las métricas agregadas.

## Operación y rotación

El runbook completo está en `docs/ai-services.md`. Los comandos más usados en el host son:

```bash
make ai-validate        # validación offline: pruebas, manifests, catálogo x Ingress/Terraform/Probes
make ai-status          # deployments, pods, PVCs, Ingress, Probes, Flux y Firecrawl
make ai-hub-test        # status.json, scrape de Firecrawl y bloqueo público
make ai-router-test     # requiere OMNIROUTE_API_KEY
make ai-memory-test     # requiere MEMORY_API_KEY
make backup-run         # backup local + envío a R2
make restic-r2-check    # integridad del repositorio remoto
make restic-r2-maintenance # retención/prune/check manuales
make dr-readiness       # auditoría read-only de DR
```

Para rotar una clave, edite el Secret SOPS correspondiente, reconcilie `ai-secrets` y reinicie el Deployment. En OmniRoute, **no cambie `STORAGE_ENCRYPTION_KEY` sin planificar la pérdida de las conexiones de proveedor guardadas en SQLite**. En la memoria, rotar `MCP_API_KEY` exige actualizar `MEMORY_API_KEY` en todos los consumidores. El portal en sí no guarda credenciales: solo contiene catálogo, ejemplos y prompts.

## Límites y lo que todavía no se validó

El diseño tiene límites explícitos. El acceso LAN-only no reemplaza la autenticación por usuario; Firecrawl, por ejemplo, no tiene API key en el perfil actual y depende de la frontera de red. OmniRoute y la memoria son servicios single-writer sobre SQLite y corren con una réplica `Recreate`; no hay alta disponibilidad. OmniRoute depende de las claves y los términos de uso de los proveedores configurados.

Al cerrar este texto, la validación externa real de Tailscale desde fuera de la LAN (ruta aprobada, Split DNS y `dig`/`curl` de los hostnames), la restauración dirigida de las bases de `ai` desde R2 y el onboarding completo en un cliente limpio usando solo los prompts del portal seguían pendientes. El rehearsal de DR en un host aislado y la revalidación del firewall con `tailscale0` después de un reboot tampoco se habían ejecutado. El artículo distingue esos puntos de lo que se probó efectivamente.

El mayor aprendizaje fue que «servicio funcionando» es solo el comienzo. El catálogo y el estado ayudan al próximo agente a integrarse, pero la plataforma solo se vuelve confiable cuando cada credencial, configuración persistida y volumen tiene un camino de rotación, backup y restauración — y cuando los límites de lo validado quedan escritos.

## Referencias

- [Runbook de los servicios de IA](https://github.com/guionardo/guiosoft-k3s-lab/blob/main/docs/ai-services.md)
- [ADR — Servicios de IA privados en el homelab](https://github.com/guionardo/guiosoft-k3s-lab/blob/main/docs/adr/ADR-ai-services-private-platform.md)
- [Plan de implementación](https://github.com/guionardo/guiosoft-k3s-lab/blob/main/docs/superpowers/specs/2026-12-16-ai-services-platform-design.md)
- [OmniRoute](https://github.com/cheaper-inference/OmniRoute)
- [mcp-memory-service](https://github.com/doobidoo/mcp-memory-service)
- [Model Context Protocol](https://modelcontextprotocol.io/)
- [Tailscale subnet routers](https://tailscale.com/kb/1019/subnets)
- [SOPS](https://getsops.io/) y [Flux](https://fluxcd.io/)
- [Firecrawl](https://docs.firecrawl.dev/)
