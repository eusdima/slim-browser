#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
LOCAL_BIN="${HOME}/.local/bin"
GEMINI_SKILLS_DIR="${HOME}/.gemini/config/skills"
AGENTS_SKILLS_DIR="${HOME}/.agents/skills"

mkdir -p "${LOCAL_BIN}"

echo "=== [1/4] Installing slim-browser (slim, slimd, SlimBrowser.app, Lightpanda) ==="
"${SCRIPT_DIR}/install.sh"

echo ""
echo "=== [2/4] Building & installing slim-term (slim-term, slim-termd) ==="
(
  cd "${ROOT_DIR}/slim-term"
  cargo build --release
)
SLIM_TERM_BIN="${ROOT_DIR}/slim-term/target/release/slim-term"
SLIM_TERMD_BIN="${ROOT_DIR}/slim-term/target/release/slim-termd"
if [[ ! -x "${SLIM_TERM_BIN}" || ! -x "${SLIM_TERMD_BIN}" ]]; then
  echo "[install-all] Error: slim-term release binaries not found in ${ROOT_DIR}/slim-term/target/release/" >&2
  exit 1
fi
ln -sf "${SLIM_TERM_BIN}" "${LOCAL_BIN}/slim-term"
ln -sf "${SLIM_TERMD_BIN}" "${LOCAL_BIN}/slim-termd"

echo ""
echo "=== [3/4] Building & installing slim-git ==="
(
  cd "${ROOT_DIR}/slim-git"
  cargo build --release
)
SLIM_GIT_BIN="${ROOT_DIR}/slim-git/target/release/slim-git"
if [[ ! -x "${SLIM_GIT_BIN}" ]]; then
  echo "[install-all] Error: slim-git release binary not found in ${ROOT_DIR}/slim-git/target/release/" >&2
  exit 1
fi
ln -sf "${SLIM_GIT_BIN}" "${LOCAL_BIN}/slim-git"

echo ""
echo "=== [4/4] Installing agent skills ==="
mkdir -p "${GEMINI_SKILLS_DIR}"
for skill_dir in "${ROOT_DIR}"/skills/*; do
  [[ -d "${skill_dir}" ]] || continue
  skill_name="$(basename "${skill_dir}")"
  rm -rf "${GEMINI_SKILLS_DIR:?}/${skill_name}"
  cp -R "${skill_dir}" "${GEMINI_SKILLS_DIR}/${skill_name}"
  echo "  Installed skill: ${GEMINI_SKILLS_DIR}/${skill_name}"
  if [[ -d "${AGENTS_SKILLS_DIR}" ]]; then
    rm -rf "${AGENTS_SKILLS_DIR:?}/${skill_name}"
    cp -R "${skill_dir}" "${AGENTS_SKILLS_DIR}/${skill_name}"
    echo "  Installed skill: ${AGENTS_SKILLS_DIR}/${skill_name}"
  fi
done

echo ""
echo "=== slim-tools installed successfully ==="
echo "Binaries in ${LOCAL_BIN}:"
echo "  slim       -> ${LOCAL_BIN}/slim"
echo "  slimd      -> ${LOCAL_BIN}/slimd"
echo "  slim-term  -> ${LOCAL_BIN}/slim-term"
echo "  slim-termd -> ${LOCAL_BIN}/slim-termd"
echo "  slim-git   -> ${LOCAL_BIN}/slim-git"
echo "App Bundle:"
echo "  ${HOME}/Applications/SlimBrowser.app"

case ":${PATH}:" in
  *":${LOCAL_BIN}:"*) ;;
  *)
    echo ""
    echo "Note: Add ~/.local/bin to your PATH:"
    echo "  export PATH=\"\$HOME/.local/bin:\$PATH\""
    ;;
esac

echo ""
echo "=== Unified MCP configuration (${ROOT_DIR}/mcp-config.json) ==="
cat "${ROOT_DIR}/mcp-config.json"
