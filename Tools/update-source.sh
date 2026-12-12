#!/bin/bash
# Add a release to altstore-source.json, the file Feather (or AltStore/SideStore) reads.
# Usage: Tools/update-source.sh <owner/repo> <tag> <path-to-ipa>
set -euo pipefail
cd "$(dirname "$0")/.."

REPO="$1"; TAG="$2"; IPA="$3"
SRC=altstore-source.json
RAW="https://raw.githubusercontent.com/$REPO/main"

TMP="$(mktemp -d)"
unzip -q "$IPA" 'Payload/*.app/Info.plist' -d "$TMP"
PLIST="$(find "$TMP/Payload" -name Info.plist | head -1)"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST")"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PLIST")"
BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$PLIST")"
MIN_OS="$(/usr/libexec/PlistBuddy -c 'Print :MinimumOSVersion' "$PLIST")"
# The source must declare the same usage strings the app ships, or AltStore refuses the install.
SHARE="$(/usr/libexec/PlistBuddy -c 'Print :NSHealthShareUsageDescription' "$PLIST")"
UPDATE="$(/usr/libexec/PlistBuddy -c 'Print :NSHealthUpdateUsageDescription' "$PLIST")"
SIZE="$(stat -f%z "$IPA")"
rm -rf "$TMP"

[ -f "$SRC" ] || echo '{"apps":[{"versions":[]}]}' > "$SRC"

jq --arg repo "$REPO" --arg raw "$RAW" --arg tag "$TAG" --arg ipa "$(basename "$IPA")" \
   --arg version "$VERSION" --arg build "$BUILD" --arg bundle "$BUNDLE_ID" --arg minos "$MIN_OS" \
   --arg share "$SHARE" --arg update "$UPDATE" --arg date "$(date -u +%Y-%m-%d)" --argjson size "$SIZE" '
  {
    version: $version, buildVersion: $build, date: $date,
    localizedDescription: ("Weight Log " + $version),
    downloadURL: ("https://github.com/" + $repo + "/releases/download/" + $tag + "/" + $ipa),
    size: $size, minOSVersion: $minos
  } as $entry
  | ((.apps[0].versions // []) | map(select(.version != $version))) as $older
  | {
      name: "Mini Apps",
      identifier: ($bundle + ".source"),
      sourceURL: ($raw + "/altstore-source.json"),
      subtitle: "Personal health mini apps",
      iconURL: ($raw + "/icon.png"),
      description: "Personal mini apps that sync with Apple Health.",
      website: ("https://github.com/" + $repo),
      tintColor: "E8588A",
      apps: [{
        name: "Weight Log",
        bundleIdentifier: $bundle,
        developerName: "Mini Apps",
        subtitle: "Log your weight to Apple Health",
        localizedDescription: "Log your weight with a ruler slider and save it to Apple Health.",
        iconURL: ($raw + "/icon.png"),
        tintColor: "E8588A",
        category: "healthcare-fitness",
        screenshotURLs: [],
        versions: ([$entry] + $older),
        appPermissions: {
          entitlements: ["com.apple.developer.healthkit", "com.apple.developer.healthkit.access"],
          privacy: { NSHealthShareUsageDescription: $share, NSHealthUpdateUsageDescription: $update }
        },
        version: $entry.version, buildVersion: $entry.buildVersion, versionDate: $entry.date,
        versionDescription: $entry.localizedDescription, downloadURL: $entry.downloadURL,
        size: $entry.size, minOSVersion: $entry.minOSVersion
      }],
      news: []
    }' "$SRC" > "$SRC.tmp"
mv "$SRC.tmp" "$SRC"
echo "Updated $SRC: $VERSION ($BUILD), $SIZE bytes"
