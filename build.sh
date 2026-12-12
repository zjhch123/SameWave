#!/bin/bash
# Build SameWave, sign with a STABLE identity (so the system-audio TCC
# grant survives rebuilds — ad-hoc signing changes the cdhash every build and
# silently voids the grant, giving silent/zero audio), install to a fixed path,
# and launch.
set -euo pipefail
cd "$(dirname "$0")"

# Stable signing identity (has a Team ID → TCC pins to identifier+anchor, not cdhash).
SIGN_ID="Apple Development: Jiahao Zhang (NWJTN3DP9L)"
BUNDLE_ID="com.plus.samewave"
ENTITLEMENTS="$(pwd)/Sources/Resources/SameWave.entitlements"
CONFIGURATION="${CONFIGURATION:-Release}"

echo "▶︎ Ensuring local engine dependencies…"
./scripts/build_sherpa_xcframework.sh
./scripts/build_ctranslate2_xcframework.sh
./scripts/fetch_llama_server.sh

echo "▶︎ Generating Xcode project…"
xcodegen generate

echo "▶︎ Clearing app-target incremental intermediates…"
rm -rf .build/Build/Intermediates.noindex/SameWave.build

echo "▶︎ Building (${CONFIGURATION})…"
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.bareRepository GIT_CONFIG_VALUE_0=all \
xcodebuild -project SameWave.xcodeproj \
  -scheme SameWave -configuration "$CONFIGURATION" \
  -derivedDataPath .build build \
  CODE_SIGNING_ALLOWED=NO

APP=".build/Build/Products/${CONFIGURATION}/SameWave.app"
if [ ! -d "$APP" ]; then
  echo "✗ Build failed — app not found."; exit 1
fi

METALLIB="$APP/Contents/Resources/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib"
if [ ! -f "$METALLIB" ]; then
  echo "✗ Build failed — MLX default.metallib missing at $METALLIB"; exit 1
fi
echo "▶︎ Verified bundled MLX Metal shader library: $(du -h "$METALLIB" | cut -f1)"

echo "▶︎ Re-signing embedded helpers, dylibs, frameworks, and app with stable identity: $SIGN_ID"
LLAMA_DIR="$APP/Contents/Helpers/llama"
if [ -d "$LLAMA_DIR" ]; then
  for dylib in "$LLAMA_DIR"/*.dylib; do
    [ -f "$dylib" ] || continue
    codesign --force --options runtime --sign "$SIGN_ID" "$dylib"
  done
  if [ -f "$LLAMA_DIR/llama-server" ]; then
    codesign --force --options runtime --sign "$SIGN_ID" "$LLAMA_DIR/llama-server"
  fi
fi

if [ -d "$APP/Contents/Frameworks" ]; then
  for fw in "$APP/Contents/Frameworks"/*.framework "$APP/Contents/Frameworks"/*.dylib; do
    [ -e "$fw" ] || continue
    codesign --force --options runtime --sign "$SIGN_ID" "$fw"
  done
fi

for dylib in "$APP/Contents/MacOS"/*.dylib; do
  [ -f "$dylib" ] || continue
  codesign --force --options runtime --sign "$SIGN_ID" "$dylib"
done

codesign --force --options runtime \
  --entitlements "$ENTITLEMENTS" \
  --identifier "$BUNDLE_ID" \
  --sign "$SIGN_ID" "$APP"

echo "▶︎ Verifying signature…"
codesign --verify --deep --strict "$APP"

# Verify the designated requirement is now cert-anchored (NOT a bare cdhash).
echo "▶︎ Designated requirement:"
codesign -d -r- "$APP" 2>&1 | grep -E "designated" || true

echo "▶︎ Installing to ~/Desktop/SameWave.app"
pkill -f "Desktop/SameWave.app" 2>/dev/null || true
sleep 1
rm -rf ~/Desktop/SameWave.app
cp -R "$APP" ~/Desktop/SameWave.app

# Make the local cloud credentials available at a stable runtime path.
if [ -f "$(pwd)/config.local.json" ]; then
  mkdir -p "$HOME/Library/Application Support/SameWave"
  cp "$(pwd)/config.local.json" "$HOME/Library/Application Support/SameWave/config.local.json"
fi

echo "▶︎ Launching…"
open ~/Desktop/SameWave.app
echo "✅ Running. Look for the 💬 icon in the menu bar."
