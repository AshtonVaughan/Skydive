#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="Skydive"
BUNDLE_ID="com.ashtonvaughan.skydive"
VERSION="1.0.0"
DIST_DIR="$ROOT/dist"
APP_DIR="$DIST_DIR/${APP_NAME}.app"
INSTALL_PATH="/Applications/${APP_NAME}.app"
INSTALL=1

for arg in "$@"; do
  case "$arg" in
    --no-install) INSTALL=0 ;;
    *) echo "Unknown flag: $arg" >&2; exit 2 ;;
  esac
done

echo "==> Building release binary (Swift 6 / Metal 4)..."
cd "$ROOT"
swift build -c release --target MachAgent

echo "==> Generating Retina AppIcon.icns..."
mkdir -p "$DIST_DIR"
ICONSET="$DIST_DIR/AppIcon.iconset"
swift "$ROOT/scripts/generate_icon.swift" "$ICONSET"
iconutil -c icns "$ICONSET" -o "$DIST_DIR/AppIcon.icns"
rm -rf "$ICONSET"

echo "==> Assembling ${APP_DIR}..."
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

cp "$ROOT/.build/release/mach-agent" "$APP_DIR/Contents/MacOS/${APP_NAME}"
chmod +x "$APP_DIR/Contents/MacOS/${APP_NAME}"
cp "$DIST_DIR/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"

cat > "$APP_DIR/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleDisplayName</key>
  <string>${APP_NAME}</string>
  <key>CFBundleExecutable</key>
  <string>${APP_NAME}</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>${BUNDLE_ID}</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>${APP_NAME}</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>15.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSSupportsAutomaticGraphicsSwitching</key>
  <true/>
  <key>NSScreenCaptureUsageDescription</key>
  <string>Skydive observes your desktop at high refresh rates to locate controls, track changes, and verify actions locally on Apple Silicon.</string>
  <key>NSMicrophoneUsageDescription</key>
  <string>Skydive listens for spoken commands and immediate voice interruptions while active.</string>
  <key>NSSpeechRecognitionUsageDescription</key>
  <string>Skydive uses on-device Apple Speech Recognition for low-latency voice commands and interruption detection.</string>
  <key>NSAppleEventsUsageDescription</key>
  <string>Skydive interacts with macOS applications when you ask it to perform desktop workflows.</string>
  <key>SkydiveProjectRoot</key>
  <string>${ROOT}</string>
</dict>
</plist>
EOF

SIGN_IDENTITY="${SKYDIVE_CODESIGN_IDENTITY:-}"
if [[ -z "$SIGN_IDENTITY" ]]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development:/ {print $2; exit}')"
fi
if [[ -z "$SIGN_IDENTITY" ]]; then
  SIGN_IDENTITY="-"
fi

echo "==> Code signing ${APP_DIR} with identity: ${SIGN_IDENTITY}..."
codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_DIR"

if [[ "$INSTALL" -eq 1 ]]; then
  echo "==> Installing to ${INSTALL_PATH}..."
  rm -rf "$INSTALL_PATH"
  cp -R "$APP_DIR" "$INSTALL_PATH"
  codesign --force --deep --sign "$SIGN_IDENTITY" "$INSTALL_PATH"
  echo "Installed: ${INSTALL_PATH}"
fi

echo "==> Done! Launch with: open \"${INSTALL_PATH}\""
