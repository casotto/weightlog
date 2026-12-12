#!/bin/bash
# Prepare a release from this Mac: build the unsigned IPA, attach it to a GitHub
# release, and commit the updated sideload source that Feather reads.
# It does not upload the commit; do that yourself afterwards (see the last line it prints).
# Usage: Tools/release.sh <version>      e.g. Tools/release.sh 0.1.0
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${1:?Usage: Tools/release.sh <version>}"
TAG="v$VERSION"
REPO="$(gh repo view --json nameWithOwner --jq .nameWithOwner)"
BUILD="$(git rev-list --count HEAD)"
IPA="build/WeightLog-unsigned-v$VERSION.ipa"

if gh release view "$TAG" >/dev/null 2>&1; then
  echo "Release $TAG already exists." >&2
  exit 1
fi

Tools/build-ipa.sh "$VERSION" "$BUILD" >/dev/null
gh release create "$TAG" "$IPA" --title "Weight Log $VERSION" --generate-notes --target main
Tools/update-source.sh "$REPO" "$TAG" "$IPA"
git add altstore-source.json
git commit -q -m "Release $VERSION: update sideload source"

echo
echo "Release $TAG is on GitHub. The source file is committed locally but not uploaded yet."
echo "Feather source, once uploaded:"
echo "https://raw.githubusercontent.com/$REPO/main/altstore-source.json"
