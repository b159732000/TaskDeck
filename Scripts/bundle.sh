#!/bin/zsh
# Build everything and assemble dist/TaskDeck.app (unsigned local dev bundle).
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-debug}"

# Swift 6.4 made the Xcode-style build system the default. It compiles
# SwiftTerm's Metal shader, which needs Xcode's separately-downloaded Metal
# toolchain — absent on the CLT-only setups this project supports. Fall back to
# the native build system when that toolchain is missing (it ignores the
# shader, exactly as every build before Swift 6.4 did).
BUILD_ARGS=()
if ! xcrun metal --version > /dev/null 2>&1; then
  BUILD_ARGS+=(--build-system native)
fi
swift build -c "$CONFIG" "${BUILD_ARGS[@]}"

BIN=".build/$CONFIG"
APP="dist/JamesDesk.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Support/Info.plist "$APP/Contents/Info.plist"
[[ -f Support/AppIcon.icns ]] && cp Support/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# Bundled UI fonts (OFL; licences ship alongside). Registered by AppKit at
# launch via Info.plist ATSApplicationFontsPath — no install step for the user.
mkdir -p "$APP/Contents/Resources/Fonts"
cp Support/Fonts/*.ttf Support/Fonts/OFL-*.txt "$APP/Contents/Resources/Fonts/"
cp "$BIN/TaskDeck" "$APP/Contents/MacOS/TaskDeck"
cp "$BIN/taskdeckd" "$APP/Contents/MacOS/taskdeckd"
cp "$BIN/taskdeckctl" "$APP/Contents/MacOS/taskdeckctl"

# A fixed local identity, when the keychain has one, keeps the app's
# designated requirement the same across rebuilds (identifier + certificate
# leaf rather than a cdhash), so macOS privacy grants such as App Management
# survive every deploy. Anywhere else: ad-hoc, as before. No hardened runtime.
SIGN_ID="-"
if security find-identity -p codesigning 2>/dev/null | grep -q 'JamesDesk Local Signing'; then
  SIGN_ID="JamesDesk Local Signing"
fi
codesign --force -s "$SIGN_ID" "$APP/Contents/MacOS/taskdeckd" "$APP/Contents/MacOS/taskdeckctl" >/dev/null 2>&1 \
  || { echo "codesign ($SIGN_ID) failed for the helpers" >&2; exit 1; }
codesign --force -s "$SIGN_ID" "$APP" >/dev/null 2>&1 \
  || { echo "codesign ($SIGN_ID) failed for $APP" >&2; exit 1; }

echo "Built $APP ($CONFIG, signed: $SIGN_ID)"
