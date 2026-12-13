# Weight Log 0.2: weekly check-in (design for approval)

Status: approved 13 December 2026, with one change: one Omron reading per check-in (D2). Built as 0.2.0; server deployed on the tower 13 December 2026 and seeded with the 4 past check-ins from vitals.md.

As built, differences from the text below: check-ins are metric only (kg, cm), whatever the daily unit; the Save button is pinned to the bottom of the summary; pages switch without animation.

All numbers in this document are made-up examples. Real measurements stay on the tower (the app repo is public).

## 1. What changes, in one paragraph

The daily weight entry stays exactly as it is: open, drag, Log Weight. A second flow is added, the **weekly check-in**, for the weekend: the Omron BF511 readings and the tape measurements, entered one value at a time with the same ruler as the daily screen. Every ruler starts on your previous value of that measurement and shows it as a ghost marker, so while you drag you see at once whether you went up or down and by how much. Check-ins are stored on the phone, synced to the tower like the daily weights, and the ones Apple Health has a type for (body fat, lean body mass, waist) are written to Health.

## 2. Inputs this design is built on

- **The two Health screenshots** (Downloads, 8:50 and 8:51): the Body Measurements list in Health has Height, Lean Body Mass and Waist Circumference. Those, plus Body Fat Percentage and BMI, are the Health types that match what you measure. Neck, hips, biceps, visceral fat, skeletal muscle and resting metabolism have no Health type.
- **`coach/vitals.md` on the tower** (workout project). It already defines the weekly protocol, and the app should follow it rather than invent one:
  - Omron fields recorded: weight, BMI, body fat %, skeletal muscle %, visceral fat level, resting metabolism (kcal). Fat mass and muscle mass in kg are derived.
  - vitals.md asks for two readings and their mean; for the app you chose **one reading** (D2). The clock time is recorded with every reading.
  - A visceral reading can come back as dashes ("not read"), which is different from "not measured".
  - Tape sites: neck, waist at the navel, hips, biceps right, biceps left, in cm. Relaxed or flexed arms is still undecided ("pick one and keep it").
  - **Two scales, never one trend line.** The Omron weight and the daily phone-scale weight are different instruments. Compare Omron to Omron, app to app.
  - The muscle number to watch is **kg, not %**; fat is watched as **%**.
- **The current app** (0.1.3): `RulerPicker` (tenths, haptic tick, fling with settle), SwiftData `WeightEntry` with last-write-wins + tombstones, `ServerSync` against the tower server, `HealthKitBridge` writing body mass with a sync identifier.

## 3. Daily screen: one small addition

Keep everything. Add the "where was I last time" cue you liked, to the daily ruler as well:

```
            Current Weight
              88.4 kg
         ▼ 0.3 vs last (88.7)          ← delta chip, green when down
 |    |    |    |    ┊    |    |    |
 |||||||||||||||||||||┊||||||||||||||||   ┊ = ghost marker at the last entry
            ▲                             ▲ = pink marker, the value you set
         [88.4 kg]
```

