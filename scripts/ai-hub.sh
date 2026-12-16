#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

ACTION="${1:-validate}"
WORKDIR=""

cleanup() {
  if [[ -n "$WORKDIR" ]]; then
    rm -rf "$WORKDIR"
  fi
}
trap cleanup EXIT

need() {
  command -v "$1" >/dev/null 2>&1 || { echo "error: required command not found: $1" >&2; exit 1; }
}

build() {
  need python3
  python3 scripts/ai-hub-build.py "$@"
}

validate() {
  need python3
  need kubectl

  echo "AI Hub validation (offline)"
  echo

  bash -n scripts/ai-router-test.sh
  bash -n scripts/ai-memory-test.sh
  bash -n scripts/dr-pv-remap.sh scripts/dr-preflight.sh scripts/dr-neutralize.sh scripts/dr-activate-observability.sh
  echo "AI Router/Memory/DR scripts syntax: OK"

  python3 -B -m unittest discover -s scripts/tests -p 'test_ai_hub.py' -v

  WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/ai-hub-validate.XXXXXX")"

  python3 -B scripts/ai-hub-build.py --out-dir "$WORKDIR/site" >/dev/null
  if ! diff -ru kubernetes/apps/ai/hub/generated "$WORKDIR/site"; then
    echo "error: committed generated site is stale; run: make ai-hub-build" >&2
    exit 1
  fi
  echo "Generated site matches catalog.yaml: OK"

  kubectl kustomize kubernetes/apps/ai > "$WORKDIR/ai.yaml"
  kubectl apply --dry-run=client -f "$WORKDIR/ai.yaml" >/dev/null
  echo "kustomize + client dry-run: OK"

  kubectl kustomize clusters/guiosoft-info >/dev/null
  echo "Flux cluster kustomization: OK"

  kubectl kustomize kubernetes/observability >/dev/null
  echo "Observability kustomization: OK"

  if grep -E '^[[:space:]]*image:' "$WORKDIR/ai.yaml" | grep -vq '@sha256:'; then
    echo "error: unpinned image reference in ai hub manifests" >&2
    grep -E '^[[:space:]]*image:' "$WORKDIR/ai.yaml" >&2
    exit 1
  fi
  echo "Image pinning by digest: OK"

  kubectl kustomize kubernetes/apps/firecrawl > "$WORKDIR/firecrawl.yaml"
  python3 -B scripts/ai-hub-validate.py \
    --rendered "$WORKDIR/ai.yaml" \
    --rendered "$WORKDIR/firecrawl.yaml"

  echo
  echo "AI Hub validation: OK"
  echo "No Kubernetes or network resources were changed."
}

status() {
  need kubectl
  kubectl -n ai get deploy,pod,svc,ingress,probe,cm -o wide
}

resolve_ip() {
  if command -v dig >/dev/null 2>&1; then
    dig +short "$1" @192.168.88.1 2>/dev/null | awk '/^[0-9]+\./ {print $1; exit}'
  elif command -v getent >/dev/null 2>&1; then
    getent hosts "$1" 2>/dev/null | awk '{print $1; exit}'
  fi
}

resolve_public_ip() {
  local out=""
  if command -v dig >/dev/null 2>&1; then
    out="$(dig +short "$1" @1.1.1.1 2>/dev/null | awk '/^[0-9]+\./ {print $1; exit}')"
  fi
  if [[ -z "$out" ]] && command -v curl >/dev/null 2>&1; then
    out="$(curl -s "https://cloudflare-dns.com/dns-query?name=$1&type=A" -H 'accept: application/dns-json' | tr ',' '\n' | awk -F'"' '/"data"/ {print $4; exit}')"
  fi
  printf '%s' "$out"
}

