#!/bin/bash
# Build Sonoris.app — release build, bundled web assets, custom liquid-glass icons, code sign.
set -euo pipefail
cd "$(dirname "$0")"

APP_DIR="build"
APP="$APP_DIR/Sonoris.app"
WEB_OUT="$APP/Contents/Resources/Web"

echo "→ swift build (release)"
swift build -c release --quiet

echo "→ assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$WEB_OUT"
cp ".build/release/Sonoris" "$APP/Contents/MacOS/Sonoris"
cp Info.plist "$APP/Contents/Info.plist"

echo "→ inlining web assets"
python3 tools/inline_web.py Web "$WEB_OUT"

echo "→ generating icons"
swift tools/make_icons.swift "$WEB_OUT" "$APP_DIR/AppIcon.iconset" assets
iconutil -c icns "$APP_DIR/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"

echo "→ signing"
IDENTITY=$(security find-identity -v -p codesigning | grep -o '"[^"]*"' | head -1 | tr -d '"' || true)
if [ -n "${SIGN_IDENTITY:-}" ]; then IDENTITY="$SIGN_IDENTITY"; fi
if [ -z "$IDENTITY" ]; then IDENTITY="-"; fi
codesign --force --options runtime --timestamp=none \
  --entitlements Sonoris.entitlements \
  --sign "$IDENTITY" "$APP"
codesign --verify --deep --strict "$APP" && echo "  signed: $IDENTITY"

echo ""
echo "Done: $APP"
echo "Run it:  open \"$APP\""
