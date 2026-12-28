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
strip -x "$APP/Contents/MacOS/Sonoris" || true
cp Info.plist "$APP/Contents/Info.plist"

echo "→ inlining web assets"
python3 tools/inline_web.py Web "$WEB_OUT"

ICON_CACHE="$APP_DIR/.icon_cache"
ICON_HASH=$(shasum -a 256 tools/make_icons.swift | awk '{print $1}')
if [ -f "$ICON_CACHE/hash" ] && [ "$(cat "$ICON_CACHE/hash")" = "$ICON_HASH" ] && [ -f "$ICON_CACHE/AppIcon.icns" ]; then
  echo "→ copying cached icons"
  cp "$ICON_CACHE/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
  cp "$ICON_CACHE/"*.png "$ICON_CACHE/"*.ico "$WEB_OUT/" 2>/dev/null || true
  [ -f "$ICON_CACHE/Assets.car" ] && cp "$ICON_CACHE/Assets.car" "$APP/Contents/Resources/Assets.car" || true
else
  echo "→ generating icons"
  rm -rf "$ICON_CACHE" && mkdir -p "$ICON_CACHE"
  swift tools/make_icons.swift "$WEB_OUT" "$APP_DIR/AppIcon.iconset" assets
  iconutil -c icns "$APP_DIR/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"
  cp "$APP/Contents/Resources/AppIcon.icns" "$ICON_CACHE/AppIcon.icns"
  cp "$WEB_OUT/"*.png "$WEB_OUT/"*.ico "$ICON_CACHE/" 2>/dev/null || true
  if xcrun --find actool >/dev/null 2>&1; then
    echo "→ compiling Assets.car (macOS 26 Liquid Glass icon)"
    xcrun actool assets/AppIcon.icon \
      --compile "$APP/Contents/Resources" \
      --platform macosx \
      --target-device mac \
      --minimum-deployment-target 26.0 \
      --app-icon AppIcon \
      --include-all-app-icons \
      --enable-on-demand-resources NO \
      --development-region en \
      --output-partial-info-plist "$APP_DIR/icon-partial.plist"
    [ -f "$APP/Contents/Resources/Assets.car" ] && cp "$APP/Contents/Resources/Assets.car" "$ICON_CACHE/Assets.car" || true
  fi
  printf '%s' "$ICON_HASH" > "$ICON_CACHE/hash"
fi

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