test_live() {
  need curl
  need python3

  local host="${AI_HUB_HOST:-hub.guiosoft.info}"
  local lan_ip="${AI_HUB_LAN_IP:-192.168.88.9}"
  local resolve_ip="${AI_HUB_RESOLVE_IP:-$lan_ip}"
  local wait_seconds="${AI_HUB_STATUS_WAIT:-240}"

  WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/ai-hub-test.XXXXXX")"

  local dns_ip
  dns_ip="$(resolve_ip "$host" || true)"
  if [[ "$dns_ip" == "$lan_ip" ]]; then
    echo "split-DNS: $host -> $lan_ip (OK)"
  elif [[ -n "${AI_HUB_RESOLVE_IP:-}" ]]; then
    echo "warn: $host resolves to '$dns_ip' on MikroTik; continuing with --resolve $resolve_ip" >&2
  else
    echo "error: $host did not resolve to $lan_ip via MikroTik (got '$dns_ip'); add the split-DNS entry" >&2
    exit 1
  fi

  local code
  code="$(curl -sk -o "$WORKDIR/index.html" -w '%{http_code}' --resolve "$host:443:$resolve_ip" "https://$host/")"
  if [[ "$code" != "200" ]]; then
    echo "error: LAN https://$host/ expected 200, got $code" >&2
    exit 1
  fi
  grep -q "Firecrawl" "$WORKDIR/index.html" || { echo "error: portal page does not list Firecrawl" >&2; exit 1; }
  grep -q "memory.guiosoft.info" "$WORKDIR/index.html" || { echo "error: portal page does not list memory" >&2; exit 1; }
  echo "LAN page: https://$host/ -> 200, lists memory and Firecrawl"

  code="$(curl -sk -o "$WORKDIR/catalog.json" -w '%{http_code}' --resolve "$host:443:$resolve_ip" "https://$host/catalog.json")"
  if [[ "$code" != "200" ]]; then
    echo "error: LAN https://$host/catalog.json expected 200, got $code" >&2
    exit 1
  fi
  python3 - "$WORKDIR/catalog.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
ids = {s["id"] for s in data["services"]}
hosts = {s["hostname"] for s in data["services"]}
assert {"hub", "router", "memory", "firecrawl"} <= ids, ids
assert {"hub.guiosoft.info", "router.guiosoft.info", "memory.guiosoft.info", "firecrawl.guiosoft.info"} <= hosts, hosts
PY
  echo "LAN catalog.json: OK (hub + router + memory + firecrawl)"

  local deadline=$(( $(date +%s) + wait_seconds ))
  while :; do
    code="$(curl -sk -o "$WORKDIR/status.json" -w '%{http_code}' --resolve "$host:443:$resolve_ip" "https://$host/status.json" || true)"
    if [[ "$code" == "200" ]] && python3 - "$WORKDIR/status.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
assert data["services"]["hub"]["status"] == "up", data
assert data["services"]["router"]["status"] == "up", data
assert data["services"]["firecrawl"]["status"] == "up", data
assert data["services"]["memory"]["status"] == "up", data
PY
    then
      break
    fi
    if (( $(date +%s) >= deadline )); then
      echo "error: status.json did not report hub, router, firecrawl and memory up within ${wait_seconds}s" >&2
      cat "$WORKDIR/status.json" 2>/dev/null >&2 || true
      exit 1
    fi
    sleep 5
  done
  echo "LAN status.json: hub=up router=up firecrawl=up memory=up"

  local fc_code
  fc_code="$(curl -sS --max-time 120 -o "$WORKDIR/firecrawl.json" -w '%{http_code}' \
    -X POST http://firecrawl.guiosoft.info/v1/scrape \
    -H 'Content-Type: application/json' \
    -d '{"url":"https://example.com/","formats":["markdown"]}' || true)"
  if [[ "$fc_code" != "200" ]] || ! python3 - "$WORKDIR/firecrawl.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
assert data.get("success") is True, data
assert ((data.get("data") or {}).get("markdown") or "").strip(), "empty markdown"
PY
  then
    echo "error: LAN Firecrawl POST /v1/scrape failed (HTTP $fc_code)" >&2
    exit 1
  fi
  echo "LAN firecrawl /v1/scrape: 200 success=true"

  local public_ip check_host
  for check_host in "$host" router.guiosoft.info firecrawl.guiosoft.info memory.guiosoft.info; do
    public_ip="$(resolve_public_ip "$check_host")"
    if [[ -z "$public_ip" ]]; then
      echo "error: could not resolve public address of $check_host" >&2
      exit 1
    fi
    code="$(curl -s -o /dev/null -w '%{http_code}' --resolve "$check_host:443:$public_ip" "https://$check_host/")"
    if [[ "$code" != "404" ]]; then
      echo "error: public https://$check_host/ expected 404, got $code" >&2
      exit 1
    fi
    echo "public block: https://$check_host/ -> 404 (via Cloudflare $public_ip)"
  done

  echo
  echo "AI Hub live test: OK"
}

case "$ACTION" in
  build) build ;;
  validate) validate ;;
  status) status ;;
  test) test_live ;;
  *) echo "usage: $0 build|validate|status|test" >&2; exit 2 ;;
esac
