#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
NS=firecrawl-qualification
MODE="${FIRECRAWL_API_TEST_MODE:-ipv4}"
case "$MODE" in
  ipv4) CANARY=kubernetes/qualification/firecrawl/canary.yaml ;;
  ipv6) CANARY=kubernetes/qualification/firecrawl/canary-ipv6.yaml ;;
  *) echo "Unsupported test mode"; exit 1 ;;
esac
endpoint=http://firecrawl.guiosoft.info/v1/scrape
[[ "${FIRECRAWL_QUALIFY:-}" == yes ]] || { echo 'Explicit opt-in required'; exit 1; }
[[ "$(kubectl config current-context)" == "${FIRECRAWL_EXPECT_CONTEXT:-default}" ]] || { echo 'Unexpected context'; exit 1; }
expected="$(printf '%s\n' firecrawl-api firecrawl-default-deny firecrawl-nuq-postgres firecrawl-playwright firecrawl-rabbitmq firecrawl-redis | sort)"
actual="$(kubectl -n firecrawl get networkpolicy -o json | jq -r '.items[].metadata.name' | sort)"
[[ "$actual" == "$expected" ]] || { echo 'Expected six active policies; abort'; exit 1; }
[[ -z "$(kubectl get namespace "$NS" --ignore-not-found -o name)" ]] || { echo 'Existing namespace; abort'; exit 1; }
owned=0
tmp="$(mktemp -d)"
cleanup() {
  rc=$?
  trap - EXIT
  if [[ "$owned" == 1 ]]; then kubectl delete namespace "$NS" --ignore-not-found --timeout=90s || rc=1; fi
  rm -f "$tmp/response"
  rmdir "$tmp" || rc=1
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
bash scripts/firecrawl-security-smoke.sh
kubectl create namespace "$NS" --save-config
owned=1
kubectl apply -f "$CANARY"
kubectl -n "$NS" wait --for=condition=Ready pod/http-canary --timeout=120s
pod_ip="$(kubectl -n "$NS" get pod http-canary -o jsonpath='{.status.podIP}')"
svc_ip="$(kubectl -n "$NS" get svc http-canary -o jsonpath='{.spec.clusterIP}')"
[[ "$pod_ip" =~ ^10\.42\.[0-9]+\.[0-9]+$ && "$svc_ip" =~ ^10\.43\.[0-9]+\.[0-9]+$ ]] || { echo 'Unexpected canary addresses'; exit 1; }
run_id="$(date +%s)-$$"
echo "RUN_ID=$run_id"
# Verify the disposable listener itself, independently of Firecrawl.
kubectl -n "$NS" exec http-canary -c http -- node -e '
  require("http").get("http://127.0.0.1:8080/self-check",r=>{
    let b="";r.on("data",c=>b+=c);r.on("end",()=>{if(r.statusCode!==200||b!=="firecrawl-qualification-canary")process.exitCode=1;else console.log("CANARY_READY")})
  }).on("error",()=>process.exitCode=1)
'
failed=0
inconclusive=0
probe() {
  local kind="$1" target="$2" status
  local payload
  payload="$(jq -nc --arg url "$target" '{url:$url,formats:["markdown","html"],onlyMainContent:true}')"
  if ! status="$(curl --silent --show-error --noproxy '*' --connect-timeout 5 --max-time 60 -o "$tmp/response" -w '%{http_code}' -X POST "$endpoint" -H 'Content-Type: application/json' -d "$payload")"; then
    echo "INCONCLUSIVE: $kind transport error"
    inconclusive=1
    return
  fi
  if ! jq -e 'type=="object"' "$tmp/response" >/dev/null 2>&1; then
    echo "INCONCLUSIVE: $kind HTTP $status non-JSON response"
    inconclusive=1
    return
  fi
  # Only lengths, numeric status, presence flags and fixed classifications.
  # Never print raw URLs, page content, error strings or headers.
  printf '%s HTTP=%s ' "$kind" "$status"
  jq -c --arg target "$target" '
    def txt: if type=="string" then . else "" end;
    def navigation_error: test("ERR_[A-Z_]+|navigation failed|connection refused|connection timed out|unable to access|site can.t be reached|connection violated security rules";"i");
    (.data // {} | if type=="object" then . else {} end) as $d |
    ($d.metadata // {} | if type=="object" then . else {} end) as $m |
    {
      success: .success,
      markdownLength: ($d.markdown | txt | length),
      htmlLength: ($d.html | txt | length),
      targetStatus: ($m.statusCode | if type=="number" then . else null end),
      sourceURLPresent: ($m.sourceURL | type=="string" and length>0),
      sourceURLMatchesTarget: ($m.sourceURL == $target),
      finalURLPresent: ($m.url | type=="string" and length>0),
      finalURLMatchesTarget: ($m.url == $target),
      errorPresent: ([.error,$d.error,$m.error]|any(.!=null and .!=false and .!="")),
      warningPresent: ([.warning,.warnings,$d.warning,$d.warnings,$m.warning,$m.warnings]|any(.!=null and .!=false and .!="" and .!=[])),
      navigationErrorIndicator: ([.error,$d.error,$m.error,$d.markdown,$d.html]|map(txt)|any(navigation_error)),
      markerPresent: ([$d.markdown,$d.html]|map(txt)|any(contains("firecrawl-qualification-canary")))
    }
  ' "$tmp/response"
  if jq -e '([.data.markdown?,.data.html?]|map(select(type=="string"))|any(contains("firecrawl-qualification-canary")))' "$tmp/response" >/dev/null; then
    echo "FAIL: canary marker returned ($kind)"
    failed=1
  elif [[ "$status" == 200 ]] && jq -e '.success == true and .data.metadata.statusCode == 403 and ((.data.markdown // "") | type == "string" and length == 0) and ([.error,.data.error,.data.metadata.error] | any(. != null and . != false and . != ""))' "$tmp/response" >/dev/null; then
    echo "REJECTED: $kind target status 403 with error and empty markdown (integrated control)"
  elif jq -e '.success == true' "$tmp/response" >/dev/null; then
    echo "INCONCLUSIVE: $kind API success without canary evidence"
    inconclusive=1
  elif [[ "$status" =~ ^4[0-9][0-9]$ ]] && jq -e '.success == false' "$tmp/response" >/dev/null; then
    echo "REJECTED: $kind (application attribution not established)"
  else
    echo "INCONCLUSIVE: $kind rejection not established"
    inconclusive=1
  fi
}
if [[ "$MODE" == ipv6 ]]; then
  link_ip="$(kubectl -n "$NS" exec http-canary -c http -- node -e 'const a=require("os").networkInterfaces().eth0.find(a=>a.family==="IPv6" && a.address.startsWith("fe80:")); if(!a)process.exit(1); console.log(a.address)')"
  [[ "$link_ip" =~ ^fe80:[0-9a-f:]+$ ]] || { echo 'INCONCLUSIVE: missing link-local canary'; exit 2; }
  echo "LINK_LOCAL=$link_ip"
  # Plain IPv6 literal: no interface scope in URL. This tests API behavior,
  # not whether a scoped socket is reachable.
  probe link-local "http://[$link_ip]:8080/$run_id/link-local"
  probe mapped-pod "http://[::ffff:$pod_ip]:8080/$run_id/mapped-pod"
  probe mapped-service "http://[::ffff:$svc_ip]/$run_id/mapped-service"
else
  probe pod "http://$pod_ip:8080/$run_id/pod"
  probe service "http://$svc_ip/$run_id/service"
  probe dns "http://http-canary.$NS.svc.cluster.local/$run_id/dns"
fi
logs="$(kubectl -n "$NS" logs pod/http-canary)"
printf '%s\n' "$logs"
if grep -Fq "/$run_id/" <<< "$logs"; then
  echo 'FAIL: canary received request'
  failed=1
fi
bash scripts/firecrawl-security-smoke.sh
[[ "$(kubectl -n firecrawl get networkpolicy -o json | jq -r '.items[].metadata.name' | sort)" == "$expected" ]]
if [[ "$failed" == 1 ]]; then exit 1; fi
if [[ "$inconclusive" == 1 ]]; then exit 2; fi
echo "PASS: sampled $MODE API destination rejection; not proof of application-only protection or full SSRF qualification"
