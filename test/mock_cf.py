"""A stand-in for the few Cloudflare API calls tunnel/entrypoint.sh makes.

Holds a zone's DNS records in memory (seeded from MOCK_RECORDS, a JSON
list) and answers like Cloudflare does, including its rule that a CNAME
can't share a name with any other record. GET /__state returns the
records and every call made, for the test to check.
"""
import json
import os
import sys
import uuid
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, urlparse

records = json.loads(os.environ.get("MOCK_RECORDS", "[]"))
tunnels = json.loads(os.environ.get("MOCK_TUNNELS", "[]"))
calls = []


def conflict(name, rtype, skip_id=None):
    others = [r for r in records if r["name"] == name and r["id"] != skip_id]
    if rtype == "CNAME":
        return bool(others)
    return any(r["type"] == "CNAME" for r in others)


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def reply(self, body, code=200):
        if getattr(self, "drop", False):
            return  # the write happened; the answer never comes (MOCK_FAIL ... drop)
        if getattr(self, "edge504", False):
            # The write happened; the edge answers with its own HTML page (MOCK_FAIL ... html504).
            b = b"<html><body>504 Gateway Time-out</body></html>"
            self.send_response(504)
            self.send_header("Content-Type", "text/html")
            self.send_header("Content-Length", str(len(b)))
            self.end_headers()
            self.wfile.write(b)
            return
        b = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def ok(self, result):
        self.reply({"success": True, "errors": [], "result": result})

    def fail(self, msg, code=400):
        self.reply({"success": False, "errors": [{"code": 81053, "message": msg}], "result": None}, code)

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return json.loads(self.rfile.read(n) or b"{}")

    def handle_any(self, method):
        u = urlparse(self.path)
        parts = u.path.strip("/").split("/")
        q = parse_qs(u.query)
        data = self.body() if method in ("POST", "PUT", "PATCH") else None
        if u.path == "/__state":
            return self.reply({"records": records, "tunnels": tunnels, "calls": calls})
        calls.append({"method": method, "path": u.path, "data": data})
        if self.headers.get("Authorization") != "Bearer test-token":
            return self.fail("bad token", 403)
        # MOCK_FAIL="METHOD path-substring [raw|drop|html504|bs]": that call fails,
        # with Cloudflare's error JSON, or (raw) a body that isn't JSON and
        # holds the run token, to prove it never reaches a log, or (drop) it
        # is carried out but never answered, or (html504) carried out and
        # answered with the edge's HTML 504 page, or (bs) its error text has
        # backslashes and a newline in it.
        spec = os.environ.get("MOCK_FAIL", "").split()
        if len(spec) >= 2 and method == spec[0] and spec[1] in u.path:
            if spec[2:3] == ["raw"]:
                b = b"<html>upstream error run-token</html>"
                self.send_response(502)
                self.send_header("Content-Length", str(len(b)))
                self.end_headers()
                self.wfile.write(b)
                return
            if spec[2:3] == ["drop"]:
                self.drop = True
            elif spec[2:3] == ["html504"]:
                self.edge504 = True
            elif spec[2:3] == ["bs"]:
                # Backslashes and a newline in Cloudflare's text (AC-64).
                return self.fail("mock failure: line1\nline2 C:\\temp\\c", 500)
            else:
                return self.fail("mock failure for " + u.path, 500)
        # /zones/{zone}: the zone's name (MOCK_ZONE_NAME, default
        # authortools.net), or Cloudflare's 403 "Authentication error"
        # (MOCK_ZONE=forbidden) or "invalid zone id" (MOCK_ZONE=missing).
        if parts[:1] == ["zones"] and len(parts) == 2 and method == "GET":
            how = os.environ.get("MOCK_ZONE", "")
            if how == "forbidden":
                return self.reply({"success": False, "errors": [{"code": 10000, "message": "Authentication error"}], "result": None}, 403)
            if how == "missing":
                return self.reply({"success": False, "errors": [{"code": 7003, "message": "Could not route to /zones/x, perhaps your object identifier is invalid?"}], "result": None}, 400)
            return self.ok({"id": parts[1], "name": os.environ.get("MOCK_ZONE_NAME", "authortools.net")})
        # /accounts/{acct}/cfd_tunnel[...]
        if parts[:1] == ["accounts"] and parts[2:3] == ["cfd_tunnel"]:
            if len(parts) == 3 and method == "GET":
                name = q.get("name", [""])[0]
                return self.ok([t for t in tunnels if t["name"] == name])
            if len(parts) == 3 and method == "POST":
                t = {"id": "tun-" + uuid.uuid4().hex[:8], "name": data["name"]}
                tunnels.append(t)
                return self.ok(t)
            if len(parts) == 5 and parts[4] == "token":
                if os.environ.get("MOCK_TOKEN") == "object":
                    return self.ok({"token": "run-token"})
                return self.ok("run-token")
            if len(parts) == 5 and parts[4] == "configurations":
                t = next((t for t in tunnels if t["id"] == parts[3]), None)
                if t is None:
                    return self.fail("tunnel not found", 404)
                if method == "GET":
                    ingress = t.get("ingress")
                    return self.ok({"tunnel_id": t["id"], "config": {"ingress": ingress} if ingress is not None else None})
                if method == "PUT":
                    t["ingress"] = data["config"]["ingress"]
                    return self.ok({})
        # /zones/{zone}/dns_records[/{id}]
        if parts[:1] == ["zones"] and parts[2:3] == ["dns_records"]:
            if len(parts) == 3 and method == "GET":
                name = q.get("name", [""])[0]
                return self.ok([r for r in records if r["name"] == name])
            if len(parts) == 3 and method == "POST":
                if conflict(data["name"], data["type"]):
                    return self.fail("A CNAME record cannot exist on the same name as any other record type.")
                r = dict(data, id="rec-" + uuid.uuid4().hex[:8])
                records.append(r)
                return self.ok(r)
            if len(parts) == 4:
                rid = parts[3]
                r = next((r for r in records if r["id"] == rid), None)
                if r is None:
                    return self.fail("not found", 404)
                if method == "DELETE":
                    records.remove(r)
                    return self.ok({"id": rid})
                if method == "PUT":
                    if conflict(data["name"], data["type"], skip_id=rid):
                        return self.fail("A CNAME record cannot exist on the same name as any other record type.")
                    r.clear()
                    r.update(data, id=rid)
                    return self.ok(r)
        if parts[:1] == ["zones"] and parts[2:3] == ["settings"]:
            return self.ok({"value": "on"})
        self.fail("unhandled " + method + " " + u.path, 404)

    def do_GET(self):
        self.handle_any("GET")

    def do_POST(self):
        self.handle_any("POST")

    def do_PUT(self):
        self.handle_any("PUT")

    def do_PATCH(self):
        self.handle_any("PATCH")

    def do_DELETE(self):
        self.handle_any("DELETE")


if __name__ == "__main__":
    # mock_cf.py PORT [PORT_FILE]. With port 0 the kernel picks a free one;
    # the port it picked goes to PORT_FILE once the socket is bound, written
    # whole (a rename), so the harness reads a complete number. A guessed
    # port could already be taken on the CI runner (WR-33).
    server = HTTPServer(("127.0.0.1", int(sys.argv[1])), H)
    if len(sys.argv) > 2:
        with open(sys.argv[2] + ".tmp", "w") as fh:
            fh.write(str(server.server_address[1]))
        os.replace(sys.argv[2] + ".tmp", sys.argv[2])
    server.serve_forever()
