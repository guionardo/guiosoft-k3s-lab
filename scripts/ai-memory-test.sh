#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

ACTION="${1:-test}"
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

status() {
  need kubectl
  kubectl -n ai get deploy,rs,pod,svc,pvc,ingress,probe,cm -o wide
}

resolve_lan_ip() {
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

  local host="${AI_MEMORY_HOST:-memory.guiosoft.info}"
  local lan_ip="${AI_MEMORY_LAN_IP:-192.168.88.9}"
  local resolve_ip="${AI_MEMORY_RESOLVE_IP:-$lan_ip}"
  local key="${AI_MEMORY_API_KEY:-${MEMORY_API_KEY:-}}"
  local base="https://$host"

  WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/ai-memory-test.XXXXXX")"
  chmod 700 "$WORKDIR"

  local dns_ip
  dns_ip="$(resolve_lan_ip "$host" || true)"
  if [[ "$dns_ip" == "$lan_ip" ]]; then
    echo "split-DNS: $host -> $lan_ip (OK)"
  elif [[ -n "${AI_MEMORY_RESOLVE_IP:-}" ]]; then
    echo "warn: $host resolves to '$dns_ip' on MikroTik; continuing with --resolve $resolve_ip" >&2
  else
    echo "error: $host did not resolve to $lan_ip via MikroTik (got '$dns_ip'); add the split-DNS entry" >&2
    exit 1
  fi

  local code
  code="$(curl -sk --resolve "$host:443:$resolve_ip" -o "$WORKDIR/health.json" -w '%{http_code}' "$base/api/health")"
  if [[ "$code" != "200" ]]; then
    echo "error: LAN $base/api/health expected 200, got $code" >&2
    exit 1
  fi
  python3 - "$WORKDIR/health.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
assert data.get("status") == "healthy", data
PY
  echo "LAN health: 200 healthy (unauthenticated)"

  code="$(curl -sk --resolve "$host:443:$resolve_ip" -o "$WORKDIR/no-auth-memories.json" -w '%{http_code}' \
    -X POST "$base/api/memories" \
    -H 'Content-Type: application/json' \
    -d '{"content":"ai-memory-test unauthorized probe"}')"
  if [[ "$code" != "401" ]]; then
    echo "error: LAN POST /api/memories without key expected 401, got $code" >&2
    exit 1
  fi
  echo "LAN REST without key: 401"

  code="$(curl -sk --resolve "$host:443:$resolve_ip" -o "$WORKDIR/no-auth-mcp.json" -w '%{http_code}' \
    -X POST "$base/mcp" -H 'Content-Type: application/json' \
    -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}')"
  if [[ "$code" != "401" ]]; then
    echo "error: LAN POST /mcp without key expected 401, got $code" >&2
    exit 1
  fi
  echo "LAN MCP without key: 401"

  if [[ -z "$key" ]]; then
    echo "error: AI_MEMORY_API_KEY (or MEMORY_API_KEY) is required for authenticated checks" >&2
    exit 1
  fi

  KEY="$key" python3 - "$WORKDIR/auth.curl" <<'PY'
import os, sys
key = os.environ["KEY"]
escaped = key.replace("\\", "\\\\").replace('"', '\\"')
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    fh.write(f'header = "Authorization: Bearer {escaped}"\n')
PY
  chmod 600 "$WORKDIR/auth.curl"

  cat > "$WORKDIR/init.json" <<'JSON'
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"ai-memory-smoke","version":"1"}}}
JSON
  code="$(curl -sk --resolve "$host:443:$resolve_ip" -K "$WORKDIR/auth.curl" -o "$WORKDIR/init-response.json" -w '%{http_code}' \
    -X POST "$base/mcp" -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
    --data-binary @"$WORKDIR/init.json")"
  if [[ "$code" != "200" ]] || ! python3 - "$WORKDIR/init-response.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
assert data.get("result", {}).get("serverInfo", {}).get("name") == "mcp-memory-service", data
PY
  then
    echo "error: LAN MCP initialize with key failed (HTTP $code)" >&2
    exit 1
  fi
  echo "LAN MCP initialize with key: 200 (mcp-memory-service)"

  cat > "$WORKDIR/tools-list.json" <<'JSON'
{"jsonrpc":"2.0","id":2,"method":"tools/list"}
JSON
  code="$(curl -sk --resolve "$host:443:$resolve_ip" -K "$WORKDIR/auth.curl" -o "$WORKDIR/tools-response.json" -w '%{http_code}' \
    -X POST "$base/mcp" -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
    --data-binary @"$WORKDIR/tools-list.json")"
  if [[ "$code" != "200" ]] || ! python3 - "$WORKDIR/tools-response.json" <<'PY'
import json, sys
tools = {t["name"] for t in json.load(open(sys.argv[1])).get("result", {}).get("tools", [])}
required = {"memory_store", "memory_search", "memory_list", "memory_delete"}
assert required <= tools, sorted(required - tools)
print(f"LAN MCP tools/list: 200 ({len(tools)} tools)")
PY
  then
    echo "error: LAN MCP tools/list with key failed (HTTP $code)" >&2
    exit 1
  fi

  local marker
  marker="ai-memory-smoke-$(date +%s)-$RANDOM"
  MARKER="$marker" python3 - "$WORKDIR/store.json" <<'PY'
