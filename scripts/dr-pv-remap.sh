#!/usr/bin/env bash
set -euo pipefail

TARGET_NODE="${DR_PV_TARGET_NODE:-$(hostname -s)}"
SOURCE_ROOT="${DR_PV_SOURCE_ROOT:-/mnt/store1/k3s/local-path}"
TARGET_ROOT="${DR_PV_TARGET_ROOT:-/var/lib/rancher/k3s/storage}"
MARKER_FILE="${DR_MARKER_FILE:-/etc/guiosoft-k3s-lab/dr-rehearsal-target}"
ISOLATION_TABLE="${DR_ISOLATION_TABLE:-dr_isolation}"
CONFIRM_EXPECTED="remap-isolated-pvs"
WORKDIR="${DR_PV_WORKDIR:-/var/tmp/dr-pv-remap-$(date -u +%Y%m%dT%H%M%SZ)}"

# Recovery-set allowlist. mv/redis-data is a disposable rate-limiter cache and
# stays outside the isolated rehearsal set (it remains in the Restic PV snapshot).
RECOVERY_TARGETS=(
  monitoring/storage-tempo-0
  monitoring/prometheus-kube-prometheus-stack-prometheus-db-prometheus-kube-prometheus-stack-prometheus-0
  monitoring/storage-loki-0
  monitoring/storage-kube-prometheus-stack-grafana-0
  ai/memory-data
  ai/omniroute-data
)
MONITORING_WRITERS=(tempo prometheus-kube-prometheus-stack-prometheus loki kube-prometheus-stack-grafana)

fail(){ echo "error: $*" >&2; exit 1; }
[[ ${EUID} -eq 0 ]] || fail "run as root"
[[ "${DR_PV_REMAP_CONFIRM:-}" == "$CONFIRM_EXPECTED" ]] || fail "set DR_PV_REMAP_CONFIRM=$CONFIRM_EXPECTED"
[[ -s "$MARKER_FILE" ]] || fail "DR marker missing"
grep -qx 'mode=isolated-dr-rehearsal' "$MARKER_FILE" || fail "invalid DR marker"
nft list table inet "$ISOLATION_TABLE" >/dev/null 2>&1 || fail "DR WAN isolation inactive"
command -v k3s >/dev/null || fail "k3s missing"
command -v python3 >/dev/null || fail "python3 missing"
K="k3s kubectl"
[[ -n "$TARGET_NODE" ]] || fail "target node name missing"
[[ "$TARGET_NODE" =~ ^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$ ]] || fail "invalid target node name: $TARGET_NODE"
[[ -d "$TARGET_ROOT" ]] || fail "target storage root missing"
mkdir -p "$WORKDIR"
chmod 0700 "$WORKDIR"

# During the isolated restore phase disable-agent:true is mandatory. The target
# node therefore does not exist in the restored API yet. PV nodeAffinity may
# safely reference the future hostname; activation later registers that node.
for sts in "${MONITORING_WRITERS[@]}"; do
  replicas="$($K -n monitoring get sts "$sts" -o jsonpath='{.spec.replicas}')" || fail "writer missing: monitoring/$sts"
  [[ "$replicas" == 0 ]] || fail "writer monitoring/$sts replicas=$replicas expected=0"
done
ai_writers="$($K -n ai get deploy -o json 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); print(" ".join(i["metadata"]["name"]+"="+str(i.get("spec",{}).get("replicas",1)) for i in d.get("items",[]) if i.get("spec",{}).get("replicas",1)!=0))' 2>/dev/null || true)"
[[ -z "$ai_writers" ]] || fail "ai deployments must be replicas=0 before PV remap: $ai_writers"

TARGETS=("${RECOVERY_TARGETS[@]}")
PVS=()
for target in "${TARGETS[@]}"; do
  ns="${target%%/*}"; pvc="${target#*/}"
  [[ -n "$ns" && -n "$pvc" && "$ns" != "$target" ]] || fail "invalid recovery target: $target"
  pv="$($K -n "$ns" get pvc "$pvc" -o jsonpath='{.spec.volumeName}')" || fail "PVC missing: $ns/$pvc"
  [[ -n "$pv" ]] || fail "PVC unbound: $ns/$pvc"
  PVS+=("$pv")
  $K -n "$ns" get pvc "$pvc" -o yaml >"$WORKDIR/pvc-${ns}-${pvc}.yaml"
  $K -n "$ns" get pvc "$pvc" -o json >"$WORKDIR/pvc-json-${ns}-${pvc}.json"
  $K get pv "$pv" -o yaml >"$WORKDIR/pv-$pv.yaml"
done

for pv in "${PVS[@]}"; do
  $K patch pv "$pv" --type=merge -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}' >/dev/null
done
$K get pv "${PVS[@]}" -o json >"$WORKDIR/pvs.json"

