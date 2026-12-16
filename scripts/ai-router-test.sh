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

  local host="${AI_ROUTER_HOST:-router.guiosoft.info}"
  local lan_ip="${AI_ROUTER_LAN_IP:-192.168.88.9}"
  local resolve_ip="${AI_ROUTER_RESOLVE_IP:-$lan_ip}"
  local key="${AI_ROUTER_API_KEY:-${OMNIROUTE_API_KEY:-}}"
  local model="${AI_ROUTER_MODEL:-openrouter/openrouter/free}"

  WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/ai-router-test.XXXXXX")"
  chmod 700 "$WORKDIR"

  local dns_ip
  dns_ip="$(resolve_lan_ip "$host" || true)"
  if [[ "$dns_ip" == "$lan_ip" ]]; then
    echo "split-DNS: $host -> $lan_ip (OK)"
  elif [[ -n "${AI_ROUTER_RESOLVE_IP:-}" ]]; then
    echo "warn: $host resolves to '$dns_ip' on MikroTik; continuing with --resolve $resolve_ip" >&2
  else
    echo "error: $host did not resolve to $lan_ip via MikroTik (got '$dns_ip'); add the split-DNS entry" >&2
    exit 1
  fi

  local base="https://$host"
  local code

  code="$(curl -sk --resolve "$host:443:$resolve_ip" -o "$WORKDIR/healthz" -w '%{http_code}' "$base/healthz")"
  if [[ "$code" != "200" ]]; then
    echo "error: LAN $base/healthz expected 200, got $code" >&2
    exit 1
  fi
  echo "LAN healthz: 200"

  code="$(curl -sk --resolve "$host:443:$resolve_ip" -o "$WORKDIR/no-key-chat.json" -w '%{http_code}' \
    -X POST "$base/v1/chat/completions" \
    -H 'Content-Type: application/json' \
    -d '{"model":"x","messages":[{"role":"user","content":"ping"}]}')"
  if [[ "$code" != "401" ]]; then
    echo "error: LAN POST /v1/chat/completions without API key expected 401, got $code" >&2
    exit 1
  fi
  echo "LAN inference without key: 401"

  code="$(curl -sk --resolve "$host:443:$resolve_ip" -o "$WORKDIR/no-key-models.json" -w '%{http_code}' "$base/v1/models")"
  if [[ "$code" != "401" ]]; then
    echo "error: LAN GET /v1/models without credential expected 401, got $code" >&2
    exit 1
  fi
  echo "LAN /v1/models without credential: 401"

  code="$(curl -sk --resolve "$host:443:$resolve_ip" -o "$WORKDIR/no-key-settings.json" -w '%{http_code}' "$base/api/settings")"
  if [[ "$code" != "401" && "$code" != "403" ]]; then
    echo "error: LAN GET /api/settings without login expected 401/403, got $code" >&2
    exit 1
  fi
  echo "LAN dashboard management API without login: $code"

  code="$(curl -sk --resolve "$host:443:$resolve_ip" -D "$WORKDIR/dashboard.headers" -o "$WORKDIR/dashboard.html" -w '%{http_code}' "$base/dashboard")"
  if [[ "$code" =~ ^(301|302|303|307|308)$ ]] && grep -qi '^location:.*login' "$WORKDIR/dashboard.headers"; then
    echo "LAN dashboard: /dashboard redirects to login ($code)"
  elif [[ "$code" == "200" ]] && grep -qiE 'type="password"|/login' "$WORKDIR/dashboard.html"; then
    echo "LAN dashboard: login page (200)"
  else
    echo "error: LAN dashboard expected redirect to login or login page, got $code" >&2
    exit 1
  fi

  if [[ -n "${AI_ROUTER_ADMIN_PASSWORD:-}" ]]; then
    AI_ROUTER_ADMIN_PASSWORD="$AI_ROUTER_ADMIN_PASSWORD" python3 - "$WORKDIR/login-request.json" <<'PY'
import json, os, sys
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump({"password": os.environ["AI_ROUTER_ADMIN_PASSWORD"]}, fh)
PY
    chmod 600 "$WORKDIR/login-request.json"
    code="$(curl -sk --resolve "$host:443:$resolve_ip" -D "$WORKDIR/login.headers" -o "$WORKDIR/login.json" -w '%{http_code}' \
      -X POST "$base/api/auth/login" \
      -H 'Content-Type: application/json' \
      --data-binary @"$WORKDIR/login-request.json")"
    if [[ "$code" != "200" ]] || ! python3 - "$WORKDIR/login.json" <<'PY'
import json, sys
assert json.load(open(sys.argv[1])).get("success") is True
PY
    then
      echo "error: admin login with AI_ROUTER_ADMIN_PASSWORD failed (HTTP $code)" >&2
      exit 1
    fi
    if ! grep -qi '^set-cookie: auth_token=' "$WORKDIR/login.headers"; then
      echo "error: admin login did not set auth_token cookie" >&2
      exit 1
    fi
    echo "LAN dashboard admin login: 200 + auth_token cookie"
  else
    echo "warn: AI_ROUTER_ADMIN_PASSWORD not set; skipping admin login check" >&2
  fi

  if [[ -z "$key" ]]; then
    echo "error: AI_ROUTER_API_KEY (or OMNIROUTE_API_KEY) is required for authenticated checks" >&2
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

  code="$(curl -sk --resolve "$host:443:$resolve_ip" -K "$WORKDIR/auth.curl" -o "$WORKDIR/models.json" -w '%{http_code}' "$base/v1/models")"
  if [[ "$code" != "200" ]]; then
    echo "error: LAN GET /v1/models with key expected 200, got $code" >&2
    exit 1
  fi
  python3 - "$WORKDIR/models.json" <<'PY'
import json, sys
payload = json.load(open(sys.argv[1]))
models = payload.get("data")
assert isinstance(models, list) and models, "models list empty"
print(f"LAN /v1/models with key: 200 ({len(models)} models)")
PY

  python3 - "$model" "$WORKDIR/chat-request.json" <<'PY'
import json, sys
with open(sys.argv[2], "w", encoding="utf-8") as fh:
    json.dump(
        {
            "model": sys.argv[1],
            "messages": [{"role": "user", "content": "Responda apenas: pong"}],
            "max_tokens": 16,
        },
        fh,
    )
PY
  code="$(curl -sk --resolve "$host:443:$resolve_ip" -K "$WORKDIR/auth.curl" -o "$WORKDIR/chat.json" -w '%{http_code}' \
    -X POST "$base/v1/chat/completions" \
    -H 'Content-Type: application/json' \
    --data-binary @"$WORKDIR/chat-request.json")"
  if [[ "$code" != "200" ]]; then
    echo "error: LAN POST /v1/chat/completions with key expected 200, got $code" >&2
    head -c 500 "$WORKDIR/chat.json" >&2 || true
    echo >&2
    exit 1
  fi
  python3 - "$WORKDIR/chat.json" <<'PY'
import json, sys
payload = json.load(open(sys.argv[1]))
choices = payload.get("choices")
assert isinstance(choices, list) and choices, "no choices in chat response"
print(f"LAN /v1/chat/completions with key: 200 (model={payload.get('model')})")
PY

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
  echo "AI Router live test: OK"
}

case "$ACTION" in
  status) status ;;
  test) test_live ;;
  *) echo "usage: $0 status|test" >&2; exit 2 ;;
esac
