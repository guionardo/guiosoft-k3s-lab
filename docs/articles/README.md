# Série de artigos — guiosoft.info K3s Lab

Artigos para publicação sobre a evolução real do projeto `guiosoft-k3s-lab`.

A série evita o formato de tutorial linear. O objetivo é registrar decisões de engenharia, erros encontrados, validações executadas e como um homelab inicialmente simples evoluiu para uma plataforma reproduzível e recuperável.

Os artigos estão disponíveis em **Português**, **English** e **Español**. Diagramas de arquitetura e fluxo usam MermaidJS sempre que uma representação visual melhora a leitura.

## Artigos / Articles / Artículos

| # | Português | English | Español |
|---|---|---|---|
| 1 | [De um servidor Debian a uma plataforma Kubernetes em casa](01-k3s-homelab.md) | [From a Debian server to a Kubernetes platform at home](en/01-k3s-homelab.md) | [De un servidor Debian a una plataforma Kubernetes en casa](es/01-k3s-homelab.md) |
| 2 | [Observabilidade de verdade em um Kubernetes pequeno](02-observabilidade.md) | [Real observability in a small Kubernetes cluster](en/02-observability.md) | [Observabilidad real en un Kubernetes pequeño](es/02-observabilidad.md) |
| 3 | [GitOps, secrets e infraestrutura reproduzível](03-gitops-secrets-iac.md) | [GitOps, secrets, and reproducible infrastructure](en/03-gitops-secrets-iac.md) | [GitOps, secrets e infraestructura reproducible](es/03-gitops-secrets-iac.md) |
| 4 | [Backup não significa Disaster Recovery](04-backup-nao-e-dr.md) | [Backup does not mean Disaster Recovery](en/04-backup-is-not-dr.md) | [Backup no significa Disaster Recovery](es/04-backup-no-es-dr.md) |
| 5 | [Medindo Disaster Recovery: reduzindo o RTO em 29,9%](05-medindo-disaster-recovery.md) | [Measuring Disaster Recovery: reducing RTO by 29.9%](en/05-measuring-disaster-recovery.md) | [Midiendo Disaster Recovery: reduciendo el RTO un 29,9%](es/05-midiendo-disaster-recovery.md) |
| 6 | [O problema dos backups consistentes em Kubernetes](06-backup-consistente.md) | [The problem of consistent backups in Kubernetes](en/06-consistent-backups.md) | [El problema de los backups consistentes en Kubernetes](es/06-backups-consistentes.md) |
| 7 | [Do `docker save` ao `docker push`: imagens OCI sem privilégio no nó](07-registry-oci-push.md) | [From `docker save` to `docker push`: OCI images without node privilege](en/07-registry-oci-push.md) | [De `docker save` a `docker push`: imágenes OCI sin privilegios en el nodo](es/07-registry-oci-push.md) |
| 8 | [Keycloak como broker OIDC: identidade sem acoplar ao provedor](08-keycloak-oidc.md) | [Keycloak as an OIDC broker: identity without coupling to the provider](en/08-keycloak-oidc.md) | [Keycloak como broker OIDC: identidad sin acoplarse al proveedor](es/08-keycloak-oidc.md) |
| 9 | [Firecrawl self-hosted no K3s: do Docker Compose ao GitOps](09-firecrawl-self-hosted-k3s.md) | [Self-hosted Firecrawl on K3s: from Docker Compose to GitOps](en/09-firecrawl-self-hosted-k3s.md) | [Firecrawl self-hosted en K3s: de Docker Compose a GitOps](es/09-firecrawl-self-hosted-k3s.md) |
| 10 | [Serviços de IA privados no K3s: portal, roteador e memória para agentes](10-servicos-de-ia-privados-k3s.md) | [Private AI services on K3s: a portal, router, and memory for agents](en/10-private-ai-services-k3s.md) | [Servicios de IA privados en K3s: portal, enrutador y memoria para agentes](es/10-servicios-de-ia-privados-k3s.md) |

## Linha editorial

Os textos foram escritos a partir do que foi efetivamente implementado e validado neste repositório. Números de versões, RTO, janelas de consistência e resultados de testes devem ser atualizados se novos rehearsals alterarem o estado do projeto antes da publicação.

A intenção é publicar os artigos separadamente, mantendo cada texto autocontido e usando o final de um artigo como ponte natural para o próximo. As três versões linguísticas devem permanecer estruturalmente alinhadas, preservando os mesmos fatos, medições e diagramas.

## Catálogo de publicação

O arquivo `catalog.json` é a fonte canônica dos metadados necessários para
publicar esta série no portal Astro `guionardo/guionardofurlan.com.br`. Ele
relaciona, por artigo, os três fontes PT/EN/ES, `translationKey`, slugs,
descrições, tags e nomes de arquivo de destino.

Para adicionar uma nova parte à série, crie os três Markdown numerados e inclua
uma única entrada no catálogo. O validador exige que o conjunto esteja completo
nos três idiomas. O importador do portal descobre a nova parte pelo catálogo,
sem exigir alteração em seu código. Uma entrada pode declarar `"draft": true`
para gerar os três arquivos no portal como rascunhos até a autorização de
publicação.
