#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="Slipstream"
BUNDLE_ID="com.ashtonvaughan.slipstream"
VERSION="${SLIPSTREAM_VERSION:-1.0.0}"
BUILD_NUMBER="${SLIPSTREAM_BUILD_NUMBER:-$(date +%Y%m%d%H%M)}"
DIST_DIR="$ROOT/dist"
APP_DIR="$DIST_DIR/${APP_NAME}.app"
INSTALL_PATH="/Applications/${APP_NAME}.app"
INSTALL=1

usage() {
  cat <<'EOF'
Usage: ./scripts/build-app.sh [--no-install] [--version <semver>]

Builds and signs Slipstream.app for Apple Silicon macOS.

Options:
  --no-install         Build dist/Slipstream.app without copying to /Applications
  --version <ver>      Set CFBundleShortVersionString (default: $SLIPSTREAM_VERSION or 1.0.0)
  -h, --help           Show this help message

Environment:
  SLIPSTREAM_VERSION            Override app version (overridden by --version)
  SLIPSTREAM_BUILD_NUMBER       Override CFBundleVersion (default: YYYYMMDDHHMM)
  SLIPSTREAM_CODESIGN_IDENTITY  Signing identity; auto-selects Developer ID Application,
                                then Apple Development, then ad-hoc (-)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-install)
      INSTALL=0
      shift
      ;;
    --version)
      if [[ $# -lt 2 || -z "${2:-}" || "$2" == --* ]]; then
        echo "Error: --version requires a version value (e.g. 1.0.0)" >&2
        exit 2
      fi
      VERSION="$2"
      shift 2
      ;;
    --version=*)
      VERSION="${1#--version=}"
      if [[ -z "$VERSION" ]]; then
        echo "Error: --version requires a non-empty value" >&2
        exit 2
      fi
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown flag: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

echo "==> Building ${APP_NAME} ${VERSION} (${BUILD_NUMBER}) release binary (Native Swift / Apple Silicon)..."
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
  <string>${BUILD_NUMBER}</string>
  <key>LSMinimumSystemVersion</key>
  <string>15.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSSupportsAutomaticGraphicsSwitching</key>
  <true/>
  <key>NSScreenCaptureUsageDescription</key>
  <string>Slipstream observes your desktop locally on Apple Silicon to locate controls, track UI changes, and verify actions.</string>
  <key>NSMicrophoneUsageDescription</key>
  <string>Slipstream listens for spoken commands and immediate voice interruptions while active.</string>
  <key>NSSpeechRecognitionUsageDescription</key>
  <string>Slipstream uses on-device Apple Speech Recognition for low-latency voice commands and interruption detection.</string>
  <key>NSAppleEventsUsageDescription</key>
  <string>Slipstream interacts with macOS applications when you ask it to perform desktop workflows.</string>
</dict>
</plist>
EOF

resolve_signing_identity() {
  if [[ -n "${SLIPSTREAM_CODESIGN_IDENTITY:-}" ]]; then
    printf '%s\n' "$SLIPSTREAM_CODESIGN_IDENTITY"
    return
  fi

  local identities
  identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"

  local dev_id
  dev_id="$(printf '%s\n' "$identities" | awk -F'"' '/Developer ID Application:/ {print $2; exit}')"
  if [[ -n "$dev_id" ]]; then
    printf '%s\n' "$dev_id"
    return
  fi

  local apple_dev
  apple_dev="$(printf '%s\n' "$identities" | awk -F'"' '/Apple Development:/ {print $2; exit}')"
  if [[ -n "$apple_dev" ]]; then
    printf '%s\n' "$apple_dev"
    return
  fi

  printf '%s\n' "-"
}

SIGN_IDENTITY="$(resolve_signing_identity)"

sign_item() {
  local target="$1"
  if [[ "$SIGN_IDENTITY" == Developer\ ID\ Application:* ]]; then
    codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$target"
  else
    codesign --force --sign "$SIGN_IDENTITY" "$target"
  fi
}

echo "==> Bottom-up code signing ${APP_DIR} with identity: ${SIGN_IDENTITY}..."

# 1. Sign nested frameworks, libraries, helpers, XPC services, and login items deepest-first if present.
NESTED_DIRS=(
  "$APP_DIR/Contents/Frameworks"
  "$APP_DIR/Contents/PlugIns"
  "$APP_DIR/Contents/Helpers"
  "$APP_DIR/Contents/XPCServices"
  "$APP_DIR/Contents/Library"
)

for dir in "${NESTED_DIRS[@]}"; do
  if [[ -d "$dir" ]]; then
    while IFS= read -r nested; do
      [[ -n "$nested" ]] || continue
      sign_item "$nested"
    done < <(
      find "$dir" -depth \( \
        -name "*.dylib" -o \
        -name "*.so" -o \
        -name "*.framework" -o \
        -name "*.xpc" -o \
        -name "*.appex" -o \
        -name "*.app" -o \
        \( -type f -perm +0111 \) \
      \) 2>/dev/null
    )
  fi
done

# 2. Sign the main executable.
sign_item "$APP_DIR/Contents/MacOS/${APP_NAME}"

# 3. Sign the outer .app bundle.
sign_item "$APP_DIR"

echo "==> Verifying code signature..."
codesign --verify --strict --verbose=2 "$APP_DIR"

if [[ "$INSTALL" -eq 1 ]]; then
  echo "==> Installing to ${INSTALL_PATH}..."
  rm -rf "$INSTALL_PATH"
  ditto "$APP_DIR" "$INSTALL_PATH"
  codesign --verify --strict "$INSTALL_PATH"
  echo "Installed: ${INSTALL_PATH}"
  echo "==> Done! Launch with: open \"${INSTALL_PATH}\""
else
  echo "==> Done! Built bundle at: ${APP_DIR}"
fi
