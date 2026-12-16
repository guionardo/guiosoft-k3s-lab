# Disaster recovery

The project distinguishes two recovery levels:

- **Control-plane DR**: restore the K3s SQLite datastore and server token on an isolated replacement host.
- **Full DR**: control-plane DR plus persistent local-path volumes and offline OCI image availability, resulting in runnable recovered workloads.

## Safety model

A destructive rehearsal target must have the marker created by `scripts/dr-target-init.sh`, must not match the production hostname/IP guards, and must have the independent nftables WAN barrier enabled before datastore restore:

```bash
sudo scripts/dr-target-init.sh
sudo scripts/dr-network-isolation.sh enable
sudo scripts/dr-network-isolation.sh status
```

The isolation table permits loopback, established traffic, the configured LAN, pod CIDR, and service CIDR, and rejects other IPv4/IPv6 output and forwarding. Keep it enabled while restored workloads are being inspected. Disable it only after the recovered cluster has been deliberately neutralized.

Record formal T0 **before K3s bootstrap** so RTO includes bootstrap and operator/debug time:

```bash
sudo scripts/dr-rehearsal-start.sh /path/to/dr-bundle
```

`dr-rehearsal-report.sh` prefers this full-rehearsal timer and falls back to the older recovery-transaction timer only for compatibility.

## Control-plane restore

The restore script verifies the backup SHA-256, archive structure, SQLite metadata/integrity, DR marker, production guards, and WAN isolation. Before replacing the datastore it preserves the target's current database/token and moves the clean target's `server/tls` and `server/cred` into the safety directory. K3s then reconstructs bootstrap material from the restored datastore.

```bash
sudo env DR_RESTORE_CONFIRM=restore-isolated-k3s \
  scripts/dr-restore-k3s.sh /path/to/k3s-backup.tar.gz
```

On failed startup/readiness the script stops K3s, prints recent service logs, and leaves the pre-restore target state under `/var/lib/rancher/k3s/dr-pre-restore-*`.

The R2 export helper selects the newest tagged Restic snapshot by parsing `restic snapshots --json` and restores that exact snapshot ID. Do not use human-readable `--latest 1` output as a recovery selector.

## Persistent volumes

Persistent local-path data is a separate backup set from the control-plane archive. Use a dedicated Restic tag such as `k3s-persistent-volumes`. A consistent snapshot requires the relevant writers to be stopped/suspended for the backup window and restored immediately afterward on production.

A recovered PV with local node affinity cannot be patched to a new hostname because PV node affinity and `spec.local.path` are immutable. The tested transaction is:

1. keep recovered writers at zero replicas;
2. verify the DR marker, WAN isolation, recovered data, expected source path root, and target path root;
3. back up PV and PVC manifests;
4. change all affected PV reclaim policies to `Retain`;
5. detect restored/orphaned Terminating pods that still reference the PVCs; force-delete only those explicitly identified pods rather than removing PVC/PV protection finalizers;
6. delete the PVC objects;
7. allow the old PV objects to finish deletion;
8. recreate PVs with the same names/capacities, node affinity for the **future DR node hostname**, and local paths rewritten from the production root to the DR storage root; omit the entire old `claimRef` because its UID belongs to the destroyed production PVC;
9. recreate PVCs pre-bound through `volumeName`, allowing the binding controller to write a fresh claimRef/UID;
10. verify every PV/PVC is `Bound`, the new PVC UID matches the PV claimRef UID, each PV path is below the target storage root, and the physical directory exists;
11. activate the K3s agent, wait for the DR node to register/Ready, then start and validate recovered workloads one at a time.

The remapper intentionally does **not** require the target Node object to exist. During the isolated datastore restore `disable-agent:true` is mandatory, so only the restored production Node may exist in the API. Kubernetes may store nodeAffinity for the future DR hostname before that Node registers.

The remapper defaults are:

```text
DR_PV_SOURCE_ROOT=/mnt/store1/k3s/local-path
DR_PV_TARGET_ROOT=/var/lib/rancher/k3s/storage
DR_PV_TARGET_NODE=$(hostname -s)
```

Override them explicitly when the production or recovery host uses a different layout.