python3 - "$WORKDIR" "$TARGET_NODE" "$SOURCE_ROOT" "$TARGET_ROOT" "${TARGETS[@]}" <<'PY'
import json, pathlib, sys
wd = pathlib.Path(sys.argv[1])
node = sys.argv[2]
src = sys.argv[3].rstrip('/')
dst = sys.argv[4].rstrip('/')
targets = sys.argv[5:]
pvs = json.load(open(wd / 'pvs.json'))['items']
op = []
oc = []
for o in pvs:
    s = o['spec']
    old = s.get('local', {}).get('path', '').rstrip('/')
    prefix = src + '/'
    if not old.startswith(prefix):
        raise SystemExit(f"PV {o['metadata']['name']} path outside source root: {old}")
    rel = old[len(prefix):]
    if not rel or '/' in rel or rel in {'.', '..'}:
        raise SystemExit(f"unexpected local path: {rel}")
    new = f'{dst}/{rel}'
    if not pathlib.Path(new).is_dir():
        raise SystemExit(f'restored PV directory missing: {new}')
    spec = {
        'capacity': s['capacity'],
        'accessModes': s['accessModes'],
        'persistentVolumeReclaimPolicy': 'Retain',
        'storageClassName': s.get('storageClassName', ''),
        'volumeMode': s.get('volumeMode', 'Filesystem'),
        'local': {'path': new},
        'nodeAffinity': {
            'required': {
                'nodeSelectorTerms': [{
                    'matchExpressions': [{
                        'key': 'kubernetes.io/hostname',
                        'operator': 'In',
                        'values': [node],
                    }]
                }]
            }
        },
    }
    op.append({'apiVersion': 'v1', 'kind': 'PersistentVolume', 'metadata': {'name': o['metadata']['name']}, 'spec': spec})
for target in targets:
    ns, pvc = target.split('/', 1)
    o = json.load(open(wd / f'pvc-json-{ns}-{pvc}.json'))
    s = o['spec']
    spec = {
        'accessModes': s['accessModes'],
        'resources': {'requests': s['resources']['requests']},
        'storageClassName': s.get('storageClassName', ''),
        'volumeMode': s.get('volumeMode', 'Filesystem'),
        'volumeName': s['volumeName'],
    }
    oc.append({'apiVersion': 'v1', 'kind': 'PersistentVolumeClaim', 'metadata': {'name': o['metadata']['name'], 'namespace': o['metadata']['namespace']}, 'spec': spec})
json.dump({'apiVersion': 'v1', 'kind': 'List', 'items': op}, open(wd / 'recreate-pvs.json', 'w'), indent=2)
json.dump({'apiVersion': 'v1', 'kind': 'List', 'items': oc}, open(wd / 'recreate-pvcs.json', 'w'), indent=2)
PY

$K apply --dry-run=client -f "$WORKDIR/recreate-pvs.json" >/dev/null
$K apply --dry-run=client -f "$WORKDIR/recreate-pvcs.json" >/dev/null
$K get pods -A -o json >"$WORKDIR/pods.json"
blocking_pods="$(python3 - "$WORKDIR/pods.json" "${TARGETS[@]}" <<'PY'
import json, sys
targets = {tuple(t.split('/', 1)) for t in sys.argv[2:]}
data = json.load(open(sys.argv[1]))
for pod in data.get('items', []):
    md = pod.get('metadata', {})
    if not md.get('deletionTimestamp'):
        continue
    ns = md.get('namespace')
    used = {
        (ns, v.get('persistentVolumeClaim', {}).get('claimName'))
        for v in pod.get('spec', {}).get('volumes', [])
        if v.get('persistentVolumeClaim', {}).get('claimName')
    }
    if targets & used:
        print(f"{ns}/{md.get('name')}")
PY
)"
if [[ -n "$blocking_pods" ]]; then
  echo "error: Terminating restored pods reference protected PVCs:" >&2
  printf '  %s\n' $blocking_pods >&2
  echo "Force-delete only these verified orphaned restored pods, then rerun." >&2
  exit 1
fi

for target in "${TARGETS[@]}"; do
  ns="${target%%/*}"; pvc="${target#*/}"
  $K -n "$ns" delete pvc "$pvc" --wait=true
done
$K delete pv "${PVS[@]}" --wait=true
$K create -f "$WORKDIR/recreate-pvs.json"
$K create -f "$WORKDIR/recreate-pvcs.json"

for target in "${TARGETS[@]}"; do
  ns="${target%%/*}"; pvc="${target#*/}"
  $K -n "$ns" wait --for=jsonpath='{.status.phase}'=Bound "pvc/$pvc" --timeout=60s
  pv="$($K -n "$ns" get pvc "$pvc" -o jsonpath='{.spec.volumeName}')"
  uid="$($K -n "$ns" get pvc "$pvc" -o jsonpath='{.metadata.uid}')"
  [[ "$uid" == "$($K get pv "$pv" -o jsonpath='{.spec.claimRef.uid}')" ]] || fail "UID mismatch $ns/$pvc"
  [[ "$($K get pv "$pv" -o jsonpath='{.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[?(@.key=="kubernetes.io/hostname")].values[0]}')" == "$TARGET_NODE" ]] || fail "affinity mismatch $pv"
  path="$($K get pv "$pv" -o jsonpath='{.spec.local.path}')"
  [[ "$path" == "$TARGET_ROOT/"* && -d "$path" ]] || fail "invalid physical path $pv: $path"
done

echo "DR PV/PVC remap completed successfully. artifacts=$WORKDIR"