import json, os, sys
marker = os.environ["MARKER"]
payload = {
    "jsonrpc": "2.0",
    "id": 3,
    "method": "tools/call",
    "params": {
        "name": "memory_store",
        "arguments": {
            "content": f"Smoke test {marker}: temporary integration memory for round-trip validation.",
            "metadata": {"tags": ["smoke", "ai-memory-test"]},
        },
    },
}
json.dump(payload, open(sys.argv[1], "w"))
PY
  code="$(curl -sk --resolve "$host:443:$resolve_ip" -K "$WORKDIR/auth.curl" -o "$WORKDIR/store-response.json" -w '%{http_code}' \
    -X POST "$base/mcp" -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
    --data-binary @"$WORKDIR/store.json")"
  if [[ "$code" != "200" ]] || ! python3 - "$WORKDIR/store-response.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
assert "error" not in data, data
result = data.get("result") or {}
assert not result.get("isError"), result
text = "".join(c.get("text", "") for c in result.get("content", []))
assert text and not text.lower().startswith("error"), text[:200]
PY
  then
    echo "error: LAN MCP memory_store failed (HTTP $code)" >&2
    exit 1
  fi
  echo "LAN MCP memory_store: 200"

  MARKER="$marker" python3 - "$WORKDIR/search.json" <<'PY'
import json, os, sys
marker = os.environ["MARKER"]
payload = {
    "jsonrpc": "2.0",
    "id": 4,
    "method": "tools/call",
    "params": {
        "name": "memory_search",
        "arguments": {"query": marker, "mode": "exact", "limit": 5, "max_response_chars": 30000},
    },
}
json.dump(payload, open(sys.argv[1], "w"))
PY
  code="$(curl -sk --resolve "$host:443:$resolve_ip" -K "$WORKDIR/auth.curl" -o "$WORKDIR/search-response.json" -w '%{http_code}' \
    -X POST "$base/mcp" -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
    --data-binary @"$WORKDIR/search.json")"
  if [[ "$code" != "200" ]] || ! MARKER="$marker" python3 - "$WORKDIR/search-response.json" <<'PY'
import json, os, sys
marker = os.environ["MARKER"]
data = json.load(open(sys.argv[1]))
assert "error" not in data, data
result = data.get("result") or {}
assert not result.get("isError"), result
text = "".join(c.get("text", "") for c in result.get("content", []))
assert marker in text, text[:300]
PY
  then
    echo "error: LAN MCP memory_search did not find the marker (HTTP $code)" >&2
    exit 1
  fi
  echo "LAN MCP memory_search: 200 (round-trip marker found)"

  MARKER="$marker" python3 - "$WORKDIR/rest-search.json" <<'PY'
import json, os, sys
json.dump({"query": os.environ["MARKER"], "n_results": 10}, open(sys.argv[1], "w"))
PY
  code="$(curl -sk --resolve "$host:443:$resolve_ip" -K "$WORKDIR/auth.curl" -o "$WORKDIR/rest-search-response.json" -w '%{http_code}' \
    -X POST "$base/api/search" -H 'Content-Type: application/json' --data-binary @"$WORKDIR/rest-search.json")"
  if [[ "$code" != "200" ]]; then
    echo "error: LAN REST POST /api/search expected 200, got $code" >&2
    exit 1
  fi
  local content_hash
  content_hash="$(MARKER="$marker" python3 - "$WORKDIR/rest-search-response.json" <<'PY'
import json, os, sys
marker = os.environ["MARKER"]
data = json.load(open(sys.argv[1]))
for item in data.get("results", []):
    memory = item.get("memory", {})
    if marker in (memory.get("content") or ""):
        print(memory["content_hash"])
        break
PY
)"
  if [[ -n "$content_hash" ]]; then
    code="$(curl -sk --resolve "$host:443:$resolve_ip" -K "$WORKDIR/auth.curl" -o /dev/null -w '%{http_code}' \
      -X DELETE "$base/api/memories/$content_hash")"
    if [[ "$code" != "200" ]]; then
      echo "warn: could not delete smoke memory $content_hash (HTTP $code)" >&2
    else
      echo "LAN REST search + cleanup delete: 200"
    fi
  else
    echo "warn: smoke memory was not found in REST search for cleanup" >&2
  fi

  local public_ip
  public_ip="$(resolve_public_ip "$host")"
  if [[ -z "$public_ip" ]]; then
    echo "error: could not resolve public address of $host" >&2
    exit 1
  fi
  code="$(curl -s -o /dev/null -w '%{http_code}' --resolve "$host:443:$public_ip" "$base/")"
  if [[ "$code" != "404" ]]; then
    echo "error: public $base/ expected 404, got $code" >&2
    exit 1
  fi
  echo "public block: $base/ -> 404 (via Cloudflare $public_ip)"

  echo
  echo "AI Memory live test: OK"
}

case "$ACTION" in
  status) status ;;
  test) test_live ;;
  *) echo "usage: $0 status|test" >&2; exit 2 ;;
esac
