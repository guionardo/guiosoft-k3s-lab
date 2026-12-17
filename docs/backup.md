# Backup and restore

## Escopo atual

O cluster atual é single-node e usa o datastore SQLite padrão do K3s. A estratégia desta fase cobre:

- backup local verificável do datastore e do server token;
- restore rehearsal não destrutivo;
- agendamento via systemd;
- retenção local;
- cópia off-host cifrada com Restic para Cloudflare R2;
- retenção remota gerenciada pelo próprio Restic;
- inventário read-only de PVCs/PVs para preparar a estratégia de dados de aplicações.

O staging local usa:

```text
/srv/k3s/backups/k3s
```

que aponta para o disco físico de backup local já reservado no layout de storage.

## Backup local

Para K3s com SQLite, preservamos:

```text
/var/lib/rancher/k3s/server/db/
/var/lib/rancher/k3s/server/token
```

O script `scripts/k3s-backup.sh` exige root, confirma SQLite, aborta se detectar embedded etcd, inclui o server token, gera archive `0600`, cria SHA-256 portátil e valida tar + checksum antes de reportar sucesso.

Operações:

```bash
make backup-create
make backup-list
make backup-verify
```

O restore rehearsal foi validado no host. Ele extrai em staging temporário, verifica token, metadata, SHA-256 e executa `PRAGMA integrity_check` em modo somente leitura sem alterar o K3s ativo.

## Agendamento local

O role Ansible `backup` instala:

```text
/usr/local/sbin/k3s-backup
/usr/local/sbin/k3s-backup-prune
/usr/local/sbin/restic-r2-sync
/etc/systemd/system/k3s-backup.service
/etc/systemd/system/k3s-backup.timer
```

A política padrão é:

```yaml
k3s_backup_keep: 14
k3s_backup_on_calendar: "*-*-* 03:15:00"
k3s_backup_randomized_delay: 15m
```

O timer usa `Persistent=true` e já foi validado no host.

## Cloudflare R2 + Restic

O bucket R2 é criado por uma stack Terraform separada em `terraform/r2/`. A separação evita misturar permissões administrativas do R2 com a stack Cloudflare de DNS/Tunnel.

O bucket usado atualmente é:

```text
guiosoft-k3s-backups
```

O Restic usa o endpoint S3-compatible do R2. A credencial de runtime é `Object Read & Write`, restrita ao bucket.

As credenciais R2 e a senha do repositório Restic ficam em:

```text
secrets/restic-r2.sops.yaml
```

somente em formato SOPS + age. O plaintext runtime é instalado como `root:root` e `0600` em:

```text
/etc/k3s-backup/restic.repository
/etc/k3s-backup/restic.password
/etc/k3s-backup/r2.env
```

Fluxo operacional:

```bash
make restic-r2-secret
make restic-r2-install
make restic-r2-test
```

O round-trip real Restic -> R2 -> restore foi validado com comparação SHA-256 byte a byte.

## Automação off-host

`scripts/restic-r2-sync.sh` é chamado pelo mesmo `k3s-backup.service` depois do backup local e do prune local.

Sequência validada no host:

```text
k3s-backup.timer
      ↓
k3s-backup.service
      ↓
cria backup SQLite + token
      ↓
valida archive/checksum
      ↓
retém os 14 archives locais mais recentes
      ↓
Restic envia archive + .sha256 para Cloudflare R2
      ↓
Restic aplica retenção remota e prune
```

A retenção remota padrão é:

```yaml
restic_r2_keep_daily: 7
restic_r2_keep_weekly: 4
restic_r2_keep_monthly: 2
restic_r2_pv_keep_weekly: 4
restic_r2_pv_keep_monthly: 2
```

O prune remoto é feito pelo Restic, não por lifecycle arbitrário do bucket R2. Isso evita apagar objetos internos ainda referenciados por snapshots válidos.

A retenção é aplicada em dois escopos: `k3s-control-plane` (diária/semanal/mensal) e `k3s-persistent-volumes` (semanal/mensal, sem retenção diária porque o snapshot de PVs é normalmente semanal). O `restic forget` usa `--group-by host,tags`: o archive diário do control plane tem um caminho único a cada execução, e o agrupamento padrão por host/path manteria cada snapshot como um grupo separado. O `restic-r2-sync.sh` aplica a política ao backup de control plane; a manutenção semanal (`k3s-restic-maintenance.sh`, executada após a verificação do recovery set) aplica a política aos dois tags, faz um único `restic prune` e termina com `restic check`.

