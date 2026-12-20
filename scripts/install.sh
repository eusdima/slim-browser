#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
APP_SUPPORT_DIR="${HOME}/Library/Application Support/slim-browser"
APP_BUNDLE="${HOME}/Applications/SlimBrowser.app"
LOCAL_BIN="${HOME}/.local/bin"

echo "[slim-install] Building slim and slimd (release)..."
cd "${ROOT_DIR}"
swift build -c release

SLIM_BIN="${ROOT_DIR}/.build/release/slim"
SLIMD_BIN="${ROOT_DIR}/.build/release/slimd"

if [[ ! -x "${SLIM_BIN}" || ! -x "${SLIMD_BIN}" ]]; then
  echo "[slim-install] Error: release binaries not found in ${ROOT_DIR}/.build/release/" >&2
  exit 1
fi

# Ensure Lightpanda (Tier 1) is installed and copied to Application Support
if [[ ! -x "${ROOT_DIR}/bin/lightpanda" ]]; then
  echo "[slim-install] Downloading Lightpanda (Tier 1)..."
  "${SCRIPT_DIR}/install-lightpanda.sh"
fi

mkdir -p "${APP_SUPPORT_DIR}"
cp -f "${ROOT_DIR}/bin/lightpanda" "${APP_SUPPORT_DIR}/lightpanda"
chmod +x "${APP_SUPPORT_DIR}/lightpanda"
xattr -d com.apple.quarantine "${APP_SUPPORT_DIR}/lightpanda" 2>/dev/null || true

# Create ~/Applications/SlimBrowser.app bundle for native macOS notifications & takeover window
echo "[slim-install] Creating ${APP_BUNDLE}..."
mkdir -p "${APP_BUNDLE}/Contents/MacOS"
cp -f "${SLIMD_BIN}" "${APP_BUNDLE}/Contents/MacOS/slimd"
chmod +x "${APP_BUNDLE}/Contents/MacOS/slimd"

cat > "${APP_BUNDLE}/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>slimd</string>
    <key>CFBundleIdentifier</key>
    <string>com.slimtools.browser</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>SlimBrowser</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

# Symlink slim and slimd into ~/.local/bin/
mkdir -p "${LOCAL_BIN}"
ln -sf "${SLIM_BIN}" "${LOCAL_BIN}/slim"
ln -sf "${APP_BUNDLE}/Contents/MacOS/slimd" "${LOCAL_BIN}/slimd"

echo ""
echo "[slim-install] Installed successfully:"
echo "  CLI:        ${LOCAL_BIN}/slim -> ${SLIM_BIN}"
echo "  Daemon:     ${LOCAL_BIN}/slimd -> ${APP_BUNDLE}/Contents/MacOS/slimd"
echo "  App Bundle: ${APP_BUNDLE}"
echo "  Lightpanda: ${APP_SUPPORT_DIR}/lightpanda"

case ":${PATH}:" in
  *":${LOCAL_BIN}:"*) ;;
  *)
    echo ""
    echo "[slim-install] Note: Add ~/.local/bin to your PATH:"
    echo "  export PATH=\"\$HOME/.local/bin:\$PATH\""
    ;;
esac

echo ""
echo "MCP configuration snippet (paste into Claude Desktop / Cursor / Windsurf / Antigravity):"
cat <<'JSON'
{
  "mcpServers": {
    "slim-browser": {
      "command": "slim",
      "args": ["mcp"]
    }
  }
}
JSON
