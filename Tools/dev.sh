#!/bin/bash
# One-command dev loop in the simulator: build, install, launch, screenshot, logs.
#
# Usage:
#   Tools/dev.sh [run] [-- app-args...]   build + install + relaunch, then shot + logs
#   Tools/dev.sh shot [name]              screenshot only (build/dev/<name>.png)
#   Tools/dev.sh logs                     print the running app's console output
#
# Examples:
#   Tools/dev.sh                          normal run, keeps your data
#   Tools/dev.sh -- -uiTestReset -startKg 92.4    fresh in-memory store, slider at 92.4
#
# Env: DEVICE (simulator name, default: the booted one, else "iPhone 18 Pro"),
#      WAIT (seconds between launch and screenshot, default 3).
# Output goes to build/dev/: latest.png, console.log, build.log.
set -euo pipefail
cd "$(dirname "$0")/.."

BUNDLE_ID=dev.miniapps.weightlog
OUT="$PWD/build/dev"
LOG="$OUT/console.log"
mkdir -p "$OUT"

# Pick the simulator: the one named in DEVICE, else whichever is booted, else the default.
udid_for() { xcrun simctl list devices available | grep -F "    $1 (" | head -1 | grep -oE '[0-9A-F-]{36}'; }
if [ -n "${DEVICE:-}" ]; then
  UDID=$(udid_for "$DEVICE")
else
  UDID=$(xcrun simctl list devices booted | grep -oE '[0-9A-F-]{36}' | head -1 || true)
  [ -n "$UDID" ] || UDID=$(udid_for "iPhone 18 Pro")
fi
[ -n "$UDID" ] || { echo "No simulator found (DEVICE=${DEVICE:-})" >&2; exit 1; }

boot() {
  if ! xcrun simctl list devices booted | grep -q "$UDID"; then
    echo "Booting simulator $UDID..."
    xcrun simctl boot "$UDID"
    xcrun simctl bootstatus "$UDID" >/dev/null
    echo "Note: Health prompts can be skipped for ~3 min after a cold boot."
  fi
}

shot() {
  local name="${1:-latest}"
  xcrun simctl io "$UDID" screenshot --type=png "$OUT/$name.png" >/dev/null 2>&1
  echo "Screenshot: $OUT/$name.png"
}

case "${1:-run}" in
  shot) shift; shot "${1:-latest}"; exit 0 ;;
  logs) cat "$LOG"; exit 0 ;;
  run) shift || true ;;
  --) ;;
  *) echo "Unknown command: $1 (run | shot | logs)" >&2; exit 2 ;;
esac
[ "${1:-}" = "--" ] && shift   # the rest are launch arguments for the app

boot

# Regenerate the Xcode project only when project.yml or the file list changed.
xcodegen generate --use-cache --quiet

START=$(date +%s)
if ! xcodebuild build -scheme WeightLog -destination "id=$UDID" \
     -derivedDataPath build/dd -quiet >"$OUT/build.log" 2>&1; then
  grep -E "error:" "$OUT/build.log" | sort -u | head -20
  echo "BUILD FAILED (full log: $OUT/build.log)"; exit 1
fi
echo "Built in $(( $(date +%s) - START ))s"

APP=build/dd/Build/Products/Debug-iphonesimulator/WeightLog.app
xcrun simctl install "$UDID" "$APP"
: >"$LOG"
xcrun simctl launch --terminate-running-process --stdout="$LOG" --stderr="$LOG" \
  "$UDID" "$BUNDLE_ID" "$@" >/dev/null
sleep "${WAIT:-3}"

if ! xcrun simctl spawn "$UDID" launchctl list 2>/dev/null | grep "$BUNDLE_ID" >/dev/null; then
  echo "APP NOT RUNNING: it probably crashed. Recent crash reports:"
  ls -t ~/Library/Logs/DiagnosticReports/WeightLog* 2>/dev/null | head -3 || true
fi
shot latest
echo "--- console (last 20 lines, full: $LOG) ---"
tail -20 "$LOG"
