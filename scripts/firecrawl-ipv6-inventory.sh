#!/usr/bin/env bash
set -euo pipefail
# Read-only: no sysctl changes, no destination connections.
for app in firecrawl-api playwright-service; do
  case "$app" in firecrawl-api) container=api;; *) container=playwright;; esac
  echo "=== $app ==="
  kubectl -n firecrawl exec "deployment/$app" -c "$container" -- node -e '
    const fs=require("fs"),os=require("os");
    console.log(JSON.stringify(os.networkInterfaces(),null,2));
    for(const p of ["/proc/net/if_inet6","/proc/net/ipv6_route","/proc/sys/net/ipv6/conf/all/disable_ipv6","/proc/sys/net/ipv6/conf/default/disable_ipv6"]){
      try { console.log(p+"\n"+fs.readFileSync(p,"utf8")); } catch(e){ console.log(p+": "+e.code); }
    }
  '
done