### AI service PVCs

`ai/memory-data` (SQLite-vec, ONNX model cache and internal backups) and
`ai/omniroute-data` (OmniRoute SQLite and runtime configuration) are included in
the persistent-volume Restic snapshot and in the DR recovery allowlist used by
`scripts/dr-pv-remap.sh` and `scripts/dr-preflight.sh`. The isolated rehearsal set
is therefore six PVCs: four monitoring PVCs plus `ai/memory-data` and
`ai/omniroute-data`. `ai/redis-data` is a disposable rate-limiter cache and is
kept outside the isolated rehearsal set, although it remains in the full Restic
PV snapshot.

The standard isolated DR flow imports the PV archive and remaps all allowlisted
PVCs. `scripts/dr-neutralize.sh` scales the `ai` Deployments to zero before the
remap and `scripts/dr-activate-observability.sh` only starts monitoring
workloads; the AI workloads stay at zero replicas. After the DR target is
activated, verify the `ai/memory-data` and `ai/omniroute-data` PVCs are Bound to
the DR node and then start `memory` and `omniroute` one at a time (both use
`Recreate`; never run two writers on the same SQLite volume). `memory` can
re-download the ONNX model cache if it is absent; the SQLite database and WAL are
the authoritative data. For `omniroute`, restore the SOPS
`omniroute-secrets` as well: losing `STORAGE_ENCRYPTION_KEY` makes stored
provider connections unreadable.

`scripts/k3s-pv-backup-r2.sh` snapshots the entire `/mnt/store1/k3s/local-path`
root except the disposable `registry/registry-data` directory, so new PVCs are
included automatically without an include list. The routine Restic/R2 timer
already writes the `k3s-persistent-volumes` snapshot covered by
`dr-recovery-set-materialize.sh`.

## Registry cache exclusion

The LAN-only OCI registry (Zot, namespace `registry`) keeps its blobs in the local-path PVC `registry/registry-data`. This volume is a **disposable cache and is excluded from the persistent-volume Restic snapshot**: `scripts/k3s-pv-backup-r2.sh` resolves the PV directory from the live PVC `claimRef` and passes it to `restic backup --exclude`, so the exclusion survives PVC reprovisioning; any resolution failure other than an absent PVC aborts the backup loudly. `scripts/dr-preflight.sh` asserts that no registry PV is part of the DR recovery set and fails when one appears.

Registry content is **not backed up**. Images are rebuilt from git and re-pushed by their publish pipelines; after a recovery the registry simply starts empty and is repopulated on the next push. Do not add the registry PV to a recovery set, and do not treat its absence after a restore as data loss. See `docs/registry.md` for the operational contract.

## Bounded-consistency production recovery sets

`scripts/k3s-consistent-backup.sh` closes the historical RPO gap between independently scheduled control-plane and persistent-volume backups. It first validates the K3s API and the off-host Restic/R2 repository, then records original writer replica counts, gracefully quiesces Grafana, Tempo and Loki StatefulSets, and changes Prometheus through its operator-managed Prometheus CR rather than fighting the generated StatefulSet. It never force-deletes production writer pods.

While writers remain quiesced, the orchestrator creates and locally verifies a new SQLite/token archive, uploads that exact archive and checksum to R2, resolves the exact Restic snapshot by archive content, creates the PV Restic snapshot, records both exact snapshot IDs/timestamps, and finally restores the original writer state through a safety trap. Expensive repository retention/prune/integrity maintenance is intentionally deferred until after writer restoration. Repository/lock failures are checked before quiescing so known off-host failures do not unnecessarily interrupt writers.

The first complete production recovery set passed on 2026-09-16:

```text
backup_set_id=20260916T114220Z
quiesced_at=2026-09-16T11:42:34Z
control_plane_snapshot=6709a96774a79ded9e3435591074d9445d9f814127b0b1a4ba3041d6a39f3882
control_plane_snapshot_time=2026-09-16T08:42:39.504576398-03:00
pv_snapshot=1830fedfe1c6f293cef2eb971f390f28fd761ba1e929c75b9e06c2a007da190e
pv_snapshot_time=2026-09-16T08:43:00.7110975-03:00
completed_backup_window_at=2026-09-16T11:43:38Z
consistency_window_seconds=64
writers_restored_at=2026-09-16T11:44:21Z
result=PASS
```

