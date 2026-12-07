#!/usr/bin/env python3
"""Tiny fake of the Cloudflare API v4 — only the calls vps-proxy makes.

Run: python3 cf-mock.py <port> <zone-name>
Token: "testtoken". POST /__status {"status": "active"} switches the zone status.
GET /__records returns every stored record (for test assertions).
"""
import json
import sys
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

PORT = int(sys.argv[1])
ZONE = {"id": "zone123", "name": sys.argv[2], "status": "pending",
        "name_servers": ["anna.ns.cloudflare.com", "bob.ns.cloudflare.com"]}
RECORDS = {}
SETTINGS = {"ssl": "flexible"}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, code, body):
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def ok(self, result):
        self.reply(200, {"success": True, "errors": [], "result": result})

    def fail(self, code, msg):
        self.reply(code, {"success": False, "errors": [{"code": code, "message": msg}], "result": None})

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return json.loads(self.rfile.read(n) or b"{}")

    def route(self, method):
        url = urlparse(self.path)
        path, q = url.path, {k: v[0] for k, v in parse_qs(url.query).items()}
        if path == "/__status" and method == "POST":
            ZONE["status"] = self.body()["status"]
            return self.ok(ZONE)
        if path == "/__records":
            return self.ok(list(RECORDS.values()))
        if path == "/__settings":
            return self.ok(SETTINGS)
        if self.headers.get("Authorization") != "Bearer testtoken":
            return self.fail(403, "Invalid access token")
        base = "/client/v4"
        if not path.startswith(base):
            return self.fail(404, "not found")
        path = path[len(base):]
        zp = f"/zones/{ZONE['id']}"
        if path == "/zones" and method == "GET":
            return self.ok([ZONE] if q.get("name") == ZONE["name"] else [])
        if path == zp and method == "GET":
            return self.ok(ZONE)
        if path == zp + "/dns_records" and method == "GET":
            return self.ok([r for r in RECORDS.values()
                            if r["type"] == q.get("type", r["type"]) and r["name"] == q.get("name", r["name"])])
        if path == zp + "/dns_records" and method == "POST":
            r = self.body()
            r["id"] = uuid.uuid4().hex
            RECORDS[r["id"]] = r
            return self.ok(r)
        if path.startswith(zp + "/settings/") and method == "GET":
            return self.ok({"value": SETTINGS.get(path.rsplit("/", 1)[1])})
        if path.startswith(zp + "/settings/") and method == "PATCH":
            SETTINGS[path.rsplit("/", 1)[1]] = self.body()["value"]
            return self.ok({"value": SETTINGS[path.rsplit("/", 1)[1]]})
        if path.startswith(zp + "/dns_records/"):
            rid = path.rsplit("/", 1)[1]
            if rid not in RECORDS:
                return self.fail(404, "record not found")
            if method == "GET":
                return self.ok(RECORDS[rid])
            if method == "PUT":
                RECORDS[rid] = {**self.body(), "id": rid}
                return self.ok(RECORDS[rid])
            if method == "PATCH":
                RECORDS[rid].update(self.body())
                return self.ok(RECORDS[rid])
        return self.fail(404, f"no route {method} {path}")

    def do_GET(self):
        self.route("GET")

    def do_POST(self):
        self.route("POST")

    def do_PUT(self):
        self.route("PUT")

    def do_PATCH(self):
        self.route("PATCH")


ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