- The ruler still opens on the last value (today's behaviour), so the ghost and the marker start together; the chip appears as soon as you move.
- Chip text: `▼ 0.3 vs last` / `▲ 0.2 vs last` / `same as last`. Colour: green when the change is in the good direction, red when not, grey when zero.
- Below the date row, one new card leads to the weekly flow:

```
┌──────────────────────────────────────────┐
│ ⚖︎ Weekly check-in        Due today  ›   │
│   Last: Sat 6 Dec · waist ▼ 0.8 cm       │
└──────────────────────────────────────────┘
```

"Due" is computed from your check-in day (Settings, default Saturday). Before that day it reads `Next: Sat 20 Dec`; after a missed day it reads `Overdue 2 days`.

## 4. Weekly check-in flow

A full-screen sheet, guided one value per page, in the order the Omron shows them, then the tape. Each page looks like the daily screen, so there is nothing new to learn.

```
┌──────────────────────────────────────────┐
│ ✕   Weekly check-in            Omron     │
│     ● ● ● ○ ○   ○ ○ ○ ○ ○                │  ← progress: Omron | tape
│                                          │
│              Body fat                    │
│              29.4 %                      │
│        ▼ 0.6 vs 6 Dec (30.0)             │
│                                          │
│  |    |    |    |    ┊    |    |    |    │
│  ||||||||||||||||||||┊|||||||||||||||    │
│            ▲                             │
│         [29.4 %]                         │
│                                          │
│   Fat mass 26.0 kg  (▼ 0.7)              │  ← derived, live while dragging
│                                          │
│  [ Not read ]   [ Skip ]     [ Next → ]  │
└──────────────────────────────────────────┘
```

### 4.1 Pages

| # | Page | Ruler | Step | Shown live under the number |
|---|---|---|---|---|
| 1 | Time | date + time picker | 1 min | prefilled with now; you can backdate |
| 2 | Omron weight | 20–300 kg | 0.1 | BMI computed from your height |
| 3 | Body fat | 3–70 % | 0.1 | fat mass kg |
| 4 | Skeletal muscle | 10–60 % | 0.1 | **muscle mass kg** (the number that matters) |
| 5 | Visceral fat | 1–30 | 1 | band: normal 1–9 / high 10–14 / very high 15+ |
| 6 | Resting metabolism | 800–4000 kcal | 1 (labels every 50) | — |
| 7 | Neck | 20–200 cm | 0.1 (ticks at 0.5) | |
| 8 | Waist (navel) | same | | waist-to-height |
| 9 | Hips | same | | waist-to-hip |
| 10 | Biceps R | same | | |
| 11 | Biceps L | same | | L − R gap |
| 12 | Summary | | | everything, deltas, derived, **Save** |

- **Ghost marker = your previous check-in's value of that field**, not the daily weight.
- **Not read** stores an explicit "device showed dashes" for that field (the visceral case). **Skip** stores nothing for it. Both move on.
- **Starting value** on a page: previous check-in's value; if there is none, a sensible middle (for example 25 % fat, 90 cm waist).
- The tape section can be done alone: the progress bar lets you jump to "Tape" (for example when the Omron is in another room). Same for Omron only.
- Back swipe goes to the previous page with its value kept. Closing with ✕ asks *Discard / Keep draft*; a draft survives the app being killed and is offered on the next open.

### 4.2 Summary page

```
  Sat 13 Dec 2026 · 08:05
  ─────────────────────────────────────────────────────
  OMRON
  Weight            88.2 kg     ▼ 0.6
  Body fat          29.4 %      ▼ 0.6     fat mass 25.9 kg  ▼ 0.8
  Skeletal muscle   33.0 %      ▲ 0.2     muscle mass 29.1 kg ▲ 0.0
  Visceral          11          ▼ 1
  Resting metab.    1,880 kcal  ▼ 10
  TAPE
  Neck              38.5 cm     ▼ 0.5
  Waist             101.0 cm    ▼ 1.0     W/H 0.55 · W/Hip 0.98
  Hips              103.0 cm    ▼ 0.5
  Biceps R / L      32.0 / 33.5 cm        gap 1.5 cm
  DERIVED
  US Navy body fat  27.0 %
  ─────────────────────────────────────────────────────
  Note  [ optional text …                              ]
  Arms  ( Relaxed | Flexed )               ← remembered
                         [ Save check-in ]
```

- Deltas compare with the previous check-in that **has** that field (a skipped visceral last week does not make this week's delta blank).
- **Muscle mass delta is grey within ±0.3 kg** and red only on a real drop. Body fat and visceral colour by direction. Resting metabolism and the arm gap are always grey.

## 5. History and trends

History gets a segmented control: **Daily | Weekly**.

- Daily: unchanged.
- Weekly: one row per check-in (date, waist, body fat %, visceral, each with its arrow). Tap opens the summary page in edit mode; swipe to delete (tombstone, also removed from Health, like daily).
- **Trend charts are not in 0.2.** A small chart per metric (Swift Charts, Omron series kept apart from the daily series) is the natural 0.3. See decision D7.

## 6. Data model

### 6.1 On the phone (SwiftData)

A new model next to `WeightEntry`. The daily model does not change.

```swift
@Model final class CheckIn {
    @Attribute(.unique) var id: UUID
    var takenAt: Date
    var updatedAt: Date          // last-write-wins
    var deletedAt: Date?         // tombstone
    var syncedAt: Date?
    var healthVersion: Int?      // updatedAt (ms) last written to Health
    var fields: [String: Reading] // "omron.fatPct", "tape.waistCm", …
    var armState: String?        // "relaxed" | "flexed"
    var note: String?
}
enum Reading: Codable { case value(Double), notRead }   // a skipped field is absent
```

Fields are keyed strings, not columns, so adding body age or segment readings later (D3) needs no migration. A single `Metric` table in code holds each key's label, unit, ruler range, step, good direction and Health type.

| Key | Unit | Good direction | Health type |
|---|---|---|---|
| `omron.weightKg` | kg | down | none (two-scales rule, D4) |
| `omron.fatPct` | % | down | Body Fat Percentage |
| `omron.musclePct` | % | (shown as kg) | none |
| `omron.visceral` | level | down | none |
| `omron.restingKcal` | kcal | neutral | none (D5) |
| `tape.neckCm` | cm | down | none |
| `tape.waistCm` | cm | down | Waist Circumference |
| `tape.hipsCm` | cm | down | none |
| `tape.bicepsRCm`, `tape.bicepsLCm` | cm | neutral | none |
| derived lean mass = weight × (1 − fat %) | kg | neutral | Lean Body Mass |

### 6.2 On the tower

One new table in the same SQLite DB, same rules as `entries` (last write wins on `updated_at`, tombstones, shared `seq` counter):

```sql
CREATE TABLE IF NOT EXISTS checkins (
    id TEXT PRIMARY KEY,
    taken_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    deleted_at TEXT,
    source TEXT NOT NULL,        -- 'app' or 'vitals'
    seq INTEGER NOT NULL,
    body TEXT NOT NULL           -- JSON: fields, armState, note
);
```

- The server validates every field key it knows against its range and rejects unknown keys (so a typo cannot pollute the record), and caps the note length.
- `body` is JSON so the server does not need a schema change when a field is added; the allowlist of keys does.

## 7. System interactions

```
 Phone app ── POST /api/sync {since, changes, checkins} ──▶ tower weightlog server
     ▲                         (bearer token, tailnet only)         │
     │◀──────── {cursor, changes, checkins} ────────────────────────┘
     │                                                              │
     ▼                                                              ▼
 Apple Health                                               read-only LAN page
 body mass (daily only)                                     :8532, new "Weekly" table
 body fat %, waist, lean mass (check-ins)                           │
 height (from Settings, once)                                       ▼
                                                     workout coach (paseo) reads
                                                     check-ins; vitals.md stays
                                                     its hand-written record (D6)
```

### 7.1 Sync

- **Same endpoint, one new key.** The request and the reply gain a `checkins` array next to `changes`. An old app (0.1.x) does not send the key and ignores it in the reply, so phone and server can be upgraded in either order.
- The server is deployed first, then the app.
- Conflict rule: the whole check-in is one unit; the newer `updatedAt` wins. (Editing the same check-in on two devices at once is not a real case for one person.)

### 7.2 Apple Health

- **Write**: body fat %, waist circumference and lean body mass per check-in, using the `takenAt` time. Each sample carries a sync identifier `checkin-<id>-<metric>` and version `updatedAt` in ms, so an edit replaces the sample instead of adding a second one, and a delete removes all three (the pattern in the `miniapp-healthkit` skill).
- **Height**: written once from Settings when you set or change it (Health shows Height in your screenshot; nothing writes it today).
- **Not written**: the Omron weight (D4), BMI (Health derives nothing from it, and it would come from the Omron weight), visceral, muscle, resting metabolism (D5), neck/hips/biceps (no type).
- **Permission**: the new types are asked for the first time you save a check-in, not at launch. iOS shows its Health sheet once more with the four new types. Daily logging keeps working if you refuse; the check-in then shows the same "saved in the app only" note the daily screen has.
- The Info.plist usage strings change ("…saves the weights **and body measurements** you log…") and must stay identical to `appPermissions.privacy` in `Tools/update-source.sh`.

### 7.3 Seeding from vitals.md

`server/import_vitals.py` gains `--checkins`. Run on the tower, it reads the Omron log and the tape log in `coach/vitals.md` and creates check-ins with source `vitals`:

- Omron rows with a/b readings become one check-in holding the mean row (the row of record); a row whose visceral is "not read" stores `notRead`; a missing time ("—") becomes 08:00 local, like the daily seed.
- A tape row on the same date as an Omron row is merged into that check-in; otherwise it is its own check-in.
- IDs are derived from the row (UUIDv5), so re-running is idempotent and never duplicates.
- The data goes from the tower file into the tower DB. Nothing from `coach/` enters the app repo.

After seeding, the first check-in you enter already has ghost markers and deltas.

### 7.4 Tower page and the coach

- The read-only LAN page (`:8532`) gets a "Weekly" table under the daily one.
- The coach in the workout project keeps writing `vitals.md` by hand, with its commentary. To read new check-ins it uses the read-only LAN export: `http://192.168.1.10:8532/checkins.md` (two tables in the vitals.md column order, fat and muscle mass derived) or `/checkins.json`. See D6.

## 8. Settings additions

- **Check-in day** (default Saturday) and an optional **reminder** (local notification, default off; when on, 08:00 on that day).
- **Arms measured**: Relaxed / Flexed, asked once, then shown on every summary.
- Height already exists; changing it now also writes Height to Health.

## 9. Out of scope for 0.2

- Trend charts (0.3, D7).
- Reading the Omron over Bluetooth: the BF511 has no Bluetooth; entry stays manual.
- Photos of the Omron display, OCR.
- Zepbound/injection log (open from 0.1).
- Any change to the daily flow beyond the ghost marker, the delta chip and the check-in card.

## 10. Build, test and release

- `RulerPicker` is generalised to take a scale spec (range, step, label spacing, unit) and an optional ghost value; the daily screen uses the same component, so the ghost marker comes to both at once.
- Unit tests: metric table ranges, derived numbers (fat mass, muscle mass, lean mass, W/H, W/Hip, Navy), delta-against-last-with-value, `notRead` vs skipped.
- Server tests: `checkins` round trip, LWW, tombstone, key allowlist, old-client request without `checkins`, idempotent `--checkins` import.
- UI walkthrough on the simulator: daily with ghost, card states (due / next / overdue), full check-in (Omron + tape), tape-only, Not read, draft restore, summary, History Weekly, edit, delete. Screenshots go into a preview doc like `docs/preview.md` for a look before release.
- End-to-end: `Tools/sync-e2e.sh` extended with a check-in.
- Release 0.2.0 through the usual sideload source. Same bundle id `dev.miniapps.weightlog`, so Feather upgrades it in place: your daily history, pairing token and Health links stay; noop and openGym are not touched. Server first, then app.

## 11. Decisions

All approved as recommended on 13 December 2026, except D2.

- **D1. Guided one-value-per-page flow** (section 4), rather than one long form with a ruler that opens per row. Recommended: guided; it matches the daily screen and the Omron's own display order.
- **D2. One Omron reading per check-in.** Decided by you (differs from the two-reading protocol in vitals.md); the ghost marker shows last check-in's value.
- **D3. Omron fields: the five you record today.** The BF511 can also show body age and per-segment (trunk, arms, legs) fat and muscle; check your display. Recommended: not in 0.2; the keyed-field model lets me add them later without a migration.
- **D4. Omron weight is not written to Apple Health**, so Health's weight line stays one scale (the daily one). Recommended: not written.
- **D5. Resting metabolism not written to Health.** Health's "Resting Energy" is per-day energy that the Watch already fills; writing the Omron estimate would double-count. Recommended: not written.
- **D6. vitals.md stays hand-written by the coach**, which reads check-ins from the server integration (approved); the server never edits vitals.md. Alternative: the server appends rows to vitals.md itself. Recommended: coach reads, server does not write.
- **D7. Charts in 0.3**, not 0.2. Recommended: ship entry first, use it for two weekends, then design charts with real data.
- **D8. Tape at 0.1 cm** with a mid tick every 0.5 cm. Alternative: 0.5 cm steps (the tape's real precision). Recommended: 0.1 cm, as the ruler can still land on .0 and .5 easily.
- **D9. Ghost marker and delta chip on the daily screen too.** Recommended: yes.
- **D10. Reminder**: off by default, Saturday 08:00 when on. Recommended: as stated.
