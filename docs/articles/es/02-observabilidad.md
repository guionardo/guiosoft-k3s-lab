# Observabilidad real en un Kubernetes pequeño

En la primera etapa de mi homelab Kubernetes, conseguir que los Pods estuvieran en `Running` parecía una victoria suficiente. La pregunta cambió rápidamente: **¿Running significa saludable?**

Cuando algo se vuelve lento, ¿cómo descubro si el problema está en la aplicación, el clúster, el storage o una llamada downstream? El proyecto pasó entonces a trabajar con tres señales: métricas, logs y traces.

## ¿Qué permite descubrir la observabilidad?

Monitorizar un sistema permite seguir condiciones conocidas, como la disponibilidad, el uso de CPU y la tasa de errores. La observabilidad va más allá: es la capacidad de investigar el comportamiento interno del sistema a partir de las señales que produce, incluso cuando todavía se desconoce la causa de un problema.

Imagina una API de pedidos que normalmente responde en 50 milisegundos y de repente tarda dos segundos. El proceso sigue en ejecución. ¿Cómo descubrir el motivo?

| Señal | Qué representa | Cómo ayuda en este ejemplo |
| --- | --- | --- |
| Métricas | Mediciones numéricas agregadas a lo largo del tiempo | Muestran cuándo aumentó la latencia y cuántas peticiones se vieron afectadas. |
| Logs | Registros de eventos con contexto | Pueden revelar un timeout o un error de conexión con la base de datos. |
| Traces | Recorrido de una operación por los componentes del sistema | Muestran en qué etapa la petición consumió más tiempo. |

Un trace se compone de spans, que representan operaciones individuales, como una llamada HTTP o una consulta a la base de datos. Un identificador común, el `trace_id`, permite relacionar spans de distintos servicios y localizar los logs asociados con esa petición.

```mermaid
sequenceDiagram
    participant C as Cliente
    participant A as API de pedidos
    participant B as Base de datos
    C->>A: HTTP
    A->>B: Consulta
    Note over B: Espera de 1,9 s
    B-->>A: Resultado
    A-->>C: Respuesta en 2 s
```

Estos tiempos son ilustrativos, no mediciones del homelab. Las tres señales se complementan: las métricas ayudan a identificar el alcance del problema, los logs aportan detalles y los traces permiten investigar el recorrido de una operación concreta. Ninguna garantiza por sí sola que se encuentre la causa raíz.

### De la instrumentación a la investigación

Instrumentar una aplicación significa añadir mecanismos para producir telemetría. Cada componente de la arquitectura de este artículo tiene una función:

- **Prometheus:** recopila y almacena métricas y evalúa reglas de alerta. **Alertmanager** agrupa y encamina notificaciones.
- **Grafana Alloy:** recopila y reenvía logs; **Loki** los almacena y permite consultarlos.
- **OpenTelemetry:** proporciona APIs, SDKs y convenciones de instrumentación. El **OpenTelemetry Collector** recibe, procesa y reenvía telemetría; OTLP es el protocolo utilizado en este recorrido de las trazas.
- **Tempo:** almacena trazas distribuidas y permite consultarlas.
- **Grafana:** reúne consultas, visualizaciones y navegación entre las señales.

Esta separación explica por qué instalar Grafana no basta: es necesario producir, recopilar, almacenar y correlacionar los datos que alimentan los dashboards.

