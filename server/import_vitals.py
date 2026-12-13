"""Seed the server with the phone-app weight log kept in the workout project.

Usage (on the tower, inside or outside the container):
    python import_vitals.py /path/to/coach/vitals.md            # dry run: prints what it would add
    python import_vitals.py /path/to/coach/vitals.md --apply    # writes to WL_DB

Reads only the "## Weight log" table. Rows marked Omron are skipped: the Omron is
a different scale and must never share a trend line with the phone-app numbers.
The table has dates without times, so each entry gets 08:00 in WL_TZ (default
America/Los_Angeles); a second entry on the same day gets 08:01, and so on.

Idempotent: ids are derived from (date, position in the day), and `updatedAt`
equals the entry time, so a re-run changes nothing and any edit made in the app
later is newer and wins.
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


def main() -> None:
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    if len(args) != 1:
        raise SystemExit(__doc__)
    tz = ZoneInfo(os.environ.get("WL_TZ", "America/Los_Angeles"))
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
