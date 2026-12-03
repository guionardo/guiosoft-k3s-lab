# El problema de los backups consistentes en Kubernetes

Después de tres rehearsals de Disaster Recovery ya podía reconstruir el control plane, restaurar PersistentVolumes, cargar imágenes OCI sin Internet y arrancar workloads en otra máquina. Pero quedaba un problema conceptual.

Tenía un backup del control plane y otro de los volúmenes. **Eso no significaba que tuviera un estado consistente del sistema.**

## ¿Qué hace que un backup sea consistente?

Integridad y consistencia son propiedades diferentes. Un checksum puede confirmar que los bytes de un archivo no han cambiado, pero no demuestra que los datos representen un estado válido de la aplicación ni que varios archivos representen el mismo estado lógico.

Imagina una tienda que registra pedidos en una base de datos y guarda sus facturas en otro volumen. A las 10:00 se realiza el backup de las facturas; a las 10:05 se registra un pedido nuevo y se genera su factura; a las 10:10 se realiza el backup de la base de datos. Al restaurar ambas copias, existe el pedido, pero falta su factura. Los dos backups pueden estar íntegros aunque el conjunto sea inconsistente.

```mermaid
sequenceDiagram
    participant F as Volumen de facturas
    participant A as Aplicacion
    participant D as Base de datos
    Note over F: 10:00 - backup
    A->>D: 10:05 - registrar pedido
    A->>F: 10:05 - guardar factura
    Note over D: 10:10 - backup
    Note over F,D: Restore: pedido sin factura
```

Este escenario es ilustrativo. En Kubernetes, el problema análogo implica la relación entre los recursos declarados en el control plane y los datos persistentes de las aplicaciones.

### Snapshots, WAL y quiesce

Un snapshot registra un estado de los datos para su recuperación posterior. Según el mecanismo, puede representar un instante del almacenamiento o una captura realizada durante un intervalo. Copiar archivos mientras la aplicación escribe no equivale automáticamente a un snapshot atómico.

- **Crash-consistent:** representa un estado recuperable similar al de una interrupción abrupta, cuando las garantías del mecanismo de captura y de la aplicación permiten esa recuperación.
- **Application-consistent:** conserva las condiciones necesarias para que la aplicación recupere un estado lógico válido, por ejemplo, mediante mecanismos nativos de backup o coordinación de escrituras.
- **WAL (Write-Ahead Log):** registro de cambios escrito antes de aplicarlos definitivamente a los datos; puede ayudar a recuperar operaciones tras una interrupción, según las garantías de cada implementación.
- **Quiesce:** colocar temporalmente los componentes que escriben datos (writers) en un estado sin nuevas escrituras, esperando su parada controlada u otra confirmación adecuada.

Un recovery set asocia los artefactos de recuperación, sus identificadores y sus instantes de captura. En este proyecto, la estrategia consiste en coordinar los backups mientras los writers definidos están detenidos. Esto reduce la ventana de divergencia, pero no demuestra atomicidad distribuida ni garantiza la consistencia de dependencias fuera de ese alcance.

La ventana de captura tampoco debe confundirse con el tiempo total de indisponibilidad: los writers pueden reanudarse después de finalizar el backup.

## Dos backups correctos pueden producir un restore incorrecto

```mermaid
timeline
    title Dos backups válidos, momentos diferentes
    10h00 : Backup del control plane
    10h10 : La aplicación sigue escribiendo
    10h20 : Backup de persistent volumes
```

Ambos backups pueden ser técnicamente válidos y representar instantes diferentes. En mi laboratorio esto se hizo tangible cuando Tempo tuvo que manejar un bloque WAL incompleto durante un restore anterior.

## La idea: bounded-consistency recovery set

```mermaid
flowchart LR
    P[Preflight] --> Q[Quiesce de writers persistentes]
    Q --> CP[Capturar control plane]
    CP --> PV[Capturar PVs]
    PV --> M[Registrar IDs + timestamps exactos]
    M --> R[Restaurar writers]
    R --> V[Verificación independiente]
```

No estoy afirmando atomicidad distribuida. Estoy afirmando que conozco y puedo medir el intervalo durante el cual los writers permanecen quiesced mientras se capturan ambos lados del backup.

