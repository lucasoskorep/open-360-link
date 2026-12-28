#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="$REPO_ROOT/dist"
MB_PKG_DIR="$REPO_ROOT/macos/Open360LinkMenuBar"
STUDIO_DIR="$REPO_ROOT/macos/Open360LinkStudio"
MODELS_DIR="$MB_PKG_DIR/Models"
SHADER_SRC="$MB_PKG_DIR/Sources/Open360LinkVideoEngine/Shaders/MetalVideoShaders.metal"
SIGN_IDENTITY="${OPEN_360_LINK_SIGN_IDENTITY:-Apple Development: Anthony Umeh (C6S3VF2A3C)}"
INSTALL_TO_APPS=0
INCLUDE_LEGACY_GUI=0

for arg in "$@"; do
  case "$arg" in
    --install) INSTALL_TO_APPS=1 ;;
    --with-legacy-gui) INCLUDE_LEGACY_GUI=1 ;;
    *)
      echo "Usage: $0 [--install] [--with-legacy-gui]" >&2
      exit 1
      ;;
  esac
done

echo "==> [1/6] Building Rust workspace (release)..."
(cd "$REPO_ROOT" && cargo build --release --workspace)

echo "==> [2/6] Ensuring compiled CoreML models exist..."
if ! compgen -G "$MODELS_DIR/*.mlmodelc" >/dev/null; then
  if [[ -x "$REPO_ROOT/scripts/convert-coreml-models.sh" ]]; then
    "$REPO_ROOT/scripts/convert-coreml-models.sh"
  else
    echo "WARNING: No .mlmodelc bundles found in $MODELS_DIR and convert-coreml-models.sh is not executable." >&2
  fi
fi

echo "==> [3/6] Building SwiftPM release targets (open-360-link-ab + Open360LinkMenuBar)..."
(cd "$MB_PKG_DIR" && swift build -c release)

mkdir -p "$DIST_DIR" "$STUDIO_DIR/build"
touch "$DIST_DIR/.metadata_never_index" "$STUDIO_DIR/build/.metadata_never_index"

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
CUSTOM_ICON_PNG="$REPO_ROOT/assets/AppIcon-1024.png"
if [[ -f "$CUSTOM_ICON_PNG" ]] && command -v iconutil >/dev/null 2>&1; then
  cp "$CUSTOM_ICON_PNG" "$BASE_PNG"
  sips -z 1024 1024 "$BASE_PNG" >/dev/null
  ICONSET="$ICON_TMP/AppIcon.iconset"
  mkdir -p "$ICONSET"
  for sz in 16 32 64 128 256 512; do
    sips -z "$sz" "$sz" "$BASE_PNG" --out "$ICONSET/icon_${sz}x${sz}.png" >/dev/null
    sz2=$((sz * 2))
    sips -z "$sz2" "$sz2" "$BASE_PNG" --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$ICON_ICNS"
elif render_svg_png "$REPO_ROOT/assets/open-360-link.svg" "$BASE_PNG" && command -v iconutil >/dev/null 2>&1; then
  ICONSET="$ICON_TMP/AppIcon.iconset"
  mkdir -p "$ICONSET"
  for sz in 16 32 64 128 256 512; do
    sips -z "$sz" "$sz" "$BASE_PNG" --out "$ICONSET/icon_${sz}x${sz}.png" >/dev/null
    sz2=$((sz * 2))
    sips -z "$sz2" "$sz2" "$BASE_PNG" --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$ICON_ICNS"
fi

