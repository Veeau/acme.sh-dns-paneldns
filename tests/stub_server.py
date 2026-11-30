#!/usr/bin/env python3
"""In-memory stand-in for the PanelDNS v1 API endpoints dns_paneldns.sh uses.

Follows PanelDNS 3.152.0, and DUP-RECORD-02 for the duplicate refusal:
  GET    /api/v1/zones?name=<zone>          exact, case-insensitive match; no trailing dot
  GET    /api/v1/zones/{id}/records         per_page 1-500 (default 200), page; data + meta
  POST   /api/v1/zones/{id}/records         name/type/content/ttl, ttl 60-86400 else 422;
                                            duplicate name+type+content is 422 with
                                            "reason":"duplicate_record" and "record_id";
                                            201 on success
  DELETE /api/v1/zones/{id}/records/{rid}   200 {"ok":true,"data":null}; 404 if unknown

Test-only control endpoints (no auth):
  GET  /_state      all records
  GET  /_log        every API request line seen
  POST /_reset      {"zones": ["example.com", ...]} -> clears records and log
  POST /_seed       {"zone": "example.com", "records": [{"name","type","content"}, ...]}
  POST /_config     {"queue_writes": true} -> record writes answer 202 (approval workflow)
                    {"lose_next_create": true} -> the next create is stored, then the
                        connection is closed with no response (a lost response)
                    {"legacy_duplicate": true} -> a duplicate is 422 without reason/record_id
                        (PanelDNS before DUP-RECORD-02)
                    {"refuse_create": {"error": "...", "reason": "..."}} -> every create is
                        422 with that body ("reason" optional)
  POST /_shutdown   stops the server (portable cleanup; kill does not reach it on Windows)

Usage: stub_server.py <port-file>   (binds 127.0.0.1 on a free port and writes it to <port-file>)
"""

import json
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

TOKEN = "1|pdns_test"

CONFIG_DEFAULTS = {"queue_writes": False, "lose_next_create": False, "legacy_duplicate": False, "refuse_create": None}
STATE = {"zones": {}, "records": {}, "next_id": 1000, "log": [], **CONFIG_DEFAULTS}
LOCK = threading.Lock()


def reset(zones):
    STATE["zones"] = {name: i + 1 for i, name in enumerate(zones)}
    STATE["records"] = {}
    STATE["next_id"] = 1000
    STATE["log"] = []
    STATE.update(CONFIG_DEFAULTS)


