#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
BIN_DIR="${ROOT_DIR}/bin"
TARGET="${BIN_DIR}/lightpanda"

mkdir -p "${BIN_DIR}"

if [[ -x "${TARGET}" ]]; then
  echo "[install-lightpanda] Already installed at ${TARGET}"
  "${TARGET}" --version 2>/dev/null || true
  exit 0
fi

ARCH="$(uname -m)"
if [[ "${ARCH}" != "arm64" && "${ARCH}" != "aarch64" ]]; then
  echo "[install-lightpanda] Warning: expected Apple Silicon (arm64), detected ${ARCH}" >&2
fi

URL="https://github.com/lightpanda-io/browser/releases/download/nightly/lightpanda-aarch64-macos"
TMP_FILE="${TARGET}.tmp.$$"

echo "[install-lightpanda] Downloading ${URL} -> ${TARGET}..."
curl -fsSL --retry 3 --retry-delay 2 -o "${TMP_FILE}" "${URL}"
chmod +x "${TMP_FILE}"
mv -f "${TMP_FILE}" "${TARGET}"

# Clear macOS quarantine attribute if present
xattr -d com.apple.quarantine "${TARGET}" 2>/dev/null || true

echo "[install-lightpanda] Installed successfully at ${TARGET}"
"${TARGET}" --version 2>/dev/null || true
