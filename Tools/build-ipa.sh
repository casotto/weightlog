#!/bin/bash
# Build an unsigned Release IPA for sideloading (Feather, AltStore, SideStore).
# Usage: Tools/build-ipa.sh [version] [build-number]
# Output: build/WeightLog-unsigned-v<version>.ipa
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${1:-$(awk -F'"' '/MARKETING_VERSION/ {print $2; exit}' project.yml)}"
BUILD="${2:-1}"
DD=build/dd-release

xcodegen generate

# Release, not Debug: a Debug build carries get-task-allow, and the re-signed
# install then fails with "integrity could not be verified".
xcodebuild -scheme WeightLog -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath "$DD" \
  MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  build | tail -3

APP="$DD/Build/Products/Release-iphoneos/WeightLog.app"
test -d "$APP"

# Ad-hoc sign with the HealthKit entitlement. The sideloader throws this
# signature away, but it leaves the capability request in the binary so the
# signer keeps HealthKit when it re-signs with the real certificate.
ENT="$(mktemp -t weightlog-ent).plist"
plutil -create xml1 "$ENT"
plutil -insert 'com\.apple\.developer\.healthkit' -bool YES "$ENT"
plutil -insert 'com\.apple\.developer\.healthkit\.access' -array "$ENT"
codesign --force --sign - --entitlements "$ENT" "$APP"
rm -f "$ENT"

STAGE=build/ipa-stage
rm -rf "$STAGE" && mkdir -p "$STAGE/Payload"
cp -R "$APP" "$STAGE/Payload/"
IPA="$PWD/build/WeightLog-unsigned-v$VERSION.ipa"
rm -f "$IPA"
( cd "$STAGE" && zip -qry "$IPA" Payload )
echo "$IPA"
