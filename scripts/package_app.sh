#!/bin/zsh
# Builds Skydeck and packs it into dist/Skydeck.app.
# Usage: scripts/package_app.sh [debug|release]
#
# Signs with the stable local identity from scripts/setup_signing.sh when it
# exists, so TCC grants (Screen Recording, Accessibility) and the saved API key
# survive future rebuilds. Falls back to an ad-hoc signature otherwise.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${1:-release}"
cd "$ROOT"

swift build -c "$CONFIG"
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
BIN="$BIN_DIR/Skydeck"

if [[ ! -x "$BIN" ]]; then
  echo "error: built binary not found at $BIN" >&2
  exit 1
fi

APP="$ROOT/dist/Skydeck.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Skydeck"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/Resources/Skydeck.entitlements" "$APP/Contents/Resources/Skydeck.entitlements"
cp "$ROOT/Resources/Skydeck.icns" "$APP/Contents/Resources/Skydeck.icns"

plutil -lint "$APP/Contents/Info.plist" >/dev/null

KC="$HOME/Library/Keychains/skydeck-signing.keychain-db"
IDENTITY="Skydeck Local Signing"
if [[ -f "$KC" ]] && security find-identity "$KC" 2>/dev/null | grep -q "$IDENTITY"; then
  security unlock-keychain -p "skydeck" "$KC" >/dev/null 2>&1 || true
  codesign --force --options runtime \
    --keychain "$KC" \
    --entitlements "$ROOT/Resources/Skydeck.entitlements" \
    --sign "$IDENTITY" "$APP"
  echo "Signed with stable local identity “$IDENTITY”"
else
  echo "warning: no stable signing identity found; using ad-hoc signing."
  echo "         Run scripts/setup_signing.sh once so permissions survive rebuilds."
  codesign --force --options runtime \
    --entitlements "$ROOT/Resources/Skydeck.entitlements" \
    --sign - "$APP"
fi

codesign --verify --verbose=2 "$APP" 2>&1 | tail -2
echo "Designated requirement: $(codesign -d -r- "$APP" 2>&1 | grep -E '^designated' | head -1)"
echo
echo "Built $APP"
echo "Run it with: open \"$APP\""
