#!/bin/zsh
set -euo pipefail

ROOT="${0:A:h}"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT/Resources/Info.plist")"
DIST="$ROOT/dist"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

"$ROOT/build.sh"
rm -rf "$DIST"
mkdir -p "$DIST" "$STAGE/DiskScope"
ditto "$ROOT/build/DiskScope.app" "$STAGE/DiskScope/DiskScope.app"
ln -s /Applications "$STAGE/DiskScope/Applications"

DMG="$DIST/DiskScope-$VERSION-universal.dmg"
hdiutil create \
  -volname "DiskScope" \
  -srcfolder "$STAGE/DiskScope" \
  -ov \
  -format UDZO \
  "$DMG" >/dev/null

(cd "$DIST" && shasum -a 256 "${DMG:t}" > SHA256SUMS.txt)
echo "$DMG"
