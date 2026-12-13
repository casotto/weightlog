"""Seed the server with the phone-app weight log kept in the workout project.

Usage (on the tower, inside or outside the container):
    python import_vitals.py /path/to/coach/vitals.md            # dry run: prints what it would add
    python import_vitals.py /path/to/coach/vitals.md --apply    # writes to WL_DB
    python import_vitals.py /path/to/coach/vitals.md --checkins [--apply]
                                         # Omron log + tape log -> weekly check-ins

Reads only the "## Weight log" table. Rows marked Omron are skipped: the Omron is
a different scale and must never share a trend line with the phone-app numbers.
The table has dates without times, so each entry gets 08:00 in WL_TZ (default
America/Los_Angeles); a second entry on the same day gets 08:01, and so on.

Idempotent: ids are derived from (date, position in the day), and `updatedAt`
equals the entry time, so a re-run changes nothing and any edit made in the app
later is newer and wins.

--checkins reads "## Omron log" and "### Tape log" instead. Where a date has a
"mean" row, that row is the row of record and its a/b rows are skipped. A tape row
on the date of an Omron row joins that check-in. A missing time becomes 08:00.
"not read" is kept as not read. Check-ins already on the server are not touched.
"""

from __future__ import annotations

import os
import re
import sys
import uuid
from collections import defaultdict
from datetime import datetime, timedelta
from zoneinfo import ZoneInfo

import server

ROW = re.compile(r"^\|\s*(\d{4}-\d{2}-\d{2})\s*\|\s*([\d.]+)\s*\|\s*(.*?)\s*\|\s*$")
NAMESPACE = uuid.uuid5(uuid.NAMESPACE_URL, "weightlog:vitals")


def parse(text: str, tz: ZoneInfo) -> list[dict]:
    section = text.split("## Weight log", 1)
    if len(section) < 2:
        raise SystemExit("No '## Weight log' section found")
    body = section[1].split("\n## ", 1)[0]
    per_day: dict[str, int] = defaultdict(int)
    out = []
    for line in body.splitlines():
        m = ROW.match(line.strip())
        if not m:
            continue
        day, kg, note = m.groups()
        if "omron" in note.lower():
            continue
        n = per_day[day]
        per_day[day] += 1
        local = datetime.fromisoformat(day).replace(hour=8, tzinfo=tz) + timedelta(minutes=n)
        stamp = server.iso(local)
        out.append({
            "id": str(uuid.uuid5(NAMESPACE, f"{day}#{n}")).upper(),
            "kg": float(kg),
            "date": stamp,
            "updatedAt": stamp,
            "deletedAt": None,
        })
    return out


CHECKIN_NS = uuid.uuid5(uuid.NAMESPACE_URL, "weightlog:vitals:checkins")
OMRON_COLS = {2: "omron.weightKg", 4: "omron.fatPct", 6: "omron.musclePct", 8: "omron.visceral", 9: "omron.restingKcal"}
TAPE_COLS = {1: "tape.neckCm", 2: "tape.waistCm", 3: "tape.hipsCm", 4: "tape.bicepsRCm", 5: "tape.bicepsLCm"}


def _section(text: str, heading: str) -> str:
    parts = text.split(heading, 1)
    if len(parts) < 2:
        return ""
    level = heading.split(" ")[0]          # "##" or "###"
    body = parts[1]
    for stop in ("\n## ", "\n### ") if level == "###" else ("\n## ",):
        body = body.split(stop, 1)[0]
    return body


def _cells(line: str) -> list[str] | None:
    line = line.strip()
    if not line.startswith("|") or set(line) <= set("|-: "):
        return None
    return [c.strip().strip("*").strip() for c in line.strip("|").split("|")]


def _number(text: str) -> float | None:
    m = re.search(r"\d[\d,]*(?:\.\d+)?", text)
    return float(m.group().replace(",", "")) if m else None


