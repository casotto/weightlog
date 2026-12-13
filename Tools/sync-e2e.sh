#!/bin/bash
# End-to-end sync check in the simulator against a throwaway local server.
# Seeds three fake history rows, runs the UI test that pairs and syncs, then
# prints what the server holds. Usage: Tools/sync-e2e.sh [simulator name]
set -euo pipefail
cd "$(dirname "$0")/.."
DEVICE="${1:-iPhone 18 Pro}"
PORT=8539
TMP=$(mktemp -d)
SHOTS="$PWD/build/sync-e2e"; mkdir -p "$SHOTS"
cat >"$TMP/vitals.md" <<'MD'
## Weight log

| Date | Weight (kg) | Change |
|---|---|---|
| 2026-09-12 | 99.3 | — |
| 2026-11-01 | 95.0 | Omron BF511 — must be skipped |
| 2026-11-03 | 93.0 | −1.6 |
| 2026-11-28 | 92.3 | +0.4 |

## Omron log

| Date | Time | Weight | BMI | Body fat | Fat mass | Muscle | Muscle mass | Visceral | RM |
|---|---|---|---|---|---|---|---|---|---|
| 2026-11-29 | 08:10 | 90.0 kg | 27.0 | 30.0% | ~27.0 kg | 32.0% | ~28.8 kg | not read | 1,900 kcal |

## Targets

### Tape log

| Date | Neck | Waist (navel) | Hips | Biceps R | Biceps L |
|---|---|---|---|---|---|
| 2026-11-29 | 39.0 | 100.0 | 101.0 | 32.0 | 33.0 |
MD
export WL_DB="$TMP/wl.db" WL_PORT=$PORT WL_TRUST_LOCAL=1
python3 server/import_vitals.py "$TMP/vitals.md" --apply
python3 server/import_vitals.py "$TMP/vitals.md" --checkins --apply
python3 server/server.py >"$TMP/server.log" 2>&1 &
SERVER=$!
trap 'kill $SERVER 2>/dev/null' EXIT
sleep 1
xcodegen generate --use-cache --quiet
TEST_RUNNER_SYNC_SERVER="http://127.0.0.1:$PORT" TEST_RUNNER_SHOTS_DIR="$SHOTS" \
  xcodebuild test -scheme WeightLogWalkthrough -destination "platform=iOS Simulator,name=$DEVICE" \
  -derivedDataPath build/dd -only-testing:WeightLogUITests/WalkthroughTests/testServerSync \
  2>&1 | grep -E "error:|Test Case|\*\* TEST|XCTAssert|failed" || true
echo "--- server log"; cat "$TMP/server.log"
echo "--- server rows"
sqlite3 "$WL_DB" "SELECT date, kg, source, deleted_at FROM entries ORDER BY date"
echo "--- server check-ins"
sqlite3 "$WL_DB" "SELECT taken_at, source, deleted_at, body FROM checkins ORDER BY taken_at"
ls "$SHOTS"