`scripts/k3s-consistent-backup-verify.sh` independently re-opened the R2 repository and verified that the metadata is PASS, both exact snapshots exist, the control-plane snapshot contains the recorded archive, the PV snapshot contains the expected local-path root, and both snapshot timestamps fall inside the recorded bounded-consistency window. The independent verification result was `PASS`.

This is a bounded-consistency recovery set rather than an atomic distributed snapshot: the applications are quiesced for the entire capture interval, and the measured interval between quiesce and completion of both backup captures was **64 seconds**. The writers were subsequently restored successfully.

The scheduled weekly workflow is serialized with the normal daily backup through `/run/lock/guiosoft-k3s-backup.lock`. `k3s-consistent-backup-run` holds that same lock across recovery-set capture, independent verification and deferred Restic maintenance, preventing another backup process from entering the repository between those stages.

## Portable recovery set and offline bundle v2

A DR bundle must preserve the identity of one verified bounded-consistency recovery set instead of independently selecting a recent control-plane snapshot and a recent PV snapshot. `dr-recovery-set-export.sh` exports that identity; `dr-recovery-set-materialize.sh` restores the exact Restic snapshot IDs; `dr-recovery-set-materialize-verify.sh` independently validates the materialized pair; and `dr-recovery-bundle-build.sh` assembles and verifies the complete offline bundle before publication.

The materializer fails closed if either exact Restic snapshot is absent, if its repository timestamp differs from the timestamp recorded in the recovery-set metadata, or if the exact control-plane snapshot does not contain exactly one archive with the recorded archive name. PV archive metadata is cross-bound to the exact PV snapshot ID and `backup_set_id`.

The first complete portable bundle v2 was built and verified on 2026-09-16 from the successful recovery set above:

```text
backup_set_id=20260916T114220Z
control_plane_archive=k3s-guiosoft-info-20260916T114234Z.tar.gz
control_plane_restic_snapshot_id=6709a96774a79ded9e3435591074d9445d9f814127b0b1a4ba3041d6a39f3882
pv_archive=k3s-persistent-volumes-20260916T114220Z-1830fedf.tar.gz
pv_restic_snapshot_id=1830fedfe1c6f293cef2eb971f390f28fd761ba1e929c75b9e06c2a007da190e
consistency_window_seconds=64
bundle_verification=PASS
```

The bundle includes control-plane material, persistent-volume material, offline OCI images, recovery tooling and recovery-set metadata. SHA-256 validation passed for the component kits and final bundle, and the final output was published only after the bundle verifier passed. This establishes provenance from the production consistency window through exact Restic snapshot identity to the portable offline DR artifact.

Future offline tooling kits include the recovery-set export, exact materialization, independent materialization verifier and unified portable bundle builder, so rebuilding the DR artifact does not require GitHub access during the isolated recovery phase.

## Neutralization and reset invariants

`dr-neutralize.sh` must fail closed. It now verifies from the API that Flux GitRepositories/Kustomizations/HelmReleases are suspended and that cloudflare/firecrawl/lab/monitoring Deployments plus monitoring StatefulSets have `spec.replicas=0` before announcing success.

`dr-target-reset.sh` removes K3s data/config plus the current recovery checkpoints/timers and verifies the K3s paths are gone. Historical evidence that must be retained should be copied outside the current-state directories before reset. This prevents a later orchestrator from skipping steps because of stale `.done` files.

## Offline OCI images

Do not treat the production containerd content store as an image backup. During the 2026-09 DR rehearsal multiple running/listed images could not be exported because referenced blobs were absent. Build the DR OCI kit ahead of an incident from registries or another complete source.

The kit must be platform-specific (currently `linux/amd64`), include runtime infrastructure images such as `docker.io/rancher/mirrored-pause:3.10.2`, include application/sidecar/init images, and contain SHA-256 checksums created at the origin. Every generated TAR must be validated before its checksum is accepted; generating `SHA256SUMS` only after transport proves local consistency, not transport integrity.

