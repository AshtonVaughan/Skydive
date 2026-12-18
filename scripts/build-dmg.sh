#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="Slipstream"
VERSION="${SLIPSTREAM_VERSION:-1.0.0}"
DIST_DIR="$ROOT/dist"
APP_DIR="$DIST_DIR/${APP_NAME}.app"

usage() {
  cat <<'EOF'
Usage: ./scripts/build-dmg.sh [--version <semver>]

Builds dist/Slipstream-<version>-arm64.dmg and its .sha256 checksum.

Options:
  --version <ver>   Release version (default: $SLIPSTREAM_VERSION or 1.0.0)
  -h, --help        Show this help message

Environment:
  SLIPSTREAM_VERSION            Override app/DMG version
  SLIPSTREAM_BUILD_NUMBER       Override CFBundleVersion passed to build-app.sh
  SLIPSTREAM_CODESIGN_IDENTITY  Code-signing identity; Developer ID Application signs the DMG
  SLIPSTREAM_NOTARY_PROFILE     Keychain profile for `xcrun notarytool submit --wait`
                                (requires a Developer ID Application signing identity)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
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

DMG_NAME="${APP_NAME}-${VERSION}-arm64.dmg"
DMG_PATH="$DIST_DIR/$DMG_NAME"
SHA_PATH="${DMG_PATH}.sha256"

echo "==> Building ${APP_NAME}.app (${VERSION}) without installing..."
"$ROOT/scripts/build-app.sh" --no-install --version "$VERSION"

echo "==> Verifying ${APP_DIR} signature..."
codesign --verify --strict --verbose=2 "$APP_DIR"

STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/slipstream-dmg.XXXXXX")"
cleanup() {
  rm -rf "$STAGE_DIR"
}
trap cleanup EXIT

echo "==> Staging DMG contents..."
ditto "$APP_DIR" "$STAGE_DIR/${APP_NAME}.app"
ln -s /Applications "$STAGE_DIR/Applications"

echo "==> Creating compressed UDZO disk image: ${DMG_PATH}..."
rm -f "$DMG_PATH" "$SHA_PATH"
hdiutil create \
  -volname "${APP_NAME} ${VERSION}" \
  -srcfolder "$STAGE_DIR" \
  -ov \
  -format UDZO \
  "$DMG_PATH"

SIGN_IDENTITY="${SLIPSTREAM_CODESIGN_IDENTITY:-}"
if [[ "$SIGN_IDENTITY" == Developer\ ID\ Application:* ]]; then
  echo "==> Signing DMG with Developer ID identity: ${SIGN_IDENTITY}..."
  codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG_PATH"
  codesign --verify --verbose=2 "$DMG_PATH"

  if [[ -n "${SLIPSTREAM_NOTARY_PROFILE:-}" ]]; then
    echo "==> Submitting DMG for notarization (profile: ${SLIPSTREAM_NOTARY_PROFILE})..."
    xcrun notarytool submit "$DMG_PATH" \
      --keychain-profile "$SLIPSTREAM_NOTARY_PROFILE" \
      --wait

    echo "==> Stapling notarization tickets to ${APP_DIR} and ${DMG_PATH}..."
    xcrun stapler staple "$APP_DIR"
    xcrun stapler staple "$DMG_PATH"

    echo "==> Assessing Gatekeeper status (spctl)..."
    spctl --assess --type exec -v "$APP_DIR"
    spctl --assess --type open --context context:primary-signature -v "$DMG_PATH"
  else
    echo "==> Note: SLIPSTREAM_NOTARY_PROFILE not set; skipping notarization & stapling."
  fi
else
  echo "==> Note: SLIPSTREAM_CODESIGN_IDENTITY is not a Developer ID Application identity; skipping DMG signing/notarization."
fi

echo "==> Generating SHA-256 checksum..."
(
  cd "$DIST_DIR"
  shasum -a 256 "$DMG_NAME" > "$(basename "$SHA_PATH")"
)

SHA_VALUE="$(awk '{print $1}' "$SHA_PATH")"
SIZE_BYTES="$(stat -f '%z' "$DMG_PATH")"
SIZE_MB="$(awk -v b="$SIZE_BYTES" 'BEGIN { printf "%.2f", b / 1048576 }')"

echo ""
echo "==> Release DMG ready:"
echo "    Path:    ${DMG_PATH}"
echo "    Size:    ${SIZE_MB} MB"
echo "    SHA-256: ${SHA_VALUE}"
echo "    Digest:  ${SHA_PATH}"