Os scripts de backup executam `restic unlock` antes das operações para remover locks stale (>30 min) deixados por execuções interrompidas. Se um comando manual falhar com `repository is already locked`, verifique a idade do lock com `restic list locks` e use `restic unlock` (sem `--remove-all` a menos que tenha certeza de que não há backup em andamento).

Targets operacionais:

```bash
make backup-run
make backup-status
make restic-r2-status
make restic-r2-check
make restic-r2-maintenance
```

`make backup-run` executa a mesma unit usada pelo timer e, ao final, mostra a listagem dos backups locais, o journal recente do serviço e o snapshot remoto mais recente. Assim a operação manual já deixa evidência local e off-host na mesma execução.

O target `make backup-install` exige que a configuração runtime do Restic R2 já esteja instalada quando `restic_r2_enabled: true`. Isso impede habilitar silenciosamente um timer que não conseguiria produzir backup off-host.

A execução completa local -> Restic -> R2 e o `restic check` remoto já foram validados no host.

## Restore real do K3s

O restore completo do SQLite exige restaurar o conteúdo de `server/db/` e o mesmo server token. Como isso altera o estado ativo do control plane, o teste deve ser executado em uma janela explícita de disaster recovery, idealmente em um host limpo ou reconstruído.

Ainda não automatizamos uma substituição destrutiva do datastore no host ativo.

## Dados de aplicações

O backup atual cobre o control plane K3s. Ele não substitui backups próprios de:

- PVCs;
- bancos de dados;
- uploads;
- repositórios;
- outros dados persistentes de workloads.

A primeira etapa para dados de aplicações é deliberadamente read-only:

```bash
make backup-inventory
```

O script `scripts/k3s-persistence-inventory.sh` lista:

- PVCs de todos os namespaces;
- PVs e política de reclaim;
- caminhos `hostPath`/`local` usados pelos PVs quando disponíveis;
- Pods que montam cada PVC.

Nenhum dado é copiado ou alterado nessa etapa.

Cada persistência deverá ser classificada em uma destas categorias:

1. **stateless/reproducible** — Git/IaC é suficiente;
2. **file-oriented** — backup de filesystem pode ser adequado, preferencialmente com workload quiescido ou mecanismo consistente da aplicação;
3. **database** — usar primeiro o mecanismo nativo da engine, como dump lógico ou backup físico suportado;
4. **external** — documentar o procedimento de export/backup do provedor externo.

Para bancos de dados, não vamos tratar cópia crua dos arquivos de um banco em execução como estratégia principal de backup.

Classificação dos PVCs do namespace `ai`:

| PVC | Classificação | Estratégia |
| --- | --- | --- |
| `ai/memory-data` | file-oriented (SQLite-vec + cache ONNX) | snapshot Restic de PVs + allowlist de DR; backup diário interno em `/app/data/backups`; cache do modelo pode ser rebaixado |
| `ai/omniroute-data` | file-oriented (SQLite) | snapshot Restic de PVs + allowlist de DR; preservar `STORAGE_ENCRYPTION_KEY` no Secret SOPS para decifrar conexões de provedores |
| `ai/redis-data` | cache descartável | incluído no snapshot de PVs, mas fora do recovery set isolado; perde contadores de rate limit sem perda de dados de negócio |

## Futuro multi-node

O script atual aborta quando encontra embedded etcd. Quando o laboratório evoluir para múltiplos servidores K3s, a estratégia deverá mudar para `k3s etcd-snapshot` e o fluxo oficial de snapshot/restore do embedded etcd.

## Fontes

- K3s — Backup and Restore: https://docs.k3s.io/datastore/backup-restore
- K3s — Cluster Datastore: https://docs.k3s.io/datastore
- K3s — High Availability Embedded etcd: https://docs.k3s.io/datastore/ha-embedded
- restic — Preparing a new repository: https://restic.readthedocs.io/en/latest/030_preparing_a_new_repo.html
- restic — Removing backup snapshots: https://restic.readthedocs.io/en/latest/060_forget.html
- Cloudflare R2 — S3-compatible API: https://developers.cloudflare.com/r2/api/s3/api/
- Cloudflare R2 — API tokens: https://developers.cloudflare.com/r2/api/tokens/
- systemd.timer — https://www.freedesktop.org/software/systemd/man/latest/systemd.timer.html
