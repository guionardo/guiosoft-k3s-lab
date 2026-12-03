#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
POLICY=kubernetes/qualification/firecrawl/networkpolicy.yaml
CANARY=kubernetes/qualification/firecrawl/canary.yaml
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
cleanup() {
  rc=$?
  trap - EXIT
  if [[ "$policy_owned" == 1 ]]; then
    kubectl delete -f "$POLICY" --ignore-not-found || rc=1
  fi
  if [[ "$canary_owned" == 1 ]]; then
    kubectl delete namespace "$NS" --ignore-not-found --timeout=90s || rc=1
  fi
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
run_id="$(date +%s)-$$"
# Direct Node HTTP client: does not exercise Firecrawl URL validation/browser.
# Distinguish timeout/connection error from exec failures by explicit result token.
probe() {
  local app="$1" url="$2" expected="$3" result
  result="$(kubectl -n firecrawl exec "deployment/$app" -c "$(container_for "$app")" -- node -e '
    const http=require("http"), https=require("https");
    const u=new URL(process.argv[1]);
    const client=u.protocol==="https:"?https:http;
    let done=false;
    const finish=s=>{if(done)return;done=true;clearTimeout(timer);console.log(s);};
    const req=client.get(u,{agent:false},res=>{
      let body="";
      res.on("data",c=>{if(body.length<4096)body+=c.toString();});
      res.on("end",()=>finish(res.statusCode===200 && (u.hostname==="example.com" || body==="firecrawl-qualification-canary")?"REACHED":"UNEXPECTED_HTTP"));
      res.on("error",()=>finish("UNEXPECTED_RESPONSE"));
    });
    const timer=setTimeout(()=>{finish("CONNECT_ERROR");req.destroy();},5000);
    req.on("error",e=>finish(["ETIMEDOUT","EHOSTUNREACH","ENETUNREACH","ECONNREFUSED","ECONNRESET","EAI_AGAIN","ENOTFOUND"].includes(e.code)?"CONNECT_ERROR":"UNEXPECTED_ERROR"));
  ' "$url")"
  printf '%s %s expected=%s observed=%s\n' "$app" "$url" "$expected" "$result"
  [[ "$result" == "$expected" ]]
}
phase() {
  local stage="$1" expected="$2" app
  for app in firecrawl-api playwright-service; do
    probe "$app" "https://example.com/" REACHED
    probe "$app" "http://$pod_ip:8080/$run_id/$stage/$app/pod" "$expected"
    probe "$app" "http://$svc_ip/$run_id/$stage/$app/service" "$expected"
    probe "$app" "http://http-canary.$NS.svc.cluster.local/$run_id/$stage/$app/dns" "$expected"
  done
}
phase before REACHED
# Recheck ownership assumption before creating policies; create rather than overwrite.
[[ -z "$(kubectl -n firecrawl get networkpolicy -o name)" ]] || exit 1
policy_owned=1
kubectl create -f "$POLICY"
sleep 15
phase during CONNECT_ERROR
bash scripts/firecrawl-security-smoke.sh
logs="$(kubectl -n "$NS" logs pod/http-canary)"
if grep -Fq "/$run_id/during/" <<< "$logs"; then
  echo 'FAIL: canary received a request during isolation'; exit 1
fi
kubectl delete -f "$POLICY" --ignore-not-found
policy_owned=0
sleep 15
phase after REACHED
bash scripts/firecrawl-security-smoke.sh
kubectl -n "$NS" logs pod/http-canary
echo 'PASS: sampled IPv4 pod/service connectivity isolation; not complete SSRF qualification'
