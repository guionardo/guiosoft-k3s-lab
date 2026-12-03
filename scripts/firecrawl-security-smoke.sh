#!/usr/bin/env bash
set -euo pipefail
# Positive control only. No credentials or untrusted target input.
command -v curl >/dev/null
command -v jq >/dev/null
endpoint='http://firecrawl.guiosoft.info/v1/scrape'
response="$(curl --fail --silent --show-error --noproxy '*' --connect-timeout 5 --max-time 60 \
  -X POST "$endpoint" -H 'Content-Type: application/json' \
  -d '{"url":"https://example.com/","formats":["markdown","html"],"onlyMainContent":true}')"
printf '%s\n' "$response" | jq -e '
  select(.success == true and
    (.data.markdown | type == "string" and length > 0) and
    (.data.html | type == "string" and length > 0)) |
  {success, markdown_length:(.data.markdown|length), html_length:(.data.html|length)}
'
echo 'PASS: LAN API positive control (not an SSRF qualification)'
