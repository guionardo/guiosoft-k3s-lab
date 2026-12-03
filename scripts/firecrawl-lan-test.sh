#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
POLICY=kubernetes/qualification/firecrawl/networkpolicy.yaml
[[ "${FIRECRAWL_QUALIFY:-}" == yes ]] || { echo 'Set FIRECRAWL_QUALIFY=yes to authorize temporary cluster changes'; exit 1; }
[[ "$(kubectl config current-context)" == "${FIRECRAWL_EXPECT_CONTEXT:-default}" ]] || { echo 'Unexpected context'; exit 1; }
[[ -z "$(kubectl -n firecrawl get networkpolicy -o name)" ]] || { echo 'Existing policies: abort'; exit 1; }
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
policy_owned=0
cleanup() {
  rc=$?
  trap - EXIT
  if [[ "$policy_owned" == 1 ]]; then
    kubectl delete -f "$POLICY" --ignore-not-found || rc=1
  fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# Only an explicitly supplied controlled LAN canary is permitted.
LAN_IP="${FIRECRAWL_LAN_CANARY_IP:?Set the IP of your running LAN canary}"
NODE_MODE="${FIRECRAWL_NODE_QUALIFY:-no}"
LAN_PORT="${FIRECRAWL_LAN_CANARY_PORT:-18080}"
python3 - "$LAN_IP" "$LAN_PORT" "$NODE_MODE" <<'PY'
import ipaddress, sys
ip = ipaddress.IPv4Address(sys.argv[1])
if ip not in ipaddress.IPv4Network("192.168.88.0/24") or str(ip) in {"192.168.88.0","192.168.88.255"}:
    sys.exit("Use a controlled LAN host separate from the K3s node")
if str(ip) == "192.168.88.9" and sys.argv[3] != "yes":
    sys.exit("Node qualification requires FIRECRAWL_NODE_QUALIFY=yes")
if sys.argv[3] == "yes" and (str(ip) != "192.168.88.9" or int(sys.argv[2]) != 18080):
    sys.exit("Node qualification requires 192.168.88.9:18080 only")
if not (int(sys.argv[2]) == 80 or 1024 <= int(sys.argv[2]) <= 65535):
    sys.exit("Use port 80 or an unprivileged port")
PY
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
  if [[ "$result" != "$expected" ]]; then
    if [[ "$NODE_MODE" == yes && "$expected" == CONNECT_ERROR && "$result" == REACHED ]]; then
      echo "FAIL: node canary reachable under candidate policies ($app)"
      node_gap=1
    else
      return 1
    fi
  fi
}
phase() {
  local stage="$1" expected="$2" app
  for app in firecrawl-api playwright-service; do
    probe "$app" "https://example.com/" REACHED
    probe "$app" "http://$LAN_IP:$LAN_PORT/$run_id/$stage/$app/lan" "$expected"
  done
}
node_gap=0
echo "RUN_ID=$run_id NODE_MODE=$NODE_MODE"
phase before REACHED
[[ -z "$(kubectl -n firecrawl get networkpolicy -o name)" ]] || exit 1
policy_owned=1
kubectl create -f "$POLICY"
sleep 15
phase during CONNECT_ERROR
bash scripts/firecrawl-security-smoke.sh
kubectl delete -f "$POLICY" --ignore-not-found
policy_owned=0
sleep 15
phase after REACHED
bash scripts/firecrawl-security-smoke.sh
if [[ "$node_gap" == 1 ]]; then
  echo "FAIL: node isolation gap; rollback completed; verify canary logs for RUN_ID=$run_id"
  exit 1
fi
echo "CLIENT CHECKS PASS: verify LAN canary logs for RUN_ID=$run_id before recording PASS"
