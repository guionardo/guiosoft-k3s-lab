# The problem of consistent backups in Kubernetes

After three Disaster Recovery rehearsals, I could rebuild the control plane, restore PersistentVolumes, load OCI images without Internet access, and start workloads on another machine. But one conceptual problem remained.

I had a control-plane backup and a volume backup. **That did not mean I had a consistent system state.**

## What makes a backup consistent?

Integrity and consistency are different properties. A checksum can confirm that a file's bytes have not changed, but it does not demonstrate that the data represents a valid application state or that several files represent the same logical state.

Imagine a store that records orders in a database and keeps their invoices on a separate volume. At 10:00 the invoices are backed up; at 10:05 a new order is recorded and its invoice is generated; at 10:10 the database is backed up. Restoring these two copies produces an order with a missing invoice. Both backups can be intact even though the combined state is inconsistent.

```mermaid
sequenceDiagram
    participant F as Invoice volume
    participant A as Application
    participant D as Database
    Note over F: 10:00 - backup
    A->>D: 10:05 - record order
    A->>F: 10:05 - write invoice
    Note over D: 10:10 - backup
    Note over F,D: Restore: order without invoice
```

This scenario is illustrative. In Kubernetes, the analogous problem involves the relationship between resources declared in the control plane and persistent application data.

### Snapshots, WAL, and quiescing

A snapshot records a data state for later recovery. Depending on the mechanism, it may represent a point in storage time or a capture performed over an interval. Copying files while an application is writing is not automatically equivalent to an atomic snapshot.

- **Crash-consistent:** represents a recoverable state resembling an abrupt interruption, when the capture mechanism and application's guarantees permit such recovery.
- **Application-consistent:** preserves the conditions necessary for an application to recover a valid logical state, for example through native backup mechanisms or coordinated writes.
- **WAL (Write-Ahead Log):** a record of changes written before they are applied to the data; it can help recover operations after an interruption, depending on implementation guarantees.
- **Quiesce:** temporarily place the components that write data (writers) in a state without new writes, waiting for graceful shutdown or another appropriate confirmation.

A recovery set associates recovery artifacts, their identifiers, and their capture times. In this project, the strategy is to coordinate backups while the designated writers are stopped. This reduces the divergence window but does not demonstrate distributed atomicity or guarantee consistency of dependencies outside that scope.

The capture window must not be confused with total downtime either: writers may resume after the backup has completed.

## Two correct backups can produce an incorrect restore

```mermaid
timeline
    title Two valid backups, different moments
    10h00 : Control-plane backup
    10h10 : Application keeps writing
    10h20 : Persistent-volume backup
```

Both backups may be technically valid yet represent different moments. In my lab this became tangible when Tempo had to deal with an incomplete WAL block during an earlier restore.

## The idea: a bounded-consistency recovery set

```mermaid
flowchart LR
    P[Preflight] --> Q[Quiesce persistent writers]
    Q --> CP[Capture control plane]
    CP --> PV[Capture PVs]
    PV --> M[Record exact IDs + timestamps]
    M --> R[Restore writers]
    R --> V[Independent verification]
```

I am not claiming distributed atomicity. I am claiming that I know and can measure the interval during which writers remained quiesced while both sides of the backup were captured.

## Quiescing without fighting operators

Grafana, Tempo, and Loki are StatefulSets that can be scaled down in a controlled way. Prometheus is managed by the Prometheus Operator, so I temporarily change `spec.replicas` on the Prometheus resource rather than fighting the generated StatefulSet.

The process is fail-closed: I do not force-delete production writer Pods to obtain a backup. If graceful quiesce does not complete within the limit, the consistent backup fails.

## Fail before interrupting writers

The orchestrator validates the K3s API, required tools, and Restic/R2 repository before quiescing anything. Expensive retention, prune, and integrity operations happen after writers are restored. The critical window contains only work that actually requires consistency.

## Exact artifact identity

The recovery set abandons “restore the latest backup” and records exact IDs and timestamps.

```mermaid
timeline
    title First successful consistent recovery set
    11h42m34sZ : Writers quiesced
    11h42m39sZ : Control-plane snapshot
    11h43m00sZ : PV snapshot
    11h43m38sZ : Backup window complete
    11h44m21sZ : Writers restored
```

| Field | Value |
|---|---|
| `backup_set_id` | `20260916T114220Z` |
| Control-plane snapshot | `6709a967...f3882` |
| PV snapshot | `1830fedf...190e` |
| Consistency window | **64 seconds** |
| Result | `PASS` |

## Verify the verifier

The orchestrator reporting `PASS` was still not enough. An independent verifier reopens the off-host repository and checks metadata, both exact snapshot IDs, actual timestamps, the recorded control-plane archive, expected PV root, and whether timestamps fall inside the recorded window.

```mermaid
flowchart LR
    O[Backup orchestrator] --> Set[Recovery set]
    Set --> Repo[(Restic / R2)]
    V[Independent verifier] --> Repo
    V --> Check{IDs, timestamps, paths, window match?}
    Check -->|yes| Pass[PASS]
```

## Backup concurrency is state too

Daily and weekly workflows share `/run/lock/guiosoft-k3s-backup.lock`. The weekly wrapper keeps the lock through capture, verification, and later Restic maintenance so another process cannot change the repository context halfway through verification.

## From recovery set to portable bundle

```mermaid
flowchart LR
    Set[Exact backup_set_id] --> CP[Exact control-plane snapshot]
    Set --> PV[Exact PV snapshot]
    CP --> B[Portable DR bundle v2]
    PV --> B
    OCI[Offline OCI images] --> B
    Tools[Recovery tooling] --> B
    Meta[Metadata + checksums] --> B
```

The first portable v2 bundle was built from the 64-second recovery set and passed full verification.

## What changed in my definition of backup

At the beginning, backup meant roughly “file exists outside the server.” After the rehearsals, it means artifact and checksum exist, exact snapshot and timestamp are known, CP/PV relationship is known, restore has been exercised, images and tooling are available offline, secrets have independent recovery, and postconditions are verified.

That is more work, but it turns backup from hope into a testable system property.

## Where the project stands now

The homelab now combines Ansible-declared host infrastructure, Terraform-managed external resources, Flux-reconciled workloads, SOPS + age encrypted secrets, correlated metrics/logs/traces, Restic/R2 off-host backup, full DR rehearsals, offline OCI recovery, measured RTO, bounded recovery sets, a portable DR bundle tied to exact snapshots, fail-closed destructive-operation guards, and declarative production/DR separation.

The most interesting part of the lab is no longer Kubernetes itself. It is using a small environment to exercise questions that also appear in much larger systems: **Is the state declared? Is it observable? Is it recoverable? Can we prove it?**

---

Project: `guionardo/guiosoft-k3s-lab`.