On the DR node use the K3s native air-gap image preload rather than relying only on manual `ctr images import`:

```bash
sudo scripts/dr-oci-preload.sh /path/to/oci-kit
```

This copies validated TARs into `/var/lib/rancher/k3s/agent/images/`, where K3s imports them through its native image mechanism. Validate critical images through the CRI (`k3s crictl inspecti`), not only `ctr images list`.

## Recovery kit independence

Once WAN isolation is enabled, GitHub is deliberately unavailable. A real recovery therefore must not depend on cloning or fetching the repository during the isolated phase. The off-host DR kit must contain a versioned/self-contained copy of all scripts required for restore and verification, the origin-created OCI checksums/images, and encrypted recovery material. Never put the private age identity, Restic password, R2 credentials, K3s token, or other plaintext secrets in Git.

## 2026-09 full rehearsals

A separate Debian 13 host (`guionote-hp`) reconstructed the production SQLite control plane while WAN-isolated. Four local-path PV/PVC pairs were restored and remapped to the DR node. Recovered workloads were then started individually:

- Grafana opened its restored SQLite database and became healthy.
- Tempo replayed its recovered state and became Ready. During the second rehearsal it discarded one incomplete WAL block missing `meta.json`; this is evidence that a live filesystem copy is recoverable but is not automatically application-consistent.
- Loki recovered checkpoint and WAL with `errors=false`, loaded local indices, and processed recovered streams.
- Prometheus reported recovered TSDB blocks as healthy, replayed mmap chunks/checkpoint/WAL, reached `TSDB started`, and subsequently wrote a new block and WAL checkpoint.

### Rehearsal #2

The second full rehearsal used a formal timer that intentionally included tooling/debugging time:

```text
T0: 2026-09-16T02:11:56Z (epoch 1789524716)
T1: 2026-09-16T03:19:05Z (epoch 1789528745)
Observed RTO: 4029 seconds = 1h 07m 09s
```

At T1 all four persistent workloads were Ready with zero restarts, all four PV/PVC pairs were Bound to `guionote-hp`, all PV paths were under `/var/lib/rancher/k3s/storage`, Flux's Git source remained suspended, cloudflared remained at zero replicas, and the nftables WAN isolation barrier remained active.

### Rehearsal #3

The third full rehearsal used the offline bundle and again included bootstrap, operator intervention and debugging in the externally recorded timer:

```text
Observed RTO: 2823 seconds = 00h 47m 03s
Rehearsal #2 baseline: 4029 seconds = 01h 07m 09s
Delta: -1206 seconds = -00h 20m 06s
Improvement: approximately 29.9%
```

Despite deliberately counting issues discovered during execution, the recovered end state was healthy: `guionote-hp` Ready, Tempo 1/1, Loki 2/2, Prometheus 2/2 and Grafana 3/3 Running with zero restarts, four PV/PVC pairs Bound with DR-local paths and affinity to `guionote-hp`, all nine offline OCI archives installed in the K3s native preload directory, Flux suspended, cloudflared at zero replicas, and WAN isolation active.

The third rehearsal exposed and drove fixes for three important recovery invariants:

- neutralization must verify postconditions instead of trusting successful `kubectl scale` exits;
- PV remap must allow affinity to the future DR hostname while the cluster is intentionally agentless;
- reset must remove current recovery checkpoints/timers and verify K3s data/config removal so a new rehearsal starts from a deterministic state.

The rehearsal also reconfirmed that restored Terminating pods referencing protected PVCs must be explicitly identified and force-deleted before the immutable PV/PVC recreation transaction.

RPO must be recorded per backup set rather than collapsed into one number. For these rehearsals the restored control-plane artifact was created at `2026-09-15T06:26:46Z`. The persistent-volume Restic snapshot used by rehearsal #3 was snapshot `151de422`, taken at `2026-09-15 20:45:39` production-local time; the later archive materialization timestamp is not the snapshot time. Future exporter metadata must preserve the Restic snapshot timestamp and timezone unambiguously.

These rehearsals validate the project's **Full DR** model: control plane + persistent volumes + offline image availability can produce runnable workloads on a separate K3s host while production remains operational and the recovery target remains WAN-isolated.
