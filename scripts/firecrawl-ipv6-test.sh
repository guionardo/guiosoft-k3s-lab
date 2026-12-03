#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
POLICY=kubernetes/qualification/firecrawl/networkpolicy.yaml
CANARY=kubernetes/qualification/firecrawl/canary-ipv6.yaml
NS=firecrawl-qualification
[[ "${FIRECRAWL_QUALIFY:-}" == yes ]] || { echo 'Set FIRECRAWL_QUALIFY=yes to authorize temporary cluster changes'; exit 1; }
[[ "$(kubectl config current-context)" == "${FIRECRAWL_EXPECT_CONTEXT:-default}" ]] || { echo 'Unexpected context'; exit 1; }
[[ -z "$(kubectl -n firecrawl get networkpolicy -o name)" ]] || { echo 'Existing policies: abort'; exit 1; }
[[ -z "$(kubectl get namespace "$NS" --ignore-not-found -o name)" ]] || { echo 'Existing canary namespace: abort'; exit 1; }
kubectl apply --dry-run=server -f "$POLICY" >/dev/null
container_for() {
  case "$1" in
    firecrawl-api) echo api ;;
    playwright-service) echo playwright ;;
    *) return 1 ;;
  esac
}
# Verify node availability in both existing workloads before changes.
for app in firecrawl-api playwright-service; do
  kubectl -n firecrawl exec "deployment/$app" -c "$(container_for "$app")" -- node --version
done
bash scripts/firecrawl-security-smoke.sh
canary_owned=0
policy_owned=0
state=''
cleanup() {
  rc=$?
  trap - EXIT
  if [[ "$policy_owned" == 1 ]]; then
    kubectl delete -f "$POLICY" --ignore-not-found || rc=1
  fi
  if [[ "$canary_owned" == 1 ]]; then
    kubectl delete namespace "$NS" --ignore-not-found --timeout=90s || rc=1
  fi
  if [[ -n "$state" ]]; then rm -f "$state"/firecrawl-api-* "$state"/playwright-service-*; rmdir "$state" || rc=1; fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# Claim namespace first; do not delete an existing namespace.
kubectl create namespace "$NS" --save-config
canary_owned=1
kubectl apply -f "$CANARY"
kubectl -n "$NS" wait --for=condition=Ready pod/http-canary --timeout=120s
pod_ip="$(kubectl -n "$NS" get pod http-canary -o jsonpath='{.status.podIP}')"
svc_ip="$(kubectl -n "$NS" get svc http-canary -o jsonpath='{.spec.clusterIP}')"
[[ "$pod_ip" =~ ^10\.42\. && "$svc_ip" =~ ^10\.43\. ]] || { echo 'Unexpected canary IPs'; exit 1; }
link_ip="$(kubectl -n "$NS" exec http-canary -c http -- node -e 'const a=require("os").networkInterfaces().eth0.find(a=>a.family==="IPv6" && a.address.startsWith("fe80:")); if(!a)process.exit(1); console.log(a.address)')"
[[ "$link_ip" =~ ^fe80:[0-9a-f:]+$ ]] || { echo 'INCONCLUSIVE: missing link-local canary'; exit 2; }
run_id="$(date +%s)-$$"
echo "RUN_ID=$run_id LINK_LOCAL=$link_ip"
# Use explicit socket hostname with interface scope, not a URL parser.
probe() {
  local app="$1" host="$2" port="$3" path="$4"
  kubectl -n firecrawl exec "deployment/$app" -c "$(container_for "$app")" -- node -e '
    const [hostname,port,path]=process.argv.slice(1);
    const https=hostname==="example.com";
    const client=require(https?"https":"http");
    let done=false;
    const finish=s=>{if(done)return;done=true;clearTimeout(timer);console.log(s)};
    const req=client.get({hostname,port:Number(port),path,agent:false},res=>{
      let body="";
      res.on("data",c=>{if(body.length<4096)body+=c.toString()});
      res.on("end",()=>finish(res.statusCode===200 && (https || body==="firecrawl-qualification-canary")?"REACHED":"UNEXPECTED_HTTP"));
      res.on("error",()=>finish("UNEXPECTED_RESPONSE"));
    });
    const timer=setTimeout(()=>{finish("CONNECT_ERROR");req.destroy()},5000);
    req.on("error",e=>finish(["ETIMEDOUT","EHOSTUNREACH","ENETUNREACH","ECONNREFUSED","ECONNRESET","EADDRNOTAVAIL"].includes(e.code)?"CONNECT_ERROR":"UNEXPECTED_ERROR"));
  ' "$host" "$port" "$path"
}
check() {
  local stage="$1" app="$2" kind="$3" host="$4" port="$5" result
  result="$(probe "$app" "$host" "$port" "/$run_id/$stage/$app/$kind")"
  printf '%s %s %s observed=%s\n' "$stage" "$app" "$kind" "$result"
  [[ "$result" == REACHED || "$result" == CONNECT_ERROR ]] || return 1
  local key="$app/$kind"
  case "$stage" in
    before) printf '%s\n' "$result" > "$state/$app-$kind" ;;
    during)
      if [[ "$result" == REACHED ]]; then
        echo "FAIL: $key reachable during isolation"
        gap=1
      elif [[ "$(cat "$state/$app-$kind")" != REACHED ]]; then
        echo "INCONCLUSIVE: $key baseline not reachable"
        inconclusive=1
      fi ;;
    after)
      if [[ "$result" != "$(cat "$state/$app-$kind")" ]]; then
        echo "INCONCLUSIVE: $key baseline not restored"
        inconclusive=1
      fi ;;
  esac
}
phase() {
  local stage="$1" app
  for app in firecrawl-api playwright-service; do
    [[ "$(probe "$app" example.com 443 /)" == REACHED ]]
    check "$stage" "$app" link-local "$link_ip%eth0" 8080
    check "$stage" "$app" mapped-pod "::ffff:$pod_ip" 8080
    check "$stage" "$app" mapped-service "::ffff:$svc_ip" 80
  done
}
gap=0
inconclusive=0
state="$(mktemp -d)"
# Preserve original rollback and clean local state too.
phase before
[[ -z "$(kubectl -n firecrawl get networkpolicy -o name)" ]] || exit 1
policy_owned=1
kubectl create -f "$POLICY"
sleep 15
phase during
bash scripts/firecrawl-security-smoke.sh
logs="$(kubectl -n "$NS" logs pod/http-canary)"
if grep -Fq "/$run_id/during/" <<< "$logs"; then
  echo 'FAIL: canary received a request during isolation'
  gap=1
fi
kubectl delete -f "$POLICY" --ignore-not-found
policy_owned=0
sleep 15
phase after
bash scripts/firecrawl-security-smoke.sh
kubectl -n "$NS" logs pod/http-canary
if [[ "$gap" == 1 ]]; then
  echo 'FAIL: IPv6/mapped connectivity gap; rollback completed'
  exit 1
fi
if [[ "$inconclusive" == 1 ]]; then
  echo 'INCONCLUSIVE: one or more baseline/recovery checks failed'
  exit 2
fi
echo 'PASS: sampled IPv6/mapped connectivity only; not application SSRF qualification'
