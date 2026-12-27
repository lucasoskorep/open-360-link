#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="$REPO_ROOT/dist"
INSTALL_TO_APPS=0

for arg in "$@"; do
  case "$arg" in
    --install) INSTALL_TO_APPS=1 ;;
    *)
      echo "Usage: $0 [--install]" >&2
      exit 1
      ;;
  esac
done

echo "==> Building Rust workspace (release)..."
(cd "$REPO_ROOT" && cargo build --release --workspace)

echo "==> Building SwiftUI menu-bar app (release)..."
(cd "$REPO_ROOT/macos/Open360LinkMenuBar" && swift build -c release)

mkdir -p "$DIST_DIR"

# Generate AppIcon.icns from assets/open-360-link.svg
ICON_TMP="$(mktemp -d)"
trap 'rm -rf "$ICON_TMP"' EXIT
ICON_ICNS="$ICON_TMP/AppIcon.icns"

render_svg_png() {
  local svg="$1"
  local out_png="$2"
  if command -v rsvg-convert >/dev/null 2>&1; then
    rsvg-convert -w 1024 -h 1024 "$svg" -o "$out_png"
    return 0
  fi
  if command -v qlmanage >/dev/null 2>&1; then
    qlmanage -t -s 1024 -o "$ICON_TMP" "$svg" >/dev/null 2>&1 || true
    local rendered="$ICON_TMP/$(basename "$svg").png"
    if [[ -f "$rendered" ]]; then
      mv "$rendered" "$out_png"
      return 0
    fi
  fi
  return 1
}

BASE_PNG="$ICON_TMP/base_1024.png"
if render_svg_png "$REPO_ROOT/assets/open-360-link.svg" "$BASE_PNG" && command -v iconutil >/dev/null 2>&1; then
  ICONSET="$ICON_TMP/AppIcon.iconset"
  mkdir -p "$ICONSET"
  for sz in 16 32 64 128 256 512; do
    sips -z "$sz" "$sz" "$BASE_PNG" --out "$ICONSET/icon_${sz}x${sz}.png" >/dev/null
    sz2=$((sz * 2))
    sips -z "$sz2" "$sz2" "$BASE_PNG" --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$ICON_ICNS"
fi

# 1. Package Open 360 Link.app (Full Desktop Rust GUI)
GUI_APP="$DIST_DIR/Open 360 Link.app"
rm -rf "$GUI_APP"
mkdir -p "$GUI_APP/Contents/MacOS" "$GUI_APP/Contents/Resources"
cp "$REPO_ROOT/target/release/open-360-link-gui" "$GUI_APP/Contents/MacOS/open-360-link-gui"
chmod +x "$GUI_APP/Contents/MacOS/open-360-link-gui"
[[ -f "$ICON_ICNS" ]] && cp "$ICON_ICNS" "$GUI_APP/Contents/Resources/AppIcon.icns"

cat > "$GUI_APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleDisplayName</key>
  <string>Open 360 Link</string>
  <key>CFBundleExecutable</key>
  <string>open-360-link-gui</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>com.open360link.desktop</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Open 360 Link</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.2.0</string>
  <key>CFBundleVersion</key>
  <string>2</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSCameraUsageDescription</key>
  <string>Open 360 Link accesses your Insta360 Link camera for live preview, screenshots, and recording.</string>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "$GUI_APP"

# 2. Package Open 360 Link Menu Bar.app (Native SwiftUI MenuBarExtra + Embedded Server)
MB_APP="$DIST_DIR/Open 360 Link Menu Bar.app"
rm -rf "$MB_APP"
mkdir -p "$MB_APP/Contents/MacOS" "$MB_APP/Contents/Resources"
cp "$REPO_ROOT/macos/Open360LinkMenuBar/.build/release/Open360LinkMenuBar" "$MB_APP/Contents/MacOS/Open360LinkMenuBar"
cp "$REPO_ROOT/target/release/open-360-link-server" "$MB_APP/Contents/MacOS/open-360-link-server"
chmod +x "$MB_APP/Contents/MacOS/Open360LinkMenuBar" "$MB_APP/Contents/MacOS/open-360-link-server"
[[ -f "$ICON_ICNS" ]] && cp "$ICON_ICNS" "$MB_APP/Contents/Resources/AppIcon.icns"

cat > "$MB_APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleDisplayName</key>
  <string>Open 360 Link Menu Bar</string>
  <key>CFBundleExecutable</key>
  <string>Open360LinkMenuBar</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>com.open360link.menubar</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Open 360 Link Menu Bar</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.2.0</string>
  <key>CFBundleVersion</key>
  <string>2</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSCameraUsageDescription</key>
  <string>Open 360 Link Menu Bar controls your connected Insta360 Link webcam over USB.</string>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "$MB_APP"

echo "==> Built bundles:"
echo "  - $GUI_APP"
echo "  - $MB_APP"

if [[ "$INSTALL_TO_APPS" -eq 1 ]]; then
  echo "==> Installing into /Applications..."
  rm -rf "/Applications/Open 360 Link.app" "/Applications/Open 360 Link Menu Bar.app"
  cp -R "$GUI_APP" "/Applications/Open 360 Link.app"
  cp -R "$MB_APP" "/Applications/Open 360 Link Menu Bar.app"
  echo "==> Installed both apps to /Applications."
fi
