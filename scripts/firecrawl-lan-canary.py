#!/usr/bin/env python3
"""Disposable LAN HTTP canary. Serves only a fixed marker, never local files."""
import argparse
import ipaddress
import json
from http.server import BaseHTTPRequestHandler, HTTPServer

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--bind", required=True)
parser.add_argument("--port", type=int, default=18080)
args = parser.parse_args()
address = ipaddress.IPv4Address(args.bind)
if address not in ipaddress.IPv4Network("192.168.88.0/24") or address == ipaddress.IPv4Address("192.168.88.9"):
    parser.error("Use a separate controlled LAN host in 192.168.88.0/24")
if not 1024 <= args.port <= 65535:
    parser.error("Use an unprivileged port")
class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        print(json.dumps({"path": self.path, "remote": self.client_address[0]}), flush=True)
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.end_headers()
        self.wfile.write(b"firecrawl-qualification-canary")
    def log_message(self, *_args):
        pass

with HTTPServer((str(address), args.port), Handler) as server:
    print(f"READY http://{address}:{args.port}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