bundle_studio_resources() {
  local app_path="$1"
  mkdir -p "$app_path/Contents/MacOS" "$app_path/Contents/Resources/Models" "$app_path/Contents/Resources/Shaders"
  cp "$REPO_ROOT/target/release/open-360-link-server" "$app_path/Contents/MacOS/open-360-link-server"
  chmod +x "$app_path/Contents/MacOS/open-360-link-server"

  if compgen -G "$MODELS_DIR/*.mlmodelc" >/dev/null; then
    for m in "$MODELS_DIR"/*.mlmodelc; do
      rm -rf "$app_path/Contents/Resources/Models/$(basename "$m")"
      cp -R "$m" "$app_path/Contents/Resources/Models/"
    done
  fi

  if [[ -f "$SHADER_SRC" ]]; then
    cp "$SHADER_SRC" "$app_path/Contents/Resources/Shaders/MetalVideoShaders.metal"
  fi

  if [[ -f "$ICON_ICNS" ]]; then
    cp "$ICON_ICNS" "$app_path/Contents/Resources/AppIcon.icns"
  fi
}

STUDIO_APP="$DIST_DIR/Open 360 Link Studio.app"
rm -rf "$STUDIO_APP"
USED_XCODE_SIGNED=0

echo "==> [4/6] Building Open 360 Link Studio.app (Xcode + CameraExtension)..."
if command -v xcodegen >/dev/null 2>&1 && command -v xcodebuild >/dev/null 2>&1 && [[ -f "$STUDIO_DIR/project.yml" ]]; then
  mkdir -p "$STUDIO_DIR/build"
  [[ -f "$ICON_ICNS" ]] && cp "$ICON_ICNS" "$STUDIO_DIR/build/AppIcon.icns"

  XCODE_LOG="$ICON_TMP/xcodebuild.log"
  if (cd "$STUDIO_DIR" && xcodegen generate --spec project.yml >/dev/null) && \
     (cd "$STUDIO_DIR" && xcodebuild \
        -project Open360LinkStudio.xcodeproj \
        -scheme Open360LinkStudio \
        -configuration Release \
        -derivedDataPath "$STUDIO_DIR/build/DerivedData" \
        -allowProvisioningUpdates \
        build >"$XCODE_LOG" 2>&1); then
    BUILT_STUDIO="$STUDIO_DIR/build/DerivedData/Build/Products/Release/Open 360 Link Studio.app"
    if [[ -d "$BUILT_STUDIO" ]]; then
      cp -R "$BUILT_STUDIO" "$STUDIO_APP"

      # Preserve Xcode's signature & embedded provisioning profiles when postBuildScript already bundled everything.
      if [[ ! -x "$STUDIO_APP/Contents/MacOS/open-360-link-server" ]] || \
         [[ -f "$ICON_ICNS" && ! -f "$STUDIO_APP/Contents/Resources/AppIcon.icns" ]] || \
         ! compgen -G "$STUDIO_APP/Contents/Resources/Models/*.mlmodelc" >/dev/null; then
        bundle_studio_resources "$STUDIO_APP"
        if security find-identity -v -p codesigning 2>/dev/null | grep -q "$SIGN_IDENTITY"; then
          codesign --force --options runtime --timestamp=none --sign "$SIGN_IDENTITY" \
            "$STUDIO_APP/Contents/MacOS/open-360-link-server"
          HOST_ENTITLEMENTS="$STUDIO_DIR/App/Open360LinkStudio.entitlements"
          codesign --force --options runtime --timestamp=none --entitlements "$HOST_ENTITLEMENTS" \
            --sign "$SIGN_IDENTITY" "$STUDIO_APP"
        fi
      fi

      EXT_BUNDLE="$STUDIO_APP/Contents/Library/SystemExtensions/com.anthonyumeh.Open360LinkStudio.CameraExtension.systemextension"
      EXT_EXEC="$(/usr/bin/defaults read "$EXT_BUNDLE/Contents/Info.plist" CFBundleExecutable 2>/dev/null || true)"
      if [[ ! -d "$EXT_BUNDLE" ]]; then
        echo "WARNING: Expected extension bundle missing at $EXT_BUNDLE; falling back to SwiftPM bundle." >&2
        rm -rf "$STUDIO_APP"
      elif [[ "$EXT_EXEC" != "com.anthonyumeh.Open360LinkStudio.CameraExtension" ]]; then
        echo "WARNING: Expected CFBundleExecutable com.anthonyumeh.Open360LinkStudio.CameraExtension, got '$EXT_EXEC'; falling back to SwiftPM bundle." >&2
        rm -rf "$STUDIO_APP"
      elif codesign --verify --deep --strict "$STUDIO_APP" >/dev/null 2>&1; then
        USED_XCODE_SIGNED=1
        if [[ -f "$EXT_BUNDLE/Contents/embedded.provisionprofile" ]]; then
          echo "    NOTE: embedded.provisionprofile present in extension."
        else
          echo "    NOTE: embedded.provisionprofile absent in extension (continuing with Team-signed Xcode bundle)."
        fi
        echo "    Signed Open 360 Link Studio.app (with com.anthonyumeh.Open360LinkStudio.CameraExtension.systemextension) verified cleanly."
      else
        echo "WARNING: Signed Xcode bundle failed codesign --verify --deep --strict; falling back to SwiftPM bundle." >&2
        rm -rf "$STUDIO_APP"
      fi
    fi
  else
    echo "WARNING: Xcode signed build of Open360LinkStudio (with CameraExtension) failed." >&2
    if [[ -f "$XCODE_LOG" ]]; then
      echo "    Relevant xcodebuild diagnostics:" >&2
      grep -E "error:|provisioning|No profiles|requires a provisioning|Failed to register|Code Signing" "$XCODE_LOG" | head -n 12 | sed 's/^/      /' >&2 || tail -n 12 "$XCODE_LOG" | sed 's/^/      /' >&2
    fi
    echo "    Falling back to ad-hoc SwiftPM Open 360 Link Studio.app (without unsigned .systemextension)." >&2
  fi
else
  echo "WARNING: xcodegen or xcodebuild not available; using SwiftPM fallback bundle." >&2
fi

if [[ "$USED_XCODE_SIGNED" -eq 0 ]]; then
  mkdir -p "$STUDIO_APP/Contents/MacOS" "$STUDIO_APP/Contents/Resources"
  cp "$MB_PKG_DIR/.build/release/Open360LinkMenuBar" "$STUDIO_APP/Contents/MacOS/Open360LinkStudio"
  chmod +x "$STUDIO_APP/Contents/MacOS/Open360LinkStudio"
  bundle_studio_resources "$STUDIO_APP"

  # Copy SwiftPM resource bundle if produced (contains MetalVideoShaders.metal for Bundle.module).
  for rbundle in "$MB_PKG_DIR/.build/release/"*.bundle; do
    [[ -d "$rbundle" ]] || continue
    cp -R "$rbundle" "$STUDIO_APP/Contents/Resources/"
  done

  cat > "$STUDIO_APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleDisplayName</key>
  <string>Open 360 Link Studio</string>
  <key>CFBundleExecutable</key>
  <string>Open360LinkStudio</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>com.anthonyumeh.Open360LinkStudio</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Open 360 Link Studio</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.2.0</string>
  <key>CFBundleVersion</key>
  <string>5</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSCameraUsageDescription</key>
  <string>Open 360 Link Studio captures from your connected Insta360 Link camera to run real-time Metal/CoreML processing.</string>
  <key>NSSystemExtensionUsageDescription</key>
  <string>Open 360 Link Studio uses a CoreMediaIO virtual camera extension (requires Team-signed Xcode build).</string>
</dict>
</plist>
PLIST

  codesign --force --deep --sign - "$STUDIO_APP"
fi

GUI_APP="$DIST_DIR/Open 360 Link.app"
rm -rf "$GUI_APP" "$DIST_DIR/Open 360 Link Menu Bar.app"
if [[ "$INCLUDE_LEGACY_GUI" -eq 1 ]]; then
  echo "==> [5/6] Packaging Open 360 Link.app (Rust Desktop GUI)..."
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
  <string>5</string>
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
else
  echo "==> [5/6] Skipping legacy Open 360 Link.app (pass --with-legacy-gui to include)."
fi

echo "==> [6/6] Installing open-360-link-ab CLI..."
AB_BIN="$MB_PKG_DIR/.build/release/open-360-link-ab"
if [[ -f "$AB_BIN" ]]; then
  AB_SHARE="$HOME/.local/share/open-360-link"
  mkdir -p "$AB_SHARE" "$HOME/.local/bin"
  install -m 755 "$AB_BIN" "$AB_SHARE/open-360-link-ab"
  for rbundle in "$MB_PKG_DIR/.build/release/"*.bundle; do
    [[ -d "$rbundle" ]] || continue
    rm -rf "$AB_SHARE/$(basename "$rbundle")"
    cp -R "$rbundle" "$AB_SHARE/"
  done
  ln -sf "$AB_SHARE/open-360-link-ab" "$HOME/.local/bin/open-360-link-ab"
  echo "    Installed $HOME/.local/bin/open-360-link-ab (-> $AB_SHARE/open-360-link-ab)"
else
  echo "WARNING: $AB_BIN not found; skipping CLI install." >&2
fi

SERVER_REL_BIN="$REPO_ROOT/target/release/open-360-link-server"
if [[ -f "$SERVER_REL_BIN" ]]; then
  SERVER_SHARE="$HOME/.local/share/open-360-link"
  mkdir -p "$SERVER_SHARE" "$HOME/.local/bin"
  install -m 755 "$SERVER_REL_BIN" "$SERVER_SHARE/open-360-link-server"
  ln -sf "$SERVER_SHARE/open-360-link-server" "$HOME/.local/bin/open-360-link-server"
  echo "    Installed $HOME/.local/bin/open-360-link-server (-> $SERVER_SHARE/open-360-link-server)"
fi

echo "==> Built bundles:"
echo "  - $STUDIO_APP ($( [[ $USED_XCODE_SIGNED -eq 1 ]] && echo 'Team-signed + CameraExtension' || echo 'SwiftPM ad-hoc fallback' ))"
if [[ "$INCLUDE_LEGACY_GUI" -eq 1 ]]; then
  echo "  - $GUI_APP"
fi

if [[ "$INSTALL_TO_APPS" -eq 1 ]]; then
  echo "==> Installing into /Applications..."
  pkill -TERM -x "Open 360 Link Studio" 2>/dev/null || true
  pkill -TERM -x "open-360-link-gui" 2>/dev/null || true
  for _ in $(seq 1 20); do
    pgrep -x "Open 360 Link Studio" >/dev/null 2>&1 || break
    sleep 0.1
  done
  LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
  rm -rf "/Applications/Open 360 Link Menu Bar.app" "/Applications/Open 360 Link Studio.app" "/Applications/Open 360 Link.app"
  ditto "$STUDIO_APP" "/Applications/Open 360 Link Studio.app"
  if [[ "$INCLUDE_LEGACY_GUI" -eq 1 ]]; then
    ditto "$GUI_APP" "/Applications/Open 360 Link.app"
    echo "==> Installed Open 360 Link Studio.app and Open 360 Link.app to /Applications."
  else
    echo "==> Installed Open 360 Link Studio.app to /Applications."
  fi
  # Clean staging & DerivedData .app copies so macOS Spotlight / Applications Launcher never lists duplicates.
  for dup in \
    "$STUDIO_APP" \
    "$GUI_APP" \
    "$DIST_DIR/Open 360 Link Menu Bar.app" \
    "$STUDIO_DIR/build/DerivedData/Build/Products/Release/Open 360 Link Studio.app" \
    "$STUDIO_DIR/build/DerivedData/Build/Products/Debug/Open 360 Link Studio.app"; do
    if [[ -d "$dup" ]]; then
      "$LSREG" -u "$dup" >/dev/null 2>&1 || true
      rm -rf "$dup"
    fi
  done
  "$LSREG" -f "/Applications/Open 360 Link Studio.app" >/dev/null 2>&1 || true
fi
