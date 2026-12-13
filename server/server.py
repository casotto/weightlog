"""Weight Log sync server. Stdlib only, one SQLite file.

The phone pairs once with a one-time code, then syncs with a bearer token.
Sync is per entry: the newest `updatedAt` wins, and a delete is a tombstone
(`deletedAt` set), so a removal travels like any other edit. Every write gets
a server sequence number; a device asks for "everything after the last number
I saw", so pulls are incremental and a lost response is harmless.

Trust boundary: the tailnet. In the container the port is published on the
host's 127.0.0.1 only and `tailscale serve` is the one way in. `tailscale serve`
adds a `Tailscale-User-Login` header to tailnet requests; the pairing page
requires it, so only your tailnet identity can mint a code.
"""

from __future__ import annotations

import hashlib
import html
import json
import os
import re
import secrets
import sqlite3
import threading
import time
import uuid
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, HTTPServer

PORT = int(os.environ.get("WL_PORT", "8530"))
BIND = os.environ.get("WL_BIND", "127.0.0.1")
DB_PATH = os.environ.get("WL_DB", "weightlog.db")
# Comma-separated Host header allowlist (blocks DNS rebinding). Empty = allow any.
HOSTS = {h.strip() for h in os.environ.get("WL_HOSTS", "").split(",") if h.strip()}
# Local dev and tests have no tailscale in front; this lets them mint codes.
TRUST_NO_TAILSCALE = os.environ.get("WL_TRUST_LOCAL") == "1"
# Tailnet logins allowed to use the page and mint codes. Other containers on the
# docker bridge can reach the port and forge the header, so an exact match narrows
# who can pair even then. Empty = any tailnet login.
OWNERS = {o.strip().lower() for o in os.environ.get("WL_OWNER", "").split(",") if o.strip()}

# Optional read-only LAN view on a second port: the entry list, nothing else. It never
# trusts the Tailscale header, so a LAN client cannot pair, revoke or call the API.
LAN_PORT = int(os.environ.get("WL_LAN_PORT", "0"))
LOCAL_TZ = os.environ.get("TZ", "America/Los_Angeles")

PAIR_TTL_S = 300
PAIR_MAX_TRIES = 5
MAX_BODY = 1 << 20
KG_MIN, KG_MAX = 20.0, 400.0

# Weekly check-in fields the server accepts, with their allowed ranges. Unknown keys
# are refused, so a typo on a client can never add a stray series to the record.
CHECKIN_FIELDS: dict[str, tuple[float, float]] = {
    "omron.weightKg": (20, 400),
    "omron.fatPct": (1, 80),
    "omron.musclePct": (5, 80),
    "omron.visceral": (1, 30),
    "omron.restingKcal": (500, 5000),
    "tape.neckCm": (10, 250),
    "tape.waistCm": (10, 250),
    "tape.hipsCm": (10, 250),
    "tape.bicepsRCm": (10, 250),
    "tape.bicepsLCm": (10, 250),
}
ARM_STATES = {"relaxed", "flexed"}
NOTE_MAX = 500

_lock = threading.Lock()

SCHEMA = """
CREATE TABLE IF NOT EXISTS entries (
    id TEXT PRIMARY KEY,
    kg REAL NOT NULL,
    date TEXT NOT NULL,          -- ISO 8601 UTC, ms precision
    updated_at TEXT NOT NULL,    -- ISO 8601 UTC, ms precision; newest wins
    deleted_at TEXT,             -- tombstone
    source TEXT NOT NULL,        -- 'app' or an import tag such as 'vitals'
    seq INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS entries_seq ON entries(seq);
CREATE TABLE IF NOT EXISTS checkins (
    id TEXT PRIMARY KEY,
    taken_at TEXT NOT NULL,      -- ISO 8601 UTC, ms precision
    updated_at TEXT NOT NULL,    -- newest wins, for the whole check-in
    deleted_at TEXT,             -- tombstone
    source TEXT NOT NULL,        -- 'app' or 'vitals'
    seq INTEGER NOT NULL,        -- shares the counter with entries
    body TEXT NOT NULL           -- JSON: {"fields": {key: number}, "notRead": [key], "armState", "note"}
);
CREATE INDEX IF NOT EXISTS checkins_seq ON checkins(seq);
CREATE TABLE IF NOT EXISTS devices (
    token_hash TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    created_at TEXT NOT NULL,
    last_seen TEXT
);
CREATE TABLE IF NOT EXISTS pair_codes (
    code_hash TEXT PRIMARY KEY,
    expires_at REAL NOT NULL,
    tries INTEGER NOT NULL DEFAULT 0
);
"""


