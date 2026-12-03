# Backup does not mean Disaster Recovery

I had backups of my Kubernetes cluster. Then I asked the question that is usually easy to postpone: **Can I actually restore them?**

The short answer was: not as easily as it seemed. The exercise stopped being about creating backups and became about producing a runnable system on another machine.

## Backup, restore, and Disaster Recovery are not the same thing

A backup is a copy of data or configuration intended for recovery. Restore is the operation of recovering those artifacts. Disaster Recovery (DR) is the ability to restore services after a major disruption, with defined procedures, resources, dependencies, and success criteria.

Imagine an orders application on a server whose disk has failed. Its database backup may be intact, but a machine must still be provisioned, the runtime installed, credentials recovered, the application started, and order retrieval verified. If any of those dependencies is unavailable, recovering files will not be enough to recover the service.

| Stage | Question to answer |
| --- | --- |
| Backup | Do I have a protected, recoverable copy of the data? |
| Restore | Can I recover the data and configuration in the target environment? |
| Disaster Recovery | Can I restore operations and verify that they work? |

In Kubernetes, this distinction is particularly important. The control plane maintains state and coordinates the cluster; the datastore stores that state. PersistentVolumes (PVs) represent storage used by applications. Container images, distributed in formats such as OCI (Open Container Initiative), contain the software needed to run them. Recovering the control plane does not automatically recover volume files, images, or external dependencies.

A DR rehearsal is a controlled recovery exercise. It helps uncover forgotten dependencies, test procedures, and verify the recovered system without waiting for a real disaster. The orders application is an illustrative example; the rehearsals described below were performed in the homelab.

Further reading: [Kubernetes components](https://kubernetes.io/docs/concepts/overview/components/), [PersistentVolumes](https://kubernetes.io/docs/concepts/storage/persistent-volumes/), and [OCI specifications](https://opencontainers.org/).

## Two recovery levels

```mermaid
flowchart LR
    CP[Control plane: SQLite + server token] --> DR[Full DR]
    PV[Persistent volumes] --> DR
    OCI[Offline OCI images] --> DR
    W[Runnable workloads] --> DR
```

A cluster backup is not one thing.

## A DR target must be dangerous by design—and safe by control

I used a second Debian 13 machine, `guionote-hp`, as the recovery target while production continued on `guiosoft-info`.

```mermaid
flowchart LR
    P[Production: guiosoft-info] -->|backup artifacts| D[DR: guionote-hp]
    D --> LAN[LAN + Kubernetes networks]
    D -. blocked by nftables .-> WAN((Internet))
```

The target receives an independent nftables WAN barrier before restore. Destructive scripts require a DR marker, reject the production hostname/IP, and require explicit confirmations. The reset later gained a non-destructive preflight mode; running it against production was deliberately tested and refused before changes.

## First problem: the datastore does not live alone

Restoring only database and token while keeping TLS/credential material from the clean target could create bootstrap incompatibilities. The strategy changed: preserve target material in a safety area, restore the datastore, and allow K3s to reconstruct bootstrap material from recovered state.

## Second problem: local PersistentVolumes remember the old server

Recovered PVs still had node affinity for production and local paths pointing to production storage. Those fields cannot simply be fixed with a normal patch.

```mermaid
flowchart TD
    Q[Keep recovered writers at 0] --> R[Set reclaim policy to Retain]
    R --> M[Preserve manifests]
    M --> D[Delete old PVC/PV objects safely]
    D --> P[Recreate PVs with DR path + future node affinity]
    P --> C[Recreate PVCs pre-bound by volumeName]
    C --> V[Verify new UIDs, claimRefs and Bound]
    V --> A[Activate node and workloads]
```

Recovered `Terminating` Pods could also keep references to protected PVCs, so only Pods blocking the transaction were removed.

## Third problem: the recovered cluster starts without the DR node

During isolated restore K3s starts agentless (`disable-agent:true`). The API may contain only the restored production Node; the DR Node does not exist yet. PV remapping therefore needs to accept affinity for a **future hostname**.

## Fourth problem: an image being listed does not make it a backup

The production containerd content store was not a reliable image backup. The solution was a platform-specific `linux/amd64` OCI kit with origin-generated checksums, loaded through K3s's native preload directory:

```text
/var/lib/rancher/k3s/agent/images/
```

Validation happens through the CRI. Recovery therefore remains independent of external registries.

## GitHub disappears during the disaster too

If DR blocks Internet access, the runbook cannot depend on `git pull`. The recovery kit carries a self-contained versioned copy of required scripts, checksums, OCI images, and encrypted recovery material. Private credentials remain outside Git and require independent recovery.

```mermaid
flowchart LR
    Git[Git source of truth] --> Normal[Normal operation]
    Kit[Offline recovery kit] --> DR[Isolated DR]
    Key[Independent private-key backup] --> DR
```

## And the workloads?

Grafana, Loki, Prometheus, and Tempo were recovered. In one rehearsal Tempo discarded an incomplete WAL block missing `meta.json`, another warning that a filesystem copy can be recoverable without being application-consistent.

## The main lesson

| Assumption | What the rehearsal showed |
|---|---|
| Datastore backup | Not the same as a runnable cluster |
| PV data | Not automatically usable on another node |
| Image in containerd | Not necessarily a reliable OCI backup |
| Git available today | Does not mean Git is available during DR |
| Script exited 0 | Does not prove its postcondition |

Backup is an artifact. Disaster Recovery is a capability that must be exercised.

Once I could recover the environment, the next question was: **How long does it take?** The next article measures RTO including bootstrap, manual intervention, and problems discovered during rehearsal.

---

Project: `guionardo/guiosoft-k3s-lab`.