def add_record(zone_id, name, rtype, content, ttl=3600):
    STATE["next_id"] += 1
    rid = STATE["next_id"]
    STATE["records"][rid] = {
        "id": rid,
        "zone_id": zone_id,
        "remote_id": None,
        "name": name,
        "type": rtype,
        "content": content,
        "ttl": ttl,
        "priority": None,
        "is_protected": False,
        "read_only": False,
        "read_only_reason": None,
        "created_at": "2026-11-30T00:00:00.000000Z",
        "updated_at": "2026-11-30T00:00:00.000000Z",
    }
    return STATE["records"][rid]


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send(self, code, body):
        raw = json.dumps(body, separators=(",", ":")).replace("/", "\\/").encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def fail(self, code, msg):
        self.send(code, {"ok": False, "error": msg, "code": code})

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(n) if n else b""

    def do_GET(self):
        self.route("GET")

    def do_POST(self):
        self.route("POST")

    def do_DELETE(self):
        self.route("DELETE")

    def route(self, method):
        url = urlsplit(self.path)
        parts = [p for p in url.path.split("/") if p]
        query = {k: v[-1] for k, v in parse_qs(url.query).items()}
        raw = self.body()

        with LOCK:
            if parts and parts[0].startswith("_"):
                return self.control(method, parts[0], raw)

            STATE["log"].append(f"{method} {self.path}")
            if self.headers.get("Authorization") != "Bearer " + TOKEN:
                return self.fail(401, "Unauthenticated.")
            if parts[:3] != ["api", "v1", "zones"]:
                return self.fail(404, "Not found.")

            if len(parts) == 3 and method == "GET":
                name = query.get("name", "").strip().lower()
                data = [{"id": STATE["zones"][name], "name": name, "status": "active", "kind": "primary",
                         "masters": None, "nameservers": ["ns1.paneldns.com"], "tags": []}] if name in STATE["zones"] else []
                return self.send(200, {"ok": True, "data": data, "meta": {"page": 1, "per_page": 50, "total": len(data)}})

            if len(parts) < 5 or parts[4] != "records":
                return self.fail(404, "Not found.")
            try:
                zone_id = int(parts[3])
            except ValueError:
                return self.fail(404, "Not found.")
            if zone_id not in STATE["zones"].values():
                return self.fail(404, "Not found.")

            if len(parts) == 5 and method == "GET":
                return self.list_records(zone_id, query)
            if len(parts) == 5 and method == "POST":
                return self.create_record(zone_id, raw)
            if len(parts) == 6 and method == "DELETE":
                return self.delete_record(zone_id, parts[5])
            return self.fail(405, "Method not allowed.")

    def list_records(self, zone_id, query):
        try:
            per_page = int(query.get("per_page", 200))
        except ValueError:
            per_page = 200
        per_page = min(500, max(1, per_page))
        try:
            page = max(1, int(query.get("page", 1)))
        except ValueError:
            page = 1
        rows = sorted((r for r in STATE["records"].values() if r["zone_id"] == zone_id),
                      key=lambda r: (r["type"], r["name"], r["id"]))
        start = (page - 1) * per_page
        return self.send(200, {"ok": True, "data": rows[start:start + per_page],
                               "meta": {"page": page, "per_page": per_page, "total": len(rows)}})

    def create_record(self, zone_id, raw):
        try:
            data = json.loads(raw or b"{}")
        except ValueError:
            return self.fail(422, "Invalid JSON.")
        for field in ("name", "type", "content"):
            if not isinstance(data.get(field), str) or not data[field]:
                return self.fail(422, f"The {field} field is required.")
        ttl = data.get("ttl")
        if not isinstance(ttl, int) or isinstance(ttl, bool) or not 60 <= ttl <= 86400:
            return self.fail(422, "The ttl field must be between 60 and 86400.")
        if data["name"].endswith("."):
            return self.fail(422, "Record name must be relative to the zone.")
        if STATE["refuse_create"]:
            return self.send(422, {"ok": False, "code": 422, **STATE["refuse_create"]})
        for r in STATE["records"].values():
            if (r["zone_id"], r["name"], r["type"], r["content"]) == (zone_id, data["name"], data["type"], data["content"]):
                msg = ("This zone already has the record %s %s %s. A zone holds each record once: "
                       "edit the existing record to change its TTL." % (data["name"], data["type"], data["content"]))
                if STATE["legacy_duplicate"]:
                    return self.fail(422, msg)
                return self.send(422, {"ok": False, "error": msg, "code": 422,
                                       "reason": "duplicate_record", "record_id": r["id"]})
        if STATE["queue_writes"]:
            return self.send(202, {"ok": True, "data": {"pending_change_id": 7, "action": "create", "status": "pending"},
                                   "message": "Submitted for approval."})
        rec = add_record(zone_id, data["name"], data["type"], data["content"], ttl)
        if STATE["lose_next_create"]:
            # Stored, but the client never hears back: no status line, connection closed.
            STATE["lose_next_create"] = False
            self.close_connection = True
            return None
        return self.send(201, {"ok": True, "data": rec})

    def delete_record(self, zone_id, rid):
        try:
            rid = int(rid)
        except ValueError:
            return self.fail(404, "Not found.")
        rec = STATE["records"].get(rid)
        if rec is None or rec["zone_id"] != zone_id:
            return self.fail(404, "Not found.")
        if STATE["queue_writes"]:
            return self.send(202, {"ok": True, "data": {"pending_change_id": 8, "action": "delete", "status": "pending"}})
        del STATE["records"][rid]
        return self.send(200, {"ok": True, "data": None})

    def control(self, method, name, raw):
        payload = json.loads(raw) if raw else {}
        if name == "_state":
            return self.send(200, {"records": sorted(STATE["records"].values(), key=lambda r: r["id"]),
                                   "zones": STATE["zones"]})
        if name == "_log":
            return self.send(200, {"log": STATE["log"]})
        if name == "_reset" and method == "POST":
            reset(payload.get("zones", []))
            return self.send(200, {"ok": True})
        if name == "_seed" and method == "POST":
            zid = STATE["zones"][payload["zone"]]
            for r in payload["records"]:
                add_record(zid, r["name"], r["type"], r["content"])
            return self.send(200, {"ok": True})
        if name == "_shutdown" and method == "POST":
            self.send(200, {"ok": True})
            threading.Thread(target=self.server.shutdown, daemon=True).start()
            return None
        if name == "_config" and method == "POST":
            for key in CONFIG_DEFAULTS:
                if key in payload:
                    STATE[key] = payload[key]
            return self.send(200, {"ok": True})
        return self.fail(404, "Not found.")


def main():
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    with open(sys.argv[1], "w") as f:
        f.write(str(server.server_address[1]))
    server.serve_forever()


if __name__ == "__main__":
    main()
