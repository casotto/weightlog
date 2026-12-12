#!/bin/bash
# Run the UI walkthrough in the simulator and save screenshots to docs/screens/.
# Usage: Tools/walkthrough.sh [simulator name]
set -euo pipefail
cd "$(dirname "$0")/.."
DEVICE="${1:-iPhone 18 Pro}"
SHOTS="$PWD/docs/screens"
mkdir -p "$SHOTS"
find "$SHOTS" -name "*.png" -delete   # drop the previous run's shots
xcodegen generate >/dev/null
# Boot the simulator ourselves and keep it up. Right after a cold boot the Health
# service is not ready and iOS silently skips its permission prompt.
if ! xcrun simctl list devices booted | grep -q "$DEVICE ("; then
  xcrun simctl boot "$DEVICE"
  xcrun simctl bootstatus "$DEVICE" >/dev/null
  echo "Waiting 3 minutes for the simulator's Health service..."
  sleep 180
fi
# xcodebuild forwards TEST_RUNNER_-prefixed variables to the test process.
TEST_RUNNER_SHOTS_DIR="$SHOTS" xcodebuild test -scheme WeightLogWalkthrough \
  -destination "platform=iOS Simulator,name=$DEVICE" -derivedDataPath build/dd \
  2>&1 | grep -E "error:|Test Case|\*\* TEST"
ls "$SHOTS"