## Quiesce sin luchar contra operadores

Grafana, Tempo y Loki son StatefulSets que pueden reducirse de forma controlada. Prometheus está gestionado por Prometheus Operator, así que cambio temporalmente `spec.replicas` del recurso Prometheus en lugar de luchar contra el StatefulSet generado.

El proceso es fail-closed: no hago force-delete de Pods writers de producción para conseguir un backup. Si el quiesce gracioso no termina dentro del límite, el backup consistente falla.

## Fallar antes de interrumpir writers

El orquestador valida la API K3s, herramientas y el repositorio Restic/R2 antes del quiesce. Retención, prune e integridad se ejecutan después de restaurar los writers. La ventana crítica contiene únicamente el trabajo que realmente necesita consistencia.

## Identidad exacta de los artefactos

El recovery set abandona “restaurar el backup más reciente” y registra IDs y timestamps exactos.

```mermaid
timeline
    title Primer recovery set consistente exitoso
    11h42m34sZ : Writers quiesced
    11h42m39sZ : Snapshot del control plane
    11h43m00sZ : Snapshot de PVs
    11h43m38sZ : Ventana de backup completa
    11h44m21sZ : Writers restaurados
```

| Campo | Valor |
|---|---|
| `backup_set_id` | `20260916T114220Z` |
| Snapshot control plane | `6709a967...f3882` |
| Snapshot PV | `1830fedf...190e` |
| Ventana de consistencia | **64 segundos** |
| Resultado | `PASS` |

## Verificar el verificador

Que el orquestador diga `PASS` tampoco es evidencia suficiente. Un verificador independiente reabre el repositorio off-host y comprueba metadata, ambos snapshot IDs exactos, timestamps reales, el archive de control plane registrado, el root esperado de PVs y que los timestamps estén dentro de la ventana.

```mermaid
flowchart LR
    O[Orquestador de backup] --> Set[Recovery set]
    Set --> Repo[(Restic / R2)]
    V[Verificador independiente] --> Repo
    V --> Check{IDs, timestamps, paths y ventana coinciden?}
    Check -->|sí| Pass[PASS]
```

## La concurrencia de backups también es estado

Los workflows diario y semanal comparten `/run/lock/guiosoft-k3s-backup.lock`. El wrapper semanal mantiene el lock durante captura, verificación y mantenimiento Restic posterior, evitando que otro proceso cambie el contexto del repositorio durante la verificación.

## Del recovery set a un bundle portátil

```mermaid
flowchart LR
    Set[backup_set_id exacto] --> CP[Snapshot exacto control plane]
    Set --> PV[Snapshot exacto PV]
    CP --> B[Bundle DR portátil v2]
    PV --> B
    OCI[Imágenes OCI offline] --> B
    Tools[Recovery tooling] --> B
    Meta[Metadata + checksums] --> B
```

El primer bundle v2 se construyó a partir del recovery set de 64 segundos y pasó su verificación completa.

## Qué cambió en mi definición de backup

Al principio backup significaba aproximadamente “el archivo existe fuera del servidor”. Después de los rehearsals significa que artefacto y checksum existen, snapshot y timestamp exactos son conocidos, la relación CP/PV está registrada, el restore fue ejercitado, imágenes y tooling están disponibles offline, los secrets tienen recuperación independiente y las postcondiciones se verifican.

Es más trabajo, pero transforma backup de una esperanza en una propiedad comprobable del sistema.

## Dónde está el proyecto ahora

El homelab combina infraestructura del host declarada con Ansible, recursos externos con Terraform, workloads reconciliados por Flux, secrets cifrados con SOPS + age, métricas/logs/traces correlacionados, backup off-host con Restic/R2, rehearsals completos de DR, recovery OCI offline, RTO medido, recovery sets acotados, bundle DR portátil ligado a snapshots exactos, guards fail-closed y separación declarativa entre producción y DR.

La parte más interesante del laboratorio ya no es Kubernetes en sí. Es usar un entorno pequeño para ejercitar preguntas que también aparecen en sistemas mucho mayores: **¿el estado está declarado? ¿es observable? ¿es recuperable? ¿podemos demostrarlo?**

---

Proyecto: `guionardo/guiosoft-k3s-lab`.
