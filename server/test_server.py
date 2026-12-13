"""End-to-end tests against a real server on a random port. Run: python3 test_server.py"""

import json
import os
import re
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from http.server import HTTPServer

tmp = tempfile.mkdtemp()
os.environ["WL_DB"] = os.path.join(tmp, "t.db")
os.environ["WL_TRUST_LOCAL"] = "0"

import import_vitals  # noqa: E402
import server  # noqa: E402

VITALS = """
## Weight log

| Date | Weight (kg) | Change |
|---|---|---|
| 2026-09-12 | 99.3 | — |
| 2026-09-12 | 98.1 | −1.2 |
| 2026-11-01 | 95.0 | Omron BF511 — different scale, see note |
| 2026-11-03 | 93.0 | −1.6 |

## Notes kept for posterity
| 2026-01-01 | 50.0 | must be ignored |
"""


class ServerTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        server.Handler.db = server.connect()
        cls.httpd = HTTPServer(("127.0.0.1", 0), server.Handler)
        cls.base = f"http://127.0.0.1:{cls.httpd.server_address[1]}"
        threading.Thread(target=cls.httpd.serve_forever, daemon=True).start()

    def call(self, method, path, body=None, token=None, headers=None):
        req = urllib.request.Request(self.base + path, method=method,
                                     data=json.dumps(body).encode() if body is not None else None)
        req.add_header("Content-Type", "application/json")
        if token:
            req.add_header("Authorization", f"Bearer {token}")
        for k, v in (headers or {}).items():
            req.add_header(k, v)
        try:
            with urllib.request.urlopen(req) as r:
                raw = r.read().decode()
                return r.status, (json.loads(raw) if r.headers["Content-Type"].startswith("application/json") else raw)
        except urllib.error.HTTPError as e:
            return e.code, e.read().decode()

    def pair(self):
        status, page = self.call("POST", "/pair", headers={"Tailscale-User-Login": "me@example.com"})
        self.assertEqual(status, 200)
        code = re.search(r'class="code">([A-Z0-9-]+)<', page).group(1)
        status, body = self.call("POST", "/api/pair/redeem", {"code": code.lower(), "name": "test phone"})
        self.assertEqual(status, 200)
        return body["token"]

    def test_ping_open(self):
        self.assertEqual(self.call("GET", "/api/ping")[0], 200)

    def test_page_needs_tailnet_identity(self):
        self.assertEqual(self.call("GET", "/")[0], 403)
        self.assertEqual(self.call("POST", "/pair")[0], 403)

    def test_cross_site_post_refused(self):
        h = {"Tailscale-User-Login": "me", "Origin": "https://evil.example"}
        self.assertEqual(self.call("POST", "/pair", headers=h)[0], 403)

    def test_owner_allowlist(self):
        server.OWNERS = {"me@example.com"}
        try:
            self.assertEqual(self.call("GET", "/", headers={"Tailscale-User-Login": "other@x"})[0], 403)
            self.assertEqual(self.call("GET", "/", headers={"Tailscale-User-Login": "Me@Example.com"})[0], 200)
        finally:
            server.OWNERS = set()

    def test_lan_view_is_read_only(self):
        server.LanHandler.db = server.connect()
        lan = HTTPServer(("127.0.0.1", 0), server.LanHandler)
        threading.Thread(target=lan.serve_forever, daemon=True).start()
        base, self.base = self.base, f"http://127.0.0.1:{lan.server_address[1]}"
        try:
            forged = {"Tailscale-User-Login": "me"}
            status, page = self.call("GET", "/", headers=forged)
            self.assertEqual(status, 200)
            self.assertIn("read-only", page)
            self.assertNotIn("Pair a device", page)
            self.assertEqual(self.call("POST", "/pair", headers=forged)[0], 403)
            self.assertEqual(self.call("POST", "/api/pair/redeem", {"code": "x"})[0], 403)
            self.assertEqual(self.call("GET", "/api/entries")[0], 404)
            for method in ("PUT", "PATCH", "DELETE"):
                self.assertEqual(self.call(method, "/api/sync", {})[0], 403, method)
        finally:
            self.base = base
            lan.shutdown()

    def test_code_single_use_and_wrong_code(self):
        status, page = self.call("POST", "/pair", headers={"Tailscale-User-Login": "me"})
        code = re.search(r'class="code">([A-Z0-9-]+)<', page).group(1)
        self.assertEqual(self.call("POST", "/api/pair/redeem", {"code": "AAAA-AAAA"})[0], 403)
        self.assertEqual(self.call("POST", "/api/pair/redeem", {"code": code})[0], 200)
        self.assertEqual(self.call("POST", "/api/pair/redeem", {"code": code})[0], 403)

    def test_sync_requires_token(self):
        self.assertEqual(self.call("POST", "/api/sync", {"since": 0})[0], 401)
        self.assertEqual(self.call("POST", "/api/sync", {"since": 0}, token="nope")[0], 401)

    def test_sync_last_write_wins_and_tombstones(self):
        token = self.pair()
        eid = "6F1C2B9E-0000-4000-8000-000000000001"
        e = {"id": eid, "kg": 91.7, "date": "2026-12-12T15:00:00Z", "updatedAt": "2026-12-12T15:00:00.000Z"}
        s, r = self.call("POST", "/api/sync", {"since": 0, "changes": [e]}, token)
        self.assertEqual((s, r["applied"]), (200, 1))
        cursor = r["cursor"]
        # An older edit loses.
        old = dict(e, kg=80.0, updatedAt="2026-12-12T14:00:00Z")
        s, r = self.call("POST", "/api/sync", {"since": cursor, "changes": [old]}, token)
        self.assertEqual(r["applied"], 0)
        self.assertEqual(r["changes"], [])
        # A newer delete wins and comes back to other devices as a tombstone.
        gone = dict(e, updatedAt="2026-12-12T16:00:00+00:00", deletedAt="2026-12-12T16:00:00Z")
        s, r = self.call("POST", "/api/sync", {"since": cursor, "changes": [gone]}, token)
        self.assertEqual(r["applied"], 1)
        self.assertEqual(r["changes"][0]["deletedAt"], "2026-12-12T16:00:00.000Z")
        _, live = self.call("GET", "/api/entries", token=token)
        self.assertNotIn(eid, [x["id"] for x in live["entries"]])

    def test_rejects_bad_entries(self):
        token = self.pair()
        bad = {"id": "not-a-uuid", "kg": 90, "date": "2026-12-12T15:00:00Z", "updatedAt": "2026-12-12T15:00:00Z"}
        self.assertEqual(self.call("POST", "/api/sync", {"changes": [bad]}, token)[0], 400)
        naive = dict(bad, id="6F1C2B9E-0000-4000-8000-000000000009", date="2026-12-12T15:00:00")
        self.assertEqual(self.call("POST", "/api/sync", {"changes": [naive]}, token)[0], 400)

    def test_import_skips_omron_and_is_idempotent(self):
        from zoneinfo import ZoneInfo
        rows = import_vitals.parse(VITALS, ZoneInfo("America/Los_Angeles"))
        self.assertEqual([r["kg"] for r in rows], [99.3, 98.1, 93.0])
        self.assertEqual(rows[0]["date"], "2026-09-12T15:00:00.000Z")  # 08:00 PDT
        self.assertEqual(rows[1]["date"], "2026-09-12T15:01:00.000Z")
        self.assertEqual(rows, import_vitals.parse(VITALS, ZoneInfo("America/Los_Angeles")))


if __name__ == "__main__":
    unittest.main(verbosity=2)
