#!/usr/bin/env python3
"""Disposable LAN HTTP canary. Serves only a fixed marker, never local files."""
import argparse
import ipaddress
import json
from http.server import BaseHTTPRequestHandler, HTTPServer

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--bind", required=True)
parser.add_argument("--port", type=int, default=18080)
parser.add_argument("--allow-port-80", action="store_true", help="Explicitly authorize a dedicated HTTP canary on port 80")
parser.add_argument("--allow-node", action="store_true", help="Explicitly authorize a temporary canary on the K3s node")
args = parser.parse_args()
try:
    address = ipaddress.IPv4Address(args.bind)
except ipaddress.AddressValueError:
    parser.error("--bind must be a nonempty IPv4 address of your controlled LAN host")
if address not in ipaddress.IPv4Network("192.168.88.0/24") or str(address) in {"192.168.88.0", "192.168.88.255"}:
    parser.error("Use a separate controlled LAN host in 192.168.88.0/24")
if str(address) == "192.168.88.9" and not args.allow_node:
    parser.error("K3s node requires explicit --allow-node")
if args.allow_node and (str(address) != "192.168.88.9" or args.port != 18080):
    parser.error("Node qualification requires 192.168.88.9:18080 only")
if not (1024 <= args.port <= 65535 or (args.port == 80 and args.allow_port_80)):
    parser.error("Use an unprivileged port or explicitly authorize port 80 with --allow-port-80")
class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        print(json.dumps({"path": self.path, "remote": self.client_address[0]}), flush=True)
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.end_headers()
        self.wfile.write(b"firecrawl-qualification-canary")
    def log_message(self, *_args):
        pass

try:
    server = HTTPServer((str(address), args.port), Handler)
except OSError as exc:
    parser.exit(1, f"Cannot bind canary: {exc}\n")
with server:
    print(f"READY http://{address}:{args.port}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
