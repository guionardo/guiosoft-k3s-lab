# Midiendo Disaster Recovery: reduciendo el RTO un 29,9%

Después de restaurar con éxito mi clúster K3s en una segunda máquina, podría haber terminado diciendo “Disaster Recovery probado con éxito”. Pero esa frase esconde una pregunta importante: **¿cuánto tiempo tarda realmente la recuperación?**

Empecé a tratar los rehearsals no solamente como pruebas funcionales, sino como experimentos medibles.

## RTO y RPO: ¿cuánto tiempo y cuántos datos podemos perder?

Una estrategia de recuperación debe responder a dos preguntas diferentes:

- **Recovery Time Objective (RTO):** objetivo de tiempo para restablecer un servicio después de una interrupción.
- **Recovery Point Objective (RPO):** objetivo de pérdida de datos tolerable, expresada como un intervalo de tiempo anterior a la interrupción.

Imagina una aplicación de pedidos con un RTO de dos horas y un RPO de 15 minutos. Si ocurre un fallo a las 10:00, el objetivo es restablecer la operación antes de las 12:00 y recuperar un estado de los datos correspondiente, como mínimo, a las 09:45.

```mermaid
flowchart LR
    A[09:45: punto de recuperacion objetivo] -->|RPO: 15 min| B[10:00: fallo]
    B -->|RTO: 2 horas| C[12:00: plazo de recuperacion]
```

Estos valores son hipotéticos. Un backup programado cada 15 minutos no garantiza por sí solo el cumplimiento del RPO: el artefacto debe estar íntegro, disponible y ser restaurable. Del mismo modo, un objetivo de dos horas no demuestra que el servicio pueda recuperarse en ese plazo.

### Objetivos, mediciones y criterios de éxito

RTO y RPO son objetivos definidos según las necesidades del servicio. En este artículo, **RTO observado** designa la duración medida entre T0 y T1 durante un rehearsal, no un compromiso de disponibilidad en producción. Un incidente real puede incluir etapas adicionales, como detección, movilización del equipo y obtención de hardware.

Medir la pérdida efectiva de datos también exigiría identificar el último estado recuperable y compararlo con el estado anterior al fallo. Los timestamps de los backups son evidencias útiles, pero no demuestran por sí solos la consistencia de los datos recuperados.

Antes de iniciar la prueba, es necesario definir qué significa estar recuperado. En el homelab, el criterio es un conjunto verificable de workloads y volúmenes recuperados, manteniendo los controles de aislamiento, no simplemente el arranque de Kubernetes.

## El cronómetro debe empezar antes de la parte cómoda

T0 se registra antes del bootstrap de K3s en el target DR. El RTO observado incluye bootstrap, scripts, esperas, intervención del operador y tiempo investigando problemas encontrados durante el proceso.

```mermaid
flowchart LR
    T0[T0: antes del bootstrap K3s] --> B[Bootstrap]
    B --> R[Restore]
    R --> F[Correcciones / intervención]
    F --> V[Verificación]
    V --> T1[T1: DR operacionalmente verificable]
```

Eso empeora el número y mejora la información.

## Rehearsal #2

| Medición | Valor |
|---|---|
| T0 | `2026-09-16T02:11:56Z` |
| T1 | `2026-09-16T03:19:05Z` |
| RTO observado | `4029 s = 1h 07m 09s` |

En T1 los cuatro workloads persistentes estaban Ready, los PV/PVC estaban Bound a `guionote-hp`, Flux seguía suspendido, `cloudflared` estaba en cero réplicas y la barrera WAN continuaba activa.

## Automatizar lo que enseña el rehearsal

El segundo rehearsal expuso pasos manuales y suposiciones frágiles. Se convirtieron en preflight por etapas, neutralización idempotente, assertions del estado restaurado, remapeo seguro de PVs, preload OCI, activación controlada, checkpoints, reporting automático y un kit offline autocontenido.

Una regla se repitió: **que un comando termine correctamente no demuestra que su postcondición se haya alcanzado.**

## Rehearsal #3

```mermaid
xychart-beta
    title "RTO observado por rehearsal"
    x-axis ["#2", "#3"]
    y-axis "Segundos" 0 --> 4500
    bar [4029, 2823]
```

| Medición | Rehearsal #2 | Rehearsal #3 |
|---|---:|---:|
| RTO | `1h07m09s` | `47m03s` |
| Segundos | 4029 | 2823 |
| Delta |  | `-1206 s` |
| Mejora |  | `~29,9%` |

No eliminé del cronómetro el tiempo de debugging para obtener un número más bonito. Aun así, el RTO observado cayó aproximadamente veinte minutos.

## ¿Qué estaba saludable al final?

```mermaid
flowchart LR
    Node[guionote-hp Ready] --> T[Tempo Ready]
    Node --> L[Loki Ready]
    Node --> P[Prometheus Ready]
    Node --> G[Grafana Ready]
```

Los cuatro pares PV/PVC estaban Bound con paths DR y affinity a `guionote-hp`. Nueve imágenes OCI estaban instaladas mediante preload nativo de K3s. Flux seguía suspendido, `cloudflared` en cero réplicas, el aislamiento WAN activo y producción operativa.

## Los bugs encontrados forman parte del resultado

Tres hallazgos se volvieron invariantes: la neutralización debe verificar postcondiciones; el remapeo PV debe aceptar el node DR futuro; el reset debe eliminar checkpoints antiguos. El reset fue reforzado además con guards de paths destructivos y `PREFLIGHT_ONLY`.

## RPO tampoco es un único número

Los backups de control plane y PV se habían capturado en momentos diferentes. Decir “el RPO es X” ocultaba esa diferencia. Empecé a registrar el timestamp real de cada snapshot, lo que llevó posteriormente a crear un par formal control-plane + PV mientras los writers persistentes permanecen quiesced.

## ¿Por qué medir?

Sin medición podría escribir “restore automatizado y documentado”. Con medición puedo decir:

```text
RTO observado #2 = 1h07m09s
RTO observado #3 = 47m03s
mejora = ~29,9%
```

Y, más importante, puedo explicar **por qué** mejoró: descubrimientos operativos se convirtieron en automatización determinista.

La mayor incertidumbre restante era la consistencia entre los backups de control plane y PV. De ahí nació un recovery set con identidad propia y una ventana de consistencia medida en 64 segundos.

---

Proyecto: `guionardo/guiosoft-k3s-lab`.
