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
# xcodebuild forwards TEST_RUNNER_-prefixed variables to the test process.
TEST_RUNNER_SHOTS_DIR="$SHOTS" xcodebuild test -scheme WeightLogWalkthrough \
  -destination "platform=iOS Simulator,name=$DEVICE" -derivedDataPath build/dd \
  2>&1 | grep -E "error:|Test Case|\*\* TEST"
ls "$SHOTS"
