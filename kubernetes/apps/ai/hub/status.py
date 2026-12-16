#!/usr/bin/env python3
"""Sidecar: query Prometheus blackbox probes and publish status.json."""

import json
import os
import time
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

CATALOG_JSON = Path(os.environ.get("CATALOG_JSON", "/site/catalog.json"))
PROMETHEUS_URL = os.environ.get(
    "PROMETHEUS_URL", "http://kube-prometheus-stack-prometheus.monitoring.svc.cluster.local:9090"
)
OUTPUT = Path(os.environ.get("OUTPUT", "/var/run/ai-hub/status.json"))
INTERVAL = float(os.environ.get("INTERVAL", "60"))
TIMEOUT = float(os.environ.get("QUERY_TIMEOUT", "5"))


def probe_status(payload):
    """Map a Prometheus query response for probe_success to up/down/unknown."""
    if not isinstance(payload, dict) or payload.get("status") != "success":
        return "unknown"
    results = payload.get("data", {}).get("result", [])
    if not results:
        return "unknown"
    values = set()
    for result in results:
        value = result.get("value", [])
        if len(value) == 2:
            values.add(value[1])
    if "0" in values:
        return "down"
    if "1" in values:
        return "up"
    return "unknown"


def query_probe(base_url, job, timeout=TIMEOUT):
    query = 'probe_success{job="%s"}' % job
    url = base_url.rstrip("/") + "/api/v1/query?" + urllib.parse.urlencode({"query": query})
    with urllib.request.urlopen(url, timeout=timeout) as response:
        payload = json.load(response)
    return probe_status(payload)


def build_status(catalog, query):
    services = {}
    for service in catalog.get("services", []):
        service_id = service["id"]
        job = service.get("probe_job")
        if not job:
            services[service_id] = {"status": "unknown", "probe_job": None}
            continue
        try:
            status = query(job)
        except Exception:  # Prometheus down/timeout/unreachable: portal still serves.
            status = "unknown"
        services[service_id] = {"status": status, "probe_job": job}
    return {
        "generated_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "services": services,
    }


def write_status(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    os.replace(tmp, path)


def main():
    print("ai-hub status sidecar: starting", flush=True)
    while True:
        try:
            catalog = json.loads(CATALOG_JSON.read_text(encoding="utf-8"))
            status = build_status(catalog, lambda job: query_probe(PROMETHEUS_URL, job))
            write_status(OUTPUT, status)
            summary = ", ".join(f"{k}={v['status']}" for k, v in status["services"].items())
            print(f"ai-hub status sidecar: wrote {OUTPUT}: {summary}", flush=True)
        except Exception as exc:
            print(f"ai-hub status sidecar: failed to refresh: {exc}", flush=True)
        time.sleep(INTERVAL)


if __name__ == "__main__":
    main()