Para profundizar: [OpenTelemetry](https://opentelemetry.io/docs/concepts/), [Prometheus](https://prometheus.io/docs/introduction/overview/) y [documentación de Grafana](https://grafana.com/docs/).

## La arquitectura

```mermaid
flowchart LR
    App[Aplicaciones] -->|métricas| Prom[Prometheus]
    App -->|logs| Alloy[Grafana Alloy]
    Alloy --> Loki[Loki]
    App -->|traces OTLP| OTel[OpenTelemetry Collector]
    OTel --> Tempo[Tempo]
    Prom --> Grafana[Grafana]
    Loki --> Grafana
    Tempo --> Grafana
    Alert[Alertmanager] --> Grafana
```

Usé `kube-prometheus-stack` para Prometheus, Alertmanager, Grafana, Operator, kube-state-metrics y node-exporter. Todo funciona en un único servidor, un detalle importante porque la observabilidad también consume los recursos que observa.

## No quería solamente componentes instalados

Creé un pequeño workload en Go instrumentado con OpenTelemetry y métricas Prometheus. Después evolucionó a dos servicios para validar propagación de contexto:

```mermaid
sequenceDiagram
    participant C as Cliente
    participant A as otel-go-demo
    participant B as otel-go-downstream
    participant O as OTel Collector
    participant T as Tempo
    C->>A: HTTP request
    A->>B: HTTP + W3C traceparent
    A-->>O: spans
    B-->>O: spans
    O-->>T: OTLP
```

El test genera una petición, captura su `trace_id` y busca exactamente ese trace en Tempo, confirmando ambos `service.name` dentro del mismo trace distribuido. Es muy diferente de comprobar solamente que un puerto OTLP está abierto.

## Logs y traces necesitan conversar

El mismo `trace_id` se escribe en los logs. Alloy recoge los logs de Pods mediante la API Kubernetes y los envía a Loki. El test genera una petición, captura el ID, consulta Loki con LogQL y solo termina correctamente cuando encuentra ese mismo valor.

```mermaid
flowchart LR
    R[Request] --> A[Aplicación Go]
    A -->|trace_id en log| L[Loki]
    A -->|span con el mismo trace_id| T[Tempo]
    L -->|derived field| T
    T -->|related logs| L
    L --> G[Grafana]
    T --> G
```

A partir de ahí métricas, logs y traces empezaron a funcionar como un único sistema de investigación.

## Un pequeño descubrimiento sobre Prometheus

Un test falló inicialmente porque esperaba una métrica custom antes de generar tráfico. Métricas vectoriales como `CounterVec` y `HistogramVec` no necesitan materializar una serie concreta antes de observar una combinación de labels.

El test pasó a validar `/metrics`, generar tráfico y solo entonces exigir las series `otel_demo_*`. Es un detalle pequeño, pero representa el objetivo del laboratorio: entender el comportamiento, no solamente instalar herramientas.

## Cardinalidad también forma parte del diseño

El demo limita deliberadamente las labels a `service`, `method`, `path` y `status`. Request IDs, trace IDs y URLs arbitrarias no son labels de métricas. Son excelentes datos para logs y traces, pero pueden disparar rápidamente la cardinalidad de Prometheus.

## Dashboards, alertas y coste

El dashboard declarativo acompaña tasa de requests, latencia p95, status HTTP, requests en curso, llamadas downstream, latencia downstream y errores. También añadí alertas para 5xx, p95 elevado y errores downstream persistentes.

Una medición puntual del node mostró:

| Recurso | Uso |
|---|---:|
| CPU | `782m / 13%` |
| Memoria | `8331 MiB / 52%` |

No es un benchmark. El perfil inicial de retención es deliberadamente modesto: siete días para Prometheus, 72 horas para Tempo y siete días para Loki monolítico sobre filesystem.

## ¿Por qué Alloy en vez de Promtail?

Durante la implementación, Promtail había llegado al final de su vida en marzo de 2026. Preferí Grafana Alloy, que en este clúster recoge logs mediante la API Kubernetes sin mounts privilegiados de `/var/log`.

## El resultado que importaba

```mermaid
flowchart TB
    R[Request] --> M[Métrica -> Prometheus]
    R --> T[Trace -> OTel Collector -> Tempo]
    R --> L[Log -> Alloy -> Loki]
    T <-->|correlación por trace_id| L
    M --> G[Grafana]
    T --> G
    L --> G
```

Los tests automatizados verifican targets Prometheus, salud de componentes, PVCs, métricas custom, traces distribuidos y correlación de logs.

Cuando esto funcionó apareció otro problema: podía observar la infraestructura, pero también quería poder reconstruirla. Eso llevó el proyecto hacia GitOps, SOPS y una separación más estricta entre configuración declarativa y secrets.

---

Proyecto: `guionardo/guiosoft-k3s-lab`.