def parse_checkins(text: str, tz: ZoneInfo) -> list[dict]:
    rows: dict[str, dict] = {}       # date -> {"time", "fields", "notRead"}
    means: set[str] = set()
    omron = [c for c in map(_cells, _section(text, "## Omron log").splitlines()) if c and len(c) >= 10]
    for c in omron:
        m = re.match(r"(\d{4}-\d{2}-\d{2})\s*(\S*)", c[0])
        if not m:
            continue
        day, tag = m.groups()
        if tag == "mean":
            means.add(day)
    for c in omron:
        m = re.match(r"(\d{4}-\d{2}-\d{2})\s*(\S*)", c[0])
        if not m:
            continue
        day, tag = m.groups()
        if day in means and tag != "mean":
            continue
        rec = rows.setdefault(day, {"time": None, "fields": {}, "notRead": []})
        if re.fullmatch(r"\d{1,2}:\d{2}", c[1]):
            rec["time"] = c[1]
        for col, key in OMRON_COLS.items():
            cell = c[col]
            if "not read" in cell.lower():
                rec["notRead"].append(key)
            elif (v := _number(cell)) is not None:
                rec["fields"][key] = v
    for c in map(_cells, _section(text, "### Tape log").splitlines()):
        if not c or not re.fullmatch(r"\d{4}-\d{2}-\d{2}", c[0]):
            continue
        rec = rows.setdefault(c[0], {"time": None, "fields": {}, "notRead": []})
        for col, key in TAPE_COLS.items():
            if col < len(c) and (v := _number(c[col])) is not None:
                rec["fields"][key] = v
    out = []
    for day, rec in sorted(rows.items()):
        hh, mm = map(int, (rec["time"] or "08:00").split(":"))
        stamp = server.iso(datetime.fromisoformat(day).replace(hour=hh, minute=mm, tzinfo=tz))
        out.append({
            "id": str(uuid.uuid5(CHECKIN_NS, day)).upper(),
            "takenAt": stamp, "updatedAt": stamp, "deletedAt": None,
            "body": {"fields": rec["fields"], "notRead": rec["notRead"], "armState": None, "note": None},
        })
    return out


def main_checkins(path: str, tz: ZoneInfo) -> None:
    items = [server.validate_checkin(c) for c in parse_checkins(open(path, encoding="utf-8").read(), tz)]
    db = server.connect()
    known = {r[0] for r in db.execute("SELECT id FROM checkins")}
    new = [c for c in items if c["id"] not in known]
    for c in items:
        mark = "+" if c in new else "="
        b = c["body"]
        print(f"{mark} {c['takenAt']}  {len(b['fields'])} values, not read: {', '.join(b['notRead']) or '-'}")
    print(f"{len(items)} check-ins, {len(new)} new, {len(items) - len(new)} already on the server")
    if "--apply" not in sys.argv:
        print("Dry run. Add --apply to write.")
        return
    db.execute("BEGIN IMMEDIATE")
    for c in new:
        server.upsert_checkin(db, c, source="vitals")
    db.execute("COMMIT")
    print(f"Wrote {len(new)} check-ins to {server.DB_PATH}")


def main() -> None:
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    if len(args) != 1:
        raise SystemExit(__doc__)
    tz = ZoneInfo(os.environ.get("WL_TZ", "America/Los_Angeles"))
    if "--checkins" in sys.argv:
        return main_checkins(args[0], tz)
    entries = parse(open(args[0], encoding="utf-8").read(), tz)
    db = server.connect()
    known = {r[0] for r in db.execute("SELECT id FROM entries")}
    new = [e for e in entries if e["id"] not in known]
    for e in entries:
        mark = "+" if e in new else "="
        print(f"{mark} {e['date']}  {e['kg']:.1f} kg")
    print(f"{len(entries)} phone-app rows, {len(new)} new, {len(entries) - len(new)} already on the server")
    if "--apply" not in sys.argv:
        print("Dry run. Add --apply to write.")
        return
    db.execute("BEGIN IMMEDIATE")
    for e in new:
        server.upsert(db, server.validate_entry(e), source="vitals")
    db.execute("COMMIT")
    print(f"Wrote {len(new)} entries to {server.DB_PATH}")


if __name__ == "__main__":
    main()
