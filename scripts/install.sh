#!/usr/bin/env bash
set -euo pipefail

APP_NAME="Slipstream"
INSTALL_PATH="/Applications/${APP_NAME}.app"
REPO="${SLIPSTREAM_REPO:-AshtonVaughan/Slipstream}"
REQUESTED_VERSION="${SLIPSTREAM_VERSION:-}"
FORCE_SOURCE="${SLIPSTREAM_FROM_SOURCE:-0}"

usage() {
  cat <<'EOF'
Slipstream macOS Apple Silicon Installer

Usage:
  curl -fsSL https://raw.githubusercontent.com/AshtonVaughan/Slipstream/main/scripts/install.sh | bash
  ./scripts/install.sh [--from-source] [--version <semver>]

Options:
  --from-source       Build and install from local checkout (or fresh git clone)
  --version <ver>     Install a specific GitHub Release version (e.g. 1.0.0)
  -h, --help          Show this help message

Environment:
  SLIPSTREAM_REPO         GitHub owner/repo (default: AshtonVaughan/Slipstream)
  SLIPSTREAM_VERSION      Specific release version to download
  SLIPSTREAM_FROM_SOURCE  Set to 1 to build from source instead of downloading a DMG
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --from-source)
      FORCE_SOURCE=1
      shift
      ;;
    --version)
      if [[ $# -lt 2 || -z "${2:-}" || "$2" == --* ]]; then
        echo "Error: --version requires a version value (e.g. 1.0.0)" >&2
        exit 2
      fi
      REQUESTED_VERSION="$2"
      shift 2
      ;;
    --version=*)
      REQUESTED_VERSION="${1#--version=}"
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

# 1. Verify macOS Apple Silicon
OS_NAME="$(uname -s)"
ARCH_NAME="$(uname -m)"
if [[ "$OS_NAME" != "Darwin" ]]; then
  echo "Error: Slipstream requires macOS (detected: ${OS_NAME})." >&2
  exit 1
fi
if [[ "$ARCH_NAME" != "arm64" ]]; then
  echo "Error: Slipstream requires Apple Silicon (arm64); detected: ${ARCH_NAME}." >&2
  exit 1
fi

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/slipstream-install.XXXXXX")"
MOUNT_DIR=""
cleanup() {
  if [[ -n "$MOUNT_DIR" && -d "$MOUNT_DIR" ]]; then
    hdiutil detach "$MOUNT_DIR" -quiet 2>/dev/null || true
  fi
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT

copy_to_applications() {
  local src_app="$1"
  if [[ -w "/Applications" && ( ! -e "$INSTALL_PATH" || -w "$INSTALL_PATH" ) ]]; then
    rm -rf "$INSTALL_PATH"
    ditto "$src_app" "$INSTALL_PATH"
  else
    echo "==> Administrator permission required to write ${INSTALL_PATH}..."
    sudo rm -rf "$INSTALL_PATH"
    sudo ditto "$src_app" "$INSTALL_PATH"
  fi
}

install_from_dmg() {
  local dmg_url=""
  local sha_url=""
  local api_url

  if [[ -n "$REQUESTED_VERSION" ]]; then
    local tag="$REQUESTED_VERSION"
    [[ "$tag" == v* ]] || tag="v${tag}"
    api_url="https://api.github.com/repos/${REPO}/releases/tags/${tag}"
  else
    api_url="https://api.github.com/repos/${REPO}/releases/latest"
  fi

  local release_json=""
  if release_json="$(curl -fsSL -H "Accept: application/vnd.github+json" "$api_url" 2>/dev/null)"; then
    dmg_url="$(printf '%s' "$release_json" | sed -n 's/.*"browser_download_url"[[:space:]]*:[[:space:]]*"\([^"]*arm64\.dmg\)".*/\1/p' | head -n 1)"
    sha_url="$(printf '%s' "$release_json" | sed -n 's/.*"browser_download_url"[[:space:]]*:[[:space:]]*"\([^"]*arm64\.dmg\.sha256\)".*/\1/p' | head -n 1)"
  fi

  if [[ -z "$dmg_url" && -n "$REQUESTED_VERSION" ]]; then
    local ver="${REQUESTED_VERSION#v}"
    local candidate="https://github.com/${REPO}/releases/download/v${ver}/${APP_NAME}-${ver}-arm64.dmg"
    if curl -fsI "$candidate" >/dev/null 2>&1; then
      dmg_url="$candidate"
      if curl -fsI "${candidate}.sha256" >/dev/null 2>&1; then
        sha_url="${candidate}.sha256"
      fi
    fi
  fi

  if [[ -z "$dmg_url" ]]; then
    return 1
  fi

  local dmg_file="$TMP_ROOT/$(basename "$dmg_url")"
  echo "==> Downloading ${dmg_url}..."
  curl -fL --progress-bar "$dmg_url" -o "$dmg_file"

  if [[ -n "$sha_url" ]]; then
    local sha_file="${dmg_file}.sha256"
    echo "==> Verifying SHA-256 checksum..."
    curl -fsSL "$sha_url" -o "$sha_file"
    local expected actual
    expected="$(awk '{print $1}' "$sha_file")"
    actual="$(shasum -a 256 "$dmg_file" | awk '{print $1}')"
    if [[ -z "$expected" || "$expected" != "$actual" ]]; then
      echo "Error: SHA-256 mismatch!" >&2
      echo "  Expected: ${expected:-<empty>}" >&2
      echo "  Actual:   ${actual}" >&2
      exit 1
    fi
    echo "    Verified: ${actual}"
  else
    echo "==> Warning: No .sha256 checksum asset found for this release; skipping digest check."
  fi

  MOUNT_DIR="$TMP_ROOT/mount"
  mkdir -p "$MOUNT_DIR"
  echo "==> Mounting disk image..."
  hdiutil attach "$dmg_file" -nobrowse -readonly -mountpoint "$MOUNT_DIR" -quiet

  if [[ ! -d "$MOUNT_DIR/${APP_NAME}.app" ]]; then
    echo "Error: ${APP_NAME}.app not found inside downloaded DMG." >&2
    exit 1
  fi

  echo "==> Installing ${APP_NAME}.app to /Applications..."
  copy_to_applications "$MOUNT_DIR/${APP_NAME}.app"
  hdiutil detach "$MOUNT_DIR" -quiet
  MOUNT_DIR=""
  return 0
}

install_from_source() {
  if ! command -v swift >/dev/null 2>&1; then
    echo "Error: Swift toolchain not found. Install Xcode Command Line Tools with: xcode-select --install" >&2
    exit 1
  fi

  local repo_dir=""
  # Check if invoked from inside a local checkout
  local script_dir=""
  if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
    script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  fi

  if [[ -n "$script_dir" && -f "$script_dir/Package.swift" && -x "$script_dir/scripts/build-app.sh" ]]; then
    repo_dir="$script_dir"
  elif [[ -f "$PWD/Package.swift" && -x "$PWD/scripts/build-app.sh" ]]; then
    repo_dir="$PWD"
  else
    if ! command -v git >/dev/null 2>&1; then
      echo "Error: git is required to clone https://github.com/${REPO}.git" >&2
      exit 1
    fi
    repo_dir="$TMP_ROOT/Slipstream"
    echo "==> Cloning https://github.com/${REPO}.git..."
    git clone --depth 1 "https://github.com/${REPO}.git" "$repo_dir"
  fi

  echo "==> Building ${APP_NAME} from source in ${repo_dir}..."
  (
    cd "$repo_dir"
    swift build -c release
    if [[ -n "$REQUESTED_VERSION" ]]; then
      ./scripts/build-app.sh --version "${REQUESTED_VERSION#v}"
    else
      ./scripts/build-app.sh
    fi
  )
}

if [[ "$FORCE_SOURCE" -eq 1 ]]; then
  install_from_source
else
  if ! install_from_dmg; then
    echo "==> No published GitHub Release DMG found for ${REPO}; falling back to local source build..."
    install_from_source
  fi
fi

SLIPSTREAM_BIN="${INSTALL_PATH}/Contents/MacOS/${APP_NAME}"

echo ""
echo "==> ${APP_NAME} is installed at ${INSTALL_PATH}"
echo ""
echo "Next steps:"
echo "  1. Launch the floating HUD:"
echo "       open /Applications/${APP_NAME}.app"
echo "  2. Verify permissions, hardware, and credentials:"
echo "       ${SLIPSTREAM_BIN} doctor"
echo "  3. Connect Claude Code, Codex, Cursor, or Gemini CLI via MCP:"
echo "       ${SLIPSTREAM_BIN} mcp --print-config"
