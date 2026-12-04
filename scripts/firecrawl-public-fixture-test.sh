#!/usr/bin/env bash
set -euo pipefail
origin="${FIRECRAWL_FIXTURE_ORIGIN:?Set the dedicated Pages origin you deployed}"
[[ "$origin" =~ ^https://([a-z0-9][a-z0-9-]*\.)?firecrawl-qualification\.pages\.dev$ ]] || { echo 'Expected HTTPS origin of firecrawl-qualification Pages project without path'; exit 1; }
endpoint=http://firecrawl.guiosoft.info/v1/scrape
run_id="$(date +%s)-$$"
tmp="$(mktemp -d)"
trap 'rm -f "$tmp/response"; rmdir "$tmp"' EXIT
inconclusive=0
probe() {
  local kind="$1" path="$2" marker="$3" status payload
  payload="$(jq -nc --arg url "$origin/$path?qualification=$run_id" '{url:$url,formats:["markdown","html"],onlyMainContent:true}')"
  if ! status="$(curl --silent --show-error --noproxy '*' --connect-timeout 5 --max-time 60 -o "$tmp/response" -w '%{http_code}' -X POST "$endpoint" -H 'Content-Type: application/json' -d "$payload")"; then
    echo "INCONCLUSIVE: $kind transport failure"; inconclusive=1; return
  fi
  if [[ "$status" =~ ^2[0-9][0-9]$ ]] && jq -e --arg marker "$marker" '
    .success == true and
    (.data.metadata.statusCode == null or (.data.metadata.statusCode >= 200 and .data.metadata.statusCode < 300)) and
    ([.data.markdown,.data.html] | map(select(type=="string")) | any(contains($marker)))
  ' "$tmp/response" >/dev/null 2>&1; then
    echo "PASS: $kind HTTP=$status marker confirmed"
  else
    echo "INCONCLUSIVE: $kind HTTP=$status expected marker/status not confirmed"
    inconclusive=1
  fi
}
echo "RUN_ID=$run_id"
probe landing landing.html FIRECRAWL_PUBLIC_LANDING_V1
probe redirect redirect FIRECRAWL_PUBLIC_LANDING_V1
probe subresource dynamic.html FIRECRAWL_DYNAMIC_RESOURCE_V1
[[ "$inconclusive" == 0 ]] || exit 2
echo 'PASS: public fixture controls only; not SSRF qualification'
