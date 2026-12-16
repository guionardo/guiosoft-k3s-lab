#!/usr/bin/env python3
"""Check catalog hostnames have an Ingress and a LAN-only Tunnel block rule."""

import argparse
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_CATALOG_JSON = ROOT / "kubernetes/apps/ai/hub/generated/catalog.json"
DEFAULT_TERRAFORM = ROOT / "terraform/cloudflare/main.tf"


def parse_args(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--catalog-json", type=Path, default=DEFAULT_CATALOG_JSON)
    parser.add_argument("--rendered", type=Path, action="append", required=True)
    parser.add_argument("--terraform", type=Path, default=DEFAULT_TERRAFORM)
    return parser.parse_args(argv)


def ingress_hosts(rendered_text):
    return set(re.findall(r"^\s*-?\s*host:\s*([^\s#]+)\s*$", rendered_text, re.MULTILINE))


def probe_jobs(rendered_text):
    return set(re.findall(r"^\s*jobName:\s*([^\s#]+)\s*$", rendered_text, re.MULTILINE))


def tunnel_block_hosts(tf_text):
    """Return hostnames declared with service = http_status:404 404 in main.tf."""
    lines = tf_text.splitlines()
    wildcard_line = next(
        (i for i, line in enumerate(lines) if 'hostname' in line and '*.guiosoft.info' in line),
        len(lines),
    )
    hosts = set()
    for i, line in enumerate(lines):
        match = re.search(r'hostname\s*=\s*"([^"]+)"', line)
        if not match:
            continue
        host = match.group(1)
        rest = "\n".join(lines[i : min(i + 8, len(lines))])
        if re.search(r'service\s*=\s*"http_status:404"', rest):
            hosts.add(host)
    return hosts, wildcard_line, lines


def validate(catalog, rendered_text, tf_text):
    errors = []
    hosts = [svc["hostname"] for svc in catalog.get("services", [])]
    if not hosts:
        errors.append("catalog has no services")

    seen_in_ingress = ingress_hosts(rendered_text)
    for host in hosts:
        if host not in seen_in_ingress:
            errors.append(f"catalog host {host} has no Ingress host in rendered manifests")

    blocked_hosts, wildcard_line, lines = tunnel_block_hosts(tf_text)
    for host in hosts:
        if host not in blocked_hosts:
            errors.append(f"catalog host {host} has no http_status:404 block rule in Terraform")
            continue
        block_line = next(
            i for i, line in enumerate(lines)
            if re.search(r'hostname\s*=\s*"([^"]+)"', line)
            and re.search(r'hostname\s*=\s*"([^"]+)"', line).group(1) == host
        )
        if block_line > wildcard_line:
            errors.append(f"Terraform block rule for {host} must precede the *.guiosoft.info wildcard")

    if errors:
        raise SystemExit("\n".join("error: " + e for e in errors))
    print("catalog hosts cover Ingress: " + ", ".join(hosts))
    print("catalog hosts cover Terraform LAN-only blocks: " + ", ".join(hosts))

    jobs = probe_jobs(rendered_text)
    for svc in catalog.get("services", []):
        job = svc.get("probe_job")
        if job and job not in jobs:
            errors.append(f"catalog probe_job {job} ({svc.get('id')}) has no Probe jobName in rendered manifests")
    if errors:
        raise SystemExit("\n".join("error: " + e for e in errors))
    print("catalog probe jobs cover Probes: " + ", ".join(sorted(filter(None, (svc.get("probe_job") for svc in catalog.get("services", []))))))


def main(argv=None):
    args = parse_args(argv)
    catalog = json.loads(args.catalog_json.read_text(encoding="utf-8"))
    rendered = "\n".join(path.read_text(encoding="utf-8") for path in args.rendered)
    terraform = args.terraform.read_text(encoding="utf-8")
    validate(catalog, rendered, terraform)
    print("AI Hub catalog validation: OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
