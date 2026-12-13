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


    # ---------- weekly check-ins ----------

    def checkin(self, cid="0C0C0C0C-0000-4000-8000-000000000001", updated="2026-12-13T16:00:00.000Z", **body):
        base = {"fields": {"omron.weightKg": 88.2, "omron.fatPct": 29.4, "tape.waistCm": 101.0},
                "notRead": ["omron.visceral"], "armState": "relaxed", "note": "example"}
        base.update(body)
        return {"id": cid, "takenAt": "2026-12-13T16:00:00Z", "updatedAt": updated, "deletedAt": None, "body": base}

    def test_checkin_round_trip_lww_and_tombstone(self):
        token = self.pair()
        c = self.checkin()
        s, r = self.call("POST", "/api/sync", {"since": 0, "changes": [], "checkins": [c]}, token)
        self.assertEqual((s, r["applied"]), (200, 1))
        got = next(x for x in r["checkins"] if x["id"] == c["id"])
        self.assertEqual(got["body"]["fields"]["tape.waistCm"], 101.0)
        self.assertEqual(got["body"]["notRead"], ["omron.visceral"])
        cursor = r["cursor"]
        # Older loses, and nothing new comes back.
        s, r = self.call("POST", "/api/sync", {"since": cursor, "checkins": [self.checkin(updated="2026-12-13T15:00:00Z")]}, token)
        self.assertEqual((r["applied"], r["checkins"]), (0, []))
        # A newer delete wins and travels as a tombstone; the cursor moves past it.
        gone = dict(self.checkin(updated="2026-12-13T17:00:00Z"), deletedAt="2026-12-13T17:00:00Z")
        s, r = self.call("POST", "/api/sync", {"since": cursor, "checkins": [gone]}, token)
        self.assertEqual(r["applied"], 1)
        self.assertEqual(r["checkins"][0]["deletedAt"], "2026-12-13T17:00:00.000Z")
        self.assertGreater(r["cursor"], cursor)

    def test_entries_and_checkins_share_the_cursor(self):
        token = self.pair()
        _, r0 = self.call("POST", "/api/sync", {"since": 0}, token)
        e = {"id": "6F1C2B9E-0000-4000-8000-0000000000AA", "kg": 90.0,
             "date": "2026-12-13T15:00:00Z", "updatedAt": "2026-12-13T15:00:00Z"}
        c = self.checkin(cid="0C0C0C0C-0000-4000-8000-0000000000AA")
        _, r = self.call("POST", "/api/sync", {"since": r0["cursor"], "changes": [e], "checkins": [c]}, token)
        self.assertEqual(r["cursor"], r0["cursor"] + 2)
        self.assertEqual(len(r["changes"]) + len(r["checkins"]), 2)

    def test_old_client_without_checkins_key(self):
        token = self.pair()
        s, r = self.call("POST", "/api/sync", {"since": 0, "changes": []}, token)
        self.assertEqual(s, 200)
        self.assertIn("checkins", r)

    def test_rejects_bad_checkins(self):
        token = self.pair()
        for bad in (
            self.checkin(fields={"omron.weightKG": 88}),            # unknown key (typo)
            self.checkin(fields={"tape.waistCm": 5}),               # out of range
            self.checkin(fields={"tape.waistCm": "101"}),           # not a number
            self.checkin(fields={"tape.waistCm": True}),            # bool is not a number
            self.checkin(notRead=["tape.waistCm"]),                 # value and not read at once
            self.checkin(armState="tense"),
            self.checkin(note="x" * 501),
        ):
            self.assertEqual(self.call("POST", "/api/sync", {"checkins": [bad]}, token)[0], 400, bad["body"])

    def test_checkin_export_on_lan_view(self):
        db = server.connect()
        db.execute("BEGIN IMMEDIATE")
        server.upsert_checkin(db, server.validate_checkin(self.checkin(cid="0C0C0C0C-0000-4000-8000-0000000000EE")))
        db.execute("COMMIT")
        md = server.checkins_markdown(db, "America/Los_Angeles")
        self.assertIn("| 2026-12-13 | 08:00 | 88.2 kg | 29.4% | ~25.9 kg | — | — | not read | — |", md)
        self.assertIn("| 2026-12-13 | — | 101.0 | — | — | — | relaxed |", md)

    def test_import_checkins_from_vitals(self):
        from zoneinfo import ZoneInfo
        text = """
## Omron log

| Date | Time | Weight | BMI | Body fat | Fat mass | Muscle | Muscle mass | Visceral | RM |
|---|---|---|---|---|---|---|---|---|---|
| 2026-01-01 | 15:45 | 90.0 kg | 27.0 | 30.0% | ~27.0 kg | 32.0% | ~28.8 kg | 12 | 1,900 kcal |
| 2026-01-15 a | — | 89.0 kg | 26.8 | 29.0% | ~25.8 kg | 33.0% | ~29.4 kg | 11 | 1,880 kcal |
| 2026-01-15 b | — | 89.2 kg | 26.9 | 29.4% | ~26.2 kg | 32.8% | ~29.3 kg | 11 | ~1,885 kcal |
| **2026-01-15 mean** | **—** | **89.1 kg** | **26.9** | **29.2%** | **~26.0 kg** | **32.9%** | **~29.3 kg** | **11** | **~1,882 kcal** |
| 2026-01-28 | 10:13 | 88.5 kg | 26.7 | 29.0% | ~25.7 kg | 33.0% | ~29.2 kg | not read | ~1,870 kcal (?) |

## Targets

### Tape log

| Date | Neck | Waist (navel) | Hips | Biceps R | Biceps L |
|---|---|---|---|---|---|
| 2026-01-28 | 39.0 | 100.0 | 101.5 | 32.0 | 33.0 |

### What the first tape says
| 2026-02-01 | 1 | 2 | 3 | 4 | 5 |
"""
        rows = import_vitals.parse_checkins(text, ZoneInfo("America/Los_Angeles"))
        self.assertEqual(len(rows), 3)
        first, mean, last = rows
        self.assertEqual(first["takenAt"], "2026-01-01T23:45:00.000Z")
        self.assertEqual(mean["body"]["fields"]["omron.weightKg"], 89.1)      # the mean row, not a/b
        self.assertEqual(mean["body"]["fields"]["omron.restingKcal"], 1882)
        self.assertEqual(mean["takenAt"], "2026-01-15T16:00:00.000Z")         # no time -> 08:00
        self.assertEqual(last["body"]["notRead"], ["omron.visceral"])
        self.assertEqual(last["body"]["fields"]["tape.waistCm"], 100.0)       # tape merged into the Omron day
        self.assertEqual(last["body"]["fields"]["omron.restingKcal"], 1870)
        for r in rows:
            server.validate_checkin(r)
        self.assertEqual(rows, import_vitals.parse_checkins(text, ZoneInfo("America/Los_Angeles")))


if __name__ == "__main__":
    unittest.main(verbosity=2)