# ---------- storage ----------

def connect(path: str = DB_PATH) -> sqlite3.Connection:
    db = sqlite3.connect(path, check_same_thread=False, isolation_level=None)
    db.row_factory = sqlite3.Row
    db.execute("PRAGMA journal_mode=WAL")
    db.executescript(SCHEMA)
    return db


def now_iso() -> str:
    return iso(datetime.now(timezone.utc))


def iso(dt: datetime) -> str:
    return dt.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.") + f"{dt.microsecond // 1000:03d}Z"


def parse_iso(value: str) -> str:
    """Normalize any ISO 8601 timestamp to UTC with ms, so strings compare in time order."""
    dt = datetime.fromisoformat(value.replace("Z", "+00:00"))
    if dt.tzinfo is None:
        raise ValueError(f"timestamp without a time zone: {value}")
    return iso(dt)


def sha(text: str) -> str:
    return hashlib.sha256(text.encode()).hexdigest()


def max_seq(db: sqlite3.Connection) -> int:
    return db.execute(
        "SELECT MAX((SELECT COALESCE(MAX(seq), 0) FROM entries), (SELECT COALESCE(MAX(seq), 0) FROM checkins))"
    ).fetchone()[0]


def next_seq(db: sqlite3.Connection) -> int:
    return max_seq(db) + 1


def upsert(db: sqlite3.Connection, e: dict, source: str = "app") -> bool:
    """Apply one entry if it is newer than what the server holds. Returns True if written."""
    row = db.execute("SELECT updated_at FROM entries WHERE id = ?", (e["id"],)).fetchone()
    if row and row["updated_at"] >= e["updatedAt"]:
        return False
    db.execute(
        """INSERT INTO entries (id, kg, date, updated_at, deleted_at, source, seq)
           VALUES (?, ?, ?, ?, ?, ?, ?)
           ON CONFLICT(id) DO UPDATE SET kg=excluded.kg, date=excluded.date,
             updated_at=excluded.updated_at, deleted_at=excluded.deleted_at, seq=excluded.seq""",
        (e["id"], e["kg"], e["date"], e["updatedAt"], e.get("deletedAt"), source, next_seq(db)),
    )
    return True


def validate_entry(raw: dict) -> dict:
    entry_id = str(uuid.UUID(str(raw["id"]))).upper()  # Swift's UUID.uuidString is upper case
    kg = float(raw["kg"])
    if not KG_MIN <= kg <= KG_MAX:
        raise ValueError(f"kg out of range: {kg}")
    deleted = raw.get("deletedAt")
    return {
        "id": entry_id,
        "kg": round(kg, 2),
        "date": parse_iso(raw["date"]),
        "updatedAt": parse_iso(raw["updatedAt"]),
        "deletedAt": parse_iso(deleted) if deleted else None,
    }


def upsert_checkin(db: sqlite3.Connection, c: dict, source: str = "app") -> bool:
    """Apply one check-in if it is newer than the server's copy. Returns True if written."""
    row = db.execute("SELECT updated_at FROM checkins WHERE id = ?", (c["id"],)).fetchone()
    if row and row["updated_at"] >= c["updatedAt"]:
        return False
    db.execute(
        """INSERT INTO checkins (id, taken_at, updated_at, deleted_at, source, seq, body)
           VALUES (?, ?, ?, ?, ?, ?, ?)
           ON CONFLICT(id) DO UPDATE SET taken_at=excluded.taken_at, updated_at=excluded.updated_at,
             deleted_at=excluded.deleted_at, seq=excluded.seq, body=excluded.body""",
        (c["id"], c["takenAt"], c["updatedAt"], c.get("deletedAt"), source, next_seq(db),
         json.dumps(c["body"], sort_keys=True)),
    )
    return True


def validate_checkin(raw: dict) -> dict:
    checkin_id = str(uuid.UUID(str(raw["id"]))).upper()
    body = raw.get("body") or {}
    if not isinstance(body, dict):
        raise ValueError("body must be an object")
    fields = body.get("fields") or {}
    if not isinstance(fields, dict):
        raise ValueError("fields must be an object")
    clean: dict[str, float] = {}
    for key, value in fields.items():
        if key not in CHECKIN_FIELDS:
            raise ValueError(f"unknown field: {key}")
        if isinstance(value, bool) or not isinstance(value, (int, float)):
            raise ValueError(f"{key} must be a number")
        low, high = CHECKIN_FIELDS[key]
        if not low <= float(value) <= high:
            raise ValueError(f"{key} out of range: {value}")
        clean[key] = round(float(value), 2)
    not_read = body.get("notRead") or []
    if not isinstance(not_read, list) or any(k not in CHECKIN_FIELDS or k in clean for k in not_read):
        raise ValueError("notRead must list known fields that have no value")
    arm = body.get("armState")
    if arm is not None and arm not in ARM_STATES:
        raise ValueError(f"armState must be one of {sorted(ARM_STATES)}")
    note = body.get("note")
    if note is not None and (not isinstance(note, str) or len(note) > NOTE_MAX):
        raise ValueError(f"note must be text of at most {NOTE_MAX} characters")
    deleted = raw.get("deletedAt")
    return {
        "id": checkin_id,
        "takenAt": parse_iso(raw["takenAt"]),
        "updatedAt": parse_iso(raw["updatedAt"]),
        "deletedAt": parse_iso(deleted) if deleted else None,
        "body": {"fields": clean, "notRead": sorted(set(not_read)), "armState": arm, "note": note or None},
    }


def checkin_to_json(r: sqlite3.Row) -> dict:
    return {
        "id": r["id"], "takenAt": r["taken_at"], "updatedAt": r["updated_at"],
        "deletedAt": r["deleted_at"], "source": r["source"], "seq": r["seq"], "body": json.loads(r["body"]),
    }


def row_to_json(r: sqlite3.Row) -> dict:
    return {
        "id": r["id"], "kg": r["kg"], "date": r["date"], "updatedAt": r["updated_at"],
        "deletedAt": r["deleted_at"], "source": r["source"], "seq": r["seq"],
    }


def sync(db: sqlite3.Connection, since: int, changes: list[dict], checkins: list[dict] | None = None) -> dict:
    """One exchange. `checkins` is optional so a 0.1 app, which never sends it, keeps working;
    the reply's extra `checkins` key is ignored by its decoder."""
    with _lock:
        db.execute("BEGIN IMMEDIATE")
        try:
            applied = sum(upsert(db, validate_entry(c)) for c in changes)
            applied += sum(upsert_checkin(db, validate_checkin(c)) for c in (checkins or []))
            db.execute("COMMIT")
        except Exception:
            db.execute("ROLLBACK")
            raise
        rows = db.execute("SELECT * FROM entries WHERE seq > ? ORDER BY seq", (since,)).fetchall()
        crows = db.execute("SELECT * FROM checkins WHERE seq > ? ORDER BY seq", (since,)).fetchall()
        cursor = max_seq(db)
    return {"cursor": cursor, "applied": applied, "changes": [row_to_json(r) for r in rows],
            "checkins": [checkin_to_json(r) for r in crows]}


def create_pair_code(db: sqlite3.Connection) -> str:
    # 8 characters from an alphabet without look-alikes; shown as XXXX-XXXX.
    alphabet = "ABCDEFGHJKMNPQRSTUVWXYZ23456789"
    code = "".join(secrets.choice(alphabet) for _ in range(8))
    with _lock:
        db.execute("DELETE FROM pair_codes WHERE expires_at < ?", (time.time(),))
        db.execute("INSERT INTO pair_codes (code_hash, expires_at) VALUES (?, ?)",
                   (sha(code), time.time() + PAIR_TTL_S))
    return f"{code[:4]}-{code[4:]}"


def redeem_pair_code(db: sqlite3.Connection, code: str, name: str) -> str | None:
    code = re.sub(r"[^A-Z0-9]", "", code.upper())
    with _lock:
        live = db.execute("SELECT code_hash, tries FROM pair_codes WHERE expires_at >= ?",
                          (time.time(),)).fetchall()
        match = next((r for r in live if secrets.compare_digest(r["code_hash"], sha(code))), None)
        if not match:
            # A wrong guess spends one try on every live code, so guessing burns them out.
            db.execute("UPDATE pair_codes SET tries = tries + 1")
            db.execute("DELETE FROM pair_codes WHERE tries >= ?", (PAIR_MAX_TRIES,))
            return None
        db.execute("DELETE FROM pair_codes WHERE code_hash = ?", (match["code_hash"],))
        token = secrets.token_urlsafe(32)
        db.execute("INSERT INTO devices (token_hash, name, created_at) VALUES (?, ?, ?)",
                   (sha(token), name[:60] or "device", now_iso()))
    return token


def device_for(db: sqlite3.Connection, token: str) -> sqlite3.Row | None:
    row = db.execute("SELECT * FROM devices WHERE token_hash = ?", (sha(token),)).fetchone()
    if row:
        db.execute("UPDATE devices SET last_seen = ? WHERE token_hash = ?", (now_iso(), row["token_hash"]))
    return row


# ---------- check-in export (read by the workout coach) ----------

def live_checkins(db: sqlite3.Connection) -> list[dict]:
    rows = db.execute("SELECT * FROM checkins WHERE deleted_at IS NULL ORDER BY taken_at").fetchall()
    return [checkin_to_json(r) for r in rows]


def _cell(body: dict, key: str, fmt: str, suffix: str = "") -> str:
    if key in body["fields"]:
        return format(body["fields"][key], fmt) + suffix
    return "not read" if key in body["notRead"] else "—"


def checkins_markdown(db: sqlite3.Connection, tz_name: str = LOCAL_TZ) -> str:
    """The check-ins as two tables in the column order of coach/vitals.md (Omron log, tape log).
    Fat and muscle mass are derived from the Omron weight. One reading per check-in."""
    from zoneinfo import ZoneInfo
    tz = ZoneInfo(tz_name)
    items = live_checkins(db)
    omron, tape = [], []
    for c in items:
        local = datetime.fromisoformat(c["takenAt"].replace("Z", "+00:00")).astimezone(tz)
        b, f = c["body"], c["body"]["fields"]
        keys = set(f) | set(b["notRead"])
        if any(k.startswith("omron.") for k in keys):
            w = f.get("omron.weightKg")
            fat = f"~{w * f['omron.fatPct'] / 100:.1f} kg" if w and "omron.fatPct" in f else "—"
            mus = f"~{w * f['omron.musclePct'] / 100:.1f} kg" if w and "omron.musclePct" in f else "—"
            omron.append(f"| {local:%Y-%m-%d} | {local:%H:%M} | {_cell(b, 'omron.weightKg', '.1f', ' kg')} "
                         f"| {_cell(b, 'omron.fatPct', '.1f', '%')} | {fat} | {_cell(b, 'omron.musclePct', '.1f', '%')} "
                         f"| {mus} | {_cell(b, 'omron.visceral', '.0f')} | {_cell(b, 'omron.restingKcal', ',.0f', ' kcal')} |")
        if any(k.startswith("tape.") for k in keys):
            tape.append(f"| {local:%Y-%m-%d} | {_cell(b, 'tape.neckCm', '.1f')} | {_cell(b, 'tape.waistCm', '.1f')} "
                        f"| {_cell(b, 'tape.hipsCm', '.1f')} | {_cell(b, 'tape.bicepsRCm', '.1f')} "
                        f"| {_cell(b, 'tape.bicepsLCm', '.1f')} | {b.get('armState') or '—'} |")
    notes = [f"- {c['takenAt'][:10]}: {c['body']['note']}" for c in items if c["body"].get("note")]
    out = [f"# Weight Log check-ins ({len(items)}, times in {tz_name})", "",
           "## Omron (one reading per check-in)", "",
           "| Date | Time | Weight | Body fat | Fat mass | Muscle | Muscle mass | Visceral | RM |",
           "|---|---|---|---|---|---|---|---|---|", *omron, "",
           "## Tape (cm)", "",
           "| Date | Neck | Waist (navel) | Hips | Biceps R | Biceps L | Arms |",
           "|---|---|---|---|---|---|---|", *tape, ""]
    if notes:
        out += ["## Notes", "", *notes, ""]
    return "\n".join(out)


# ---------- HTTP ----------

class Handler(BaseHTTPRequestHandler):
    server_version = "weightlog/1"
    db: sqlite3.Connection  # set in main()

    def log_message(self, fmt, *args):  # never log query strings
        print(f"{self.address_string()} {self.command} {self.path.split('?')[0]} {args[1] if len(args) > 1 else ''}",
              flush=True)

    # -- helpers
    def send_json(self, status: int, body: dict) -> None:
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def send_text(self, status: int, body: str, kind: str = "text/markdown") -> None:
        data = body.encode()
        self.send_response(status)
        self.send_header("Content-Type", f"{kind}; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def send_html(self, status: int, body: str) -> None:
        data = body.encode()
        self.send_response(status)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Frame-Options", "DENY")
        self.end_headers()
        self.wfile.write(data)

    def read_body(self) -> bytes:
        length = int(self.headers.get("Content-Length") or 0)
        if length < 0 or length > MAX_BODY:
            raise ValueError("bad body length")
        return self.rfile.read(length)

    def read_json(self) -> dict:
        return json.loads(self.read_body() or b"{}")

    def same_origin(self) -> bool:
        """Form posts must come from this page (CSRF). Browsers send Origin on POST."""
        origin = self.headers.get("Origin")
        return origin is None or origin.split("://", 1)[-1] == self.headers.get("Host", "")

    def host_ok(self) -> bool:
        if not HOSTS or self.headers.get("Host", "") in HOSTS:
            return True
        self.send_json(421, {"error": "unexpected Host"})
        return False

    def tailnet_user(self) -> str | None:
        user = self.headers.get("Tailscale-User-Login")
        if user and (not OWNERS or user.lower() in OWNERS):
            return user
        return "local" if TRUST_NO_TAILSCALE else None

    def device(self) -> sqlite3.Row | None:
        auth = self.headers.get("Authorization", "")
        if auth.startswith("Bearer "):
            dev = device_for(self.db, auth[7:].strip())
            if dev:
                return dev
        self.send_json(401, {"error": "not paired"})
        return None

    # -- routes
    def do_GET(self):
        if not self.host_ok():
            return
        path = self.path.split("?")[0]
        if path == "/api/ping":
            return self.send_json(200, {"ok": True, "app": "weightlog"})
        if path == "/api/entries":
            if not self.device():
                return
            rows = self.db.execute("SELECT * FROM entries WHERE deleted_at IS NULL ORDER BY date").fetchall()
            return self.send_json(200, {"entries": [row_to_json(r) for r in rows]})
        if path == "/":
            return self.page()
        self.send_json(404, {"error": "not found"})

    def do_POST(self):
        if not self.host_ok():
            return
        path = self.path.split("?")[0]
        try:
            if path == "/api/pair/redeem":
                body = self.read_json()
                token = redeem_pair_code(self.db, str(body.get("code", "")), str(body.get("name", "")))
                if not token:
                    return self.send_json(403, {"error": "code is wrong or expired"})
                return self.send_json(200, {"token": token})
            if path == "/api/sync":
                if not self.device():
                    return
                body = self.read_json()
                return self.send_json(200, sync(self.db, int(body.get("since", 0)), list(body.get("changes", [])),
                                                list(body.get("checkins", []))))
            if path in ("/pair", "/devices/revoke") and not self.same_origin():
                return self.send_html(403, "<p>Cross-site request refused.</p>")
            if path == "/pair":
                # Form post from the page below. Only a tailnet identity may mint a code.
                if not self.tailnet_user():
                    return self.send_html(403, "<p>Open this page through the tailnet address.</p>")
                return self.page(code=create_pair_code(self.db))
            if path == "/devices/revoke":
                if not self.tailnet_user():
                    return self.send_html(403, "<p>Open this page through the tailnet address.</p>")
                form = dict(p.split("=", 1) for p in self.read_body().decode().split("&") if "=" in p)
                with _lock:
                    self.db.execute("DELETE FROM devices WHERE token_hash = ?", (form.get("h", ""),))
                return self.page()
        except (ValueError, KeyError, TypeError, json.JSONDecodeError) as exc:
            return self.send_json(400, {"error": str(exc)})
        self.send_json(404, {"error": "not found"})

    def page(self, code: str | None = None) -> None:
        user = self.tailnet_user()
        if not user:
            return self.send_html(403, "<p>Open this page through the tailnet address.</p>")
        db = self.db
        live = db.execute("SELECT * FROM entries WHERE deleted_at IS NULL ORDER BY date DESC").fetchall()
        devices = db.execute("SELECT * FROM devices ORDER BY created_at").fetchall()
        esc = html.escape
        code_html = (
            f'<p class="code">{esc(code)}</p><p>Type this code in Weight Log → Settings → Server. '
            f"It works once, for 5 minutes.</p>" if code else
            '<form method="post" action="/pair"><button>Pair a device</button></form>'
        )
        dev_rows = "".join(
            f"<tr><td>{esc(d['name'])}</td><td>{esc(d['created_at'][:16])}</td>"
            f"<td>{esc((d['last_seen'] or '–')[:16])}</td><td><form method='post' action='/devices/revoke'>"
            f"<input type='hidden' name='h' value='{esc(d['token_hash'])}'><button>Revoke</button></form></td></tr>"
            for d in devices
        ) or "<tr><td colspan=4>No devices yet.</td></tr>"
        entry_rows = "".join(
            f"<tr><td>{esc(r['date'][:16].replace('T', ' '))} UTC</td><td>{r['kg']:.1f}</td><td>{esc(r['source'])}</td></tr>"
            for r in live[:60]
        )
        self.send_html(200, f"""<!doctype html><meta name=viewport content="width=device-width,initial-scale=1">
<title>Weight Log server</title>
<style>body{{font:15px -apple-system,system-ui,sans-serif;max-width:640px;margin:2em auto;padding:0 1em}}
table{{border-collapse:collapse;width:100%}}td,th{{text-align:left;padding:4px 6px;border-bottom:1px solid #ddd}}
.code{{font:700 2.2em ui-monospace,monospace;letter-spacing:.1em}}button{{font-size:1em;padding:.4em .9em}}</style>
<h1>Weight Log server</h1><p>Signed in through the tailnet as {esc(user)}. {len(live)} entries.</p>
<h2>Pair</h2>{code_html}
<h2>Devices</h2><table><tr><th>Name</th><th>Paired</th><th>Last sync</th><th></th></tr>{dev_rows}</table>
<h2>Latest entries</h2><table><tr><th>Date</th><th>kg</th><th>Source</th></tr>{entry_rows}</table>""")


class LanHandler(Handler):
    """Read-only history page for the home network. Own SQLite connection (WAL reads)."""

    def do_GET(self):
        if not self.host_ok():
            return
        path = self.path.split("?")[0]
        if path == "/checkins.md":
            return self.send_text(200, checkins_markdown(self.db))
        if path == "/checkins.json":
            return self.send_json(200, {"checkins": live_checkins(self.db)})
        if path != "/":
            return self.send_json(404, {"error": "not found"})
        from zoneinfo import ZoneInfo
        tz = ZoneInfo(LOCAL_TZ)
        rows = self.db.execute("SELECT * FROM entries WHERE deleted_at IS NULL ORDER BY date DESC").fetchall()
        body = "".join(
            f"<tr><td>{datetime.fromisoformat(r['date'].replace('Z', '+00:00')).astimezone(tz):%Y-%m-%d %H:%M}</td>"
            f"<td>{r['kg']:.1f}</td><td>{html.escape(r['source'])}</td></tr>"
            for r in rows
        )
        self.send_html(200, f"""<!doctype html><meta name=viewport content="width=device-width,initial-scale=1">
<title>Weight Log history</title>
<style>body{{font:15px -apple-system,system-ui,sans-serif;max-width:640px;margin:2em auto;padding:0 1em}}
table{{border-collapse:collapse;width:100%}}td,th{{text-align:left;padding:4px 6px;border-bottom:1px solid #ddd}}</style>
<h1>Weight Log history</h1><p>{len(rows)} entries, read-only. Times in {html.escape(LOCAL_TZ)}.
Source <b>vitals</b> = imported from workout/coach/vitals.md; <b>app</b> = logged on the phone.
Pair devices from the tailnet address.</p>
<h2>Weekly check-ins</h2>{self.checkin_table(tz)}
<p>Same data as Markdown: <a href="/checkins.md">checkins.md</a> · JSON: <a href="/checkins.json">checkins.json</a></p>
<h2>Daily weights</h2>
<table><tr><th>Date</th><th>kg</th><th>Source</th></tr>{body}</table>""")

    def checkin_table(self, tz) -> str:
        cols = [("omron.weightKg", "Omron kg"), ("omron.fatPct", "Fat %"), ("omron.musclePct", "Muscle %"),
                ("omron.visceral", "Visc."), ("tape.waistCm", "Waist"), ("tape.neckCm", "Neck"),
                ("tape.hipsCm", "Hips")]
        rows = []
        for c in reversed(live_checkins(self.db)):
            local = datetime.fromisoformat(c["takenAt"].replace("Z", "+00:00")).astimezone(tz)
            cells = "".join(f"<td>{html.escape(_cell(c['body'], k, 'g'))}</td>" for k, _ in cols)
            rows.append(f"<tr><td>{local:%Y-%m-%d %H:%M}</td>{cells}<td>{html.escape(c['source'])}</td></tr>")
        head = "".join(f"<th>{t}</th>" for _, t in cols)
        return (f"<table><tr><th>Date</th>{head}<th>Source</th></tr>{''.join(rows)}</table>" if rows
                else "<p>No check-ins yet.</p>")

    # Fail closed: never trust the Tailscale header or a token here, and refuse
    # every method but GET, even ones a future version of Handler might add.
    def tailnet_user(self):
        return None

    def device(self):
        self.send_json(403, {"error": "read-only"})
        return None

    def _deny(self):
        self.send_json(403, {"error": "read-only"})

    do_POST = do_PUT = do_PATCH = do_DELETE = do_HEAD = do_OPTIONS = _deny


def main() -> None:
    Handler.db = connect()
    if LAN_PORT:
        LanHandler.db = connect()
        lan = HTTPServer((BIND, LAN_PORT), LanHandler)
        threading.Thread(target=lan.serve_forever, daemon=True).start()
        print(f"weightlog read-only LAN view on {BIND}:{LAN_PORT}", flush=True)
    httpd = HTTPServer((BIND, PORT), Handler)
    print(f"weightlog listening on {BIND}:{PORT}, db {DB_PATH}", flush=True)
    httpd.serve_forever()


if __name__ == "__main__":
    main()
