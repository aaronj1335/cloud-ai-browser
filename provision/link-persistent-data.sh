#!/usr/bin/env bash
# Ensures persistent /data directories exist and are symlinked into SANDBOX_USER's home.
# Keeps browser cookies, Antigravity state, and Tailscale identity cleanly isolated in /data
# for zero-friction stop/start and restic backup/restore across cloud providers.
set -euo pipefail

SANDBOX_USER="${SANDBOX_USER:-sandbox}"
DATA_DIR="${DATA_DIR:-/data}"
SANDBOX_HOME="$(getent passwd "${SANDBOX_USER}" | cut -d: -f6)"

mkdir -p \
  "${DATA_DIR}/gemini" \
  "${DATA_DIR}/chrome-profile" \
  "${DATA_DIR}/antigravity-config" \
  "${DATA_DIR}/antigravity-local-share" \
  "${DATA_DIR}/downloads" \
  "${DATA_DIR}/workspace" \
  "${SANDBOX_HOME}/.config" \
  "${SANDBOX_HOME}/.local/share"

link_dir() {
  local target="$1"
  local link_path="$2"

  if [[ -L "${link_path}" ]]; then
    return 0
  fi

  if [[ -d "${link_path}" ]]; then
    # Preserve any existing files before replacing with symlink
    cp -an "${link_path}/." "${target}/" 2>/dev/null || true
    rm -rf "${link_path}"
  fi

  ln -s "${target}" "${link_path}"
}

link_dir "${DATA_DIR}/gemini" "${SANDBOX_HOME}/.gemini"
link_dir "${DATA_DIR}/chrome-profile" "${SANDBOX_HOME}/.config/google-chrome"
link_dir "${DATA_DIR}/antigravity-config" "${SANDBOX_HOME}/.config/Antigravity"
link_dir "${DATA_DIR}/antigravity-local-share" "${SANDBOX_HOME}/.local/share/Antigravity"
link_dir "${DATA_DIR}/downloads" "${SANDBOX_HOME}/Downloads"
link_dir "${DATA_DIR}/workspace" "${SANDBOX_HOME}/workspace"

chown -R "${SANDBOX_USER}:${SANDBOX_USER}" \
  "${DATA_DIR}/gemini" \
  "${DATA_DIR}/chrome-profile" \
  "${DATA_DIR}/antigravity-config" \
  "${DATA_DIR}/antigravity-local-share" \
  "${DATA_DIR}/downloads" \
  "${DATA_DIR}/workspace" \
  "${SANDBOX_HOME}/.config" \
  "${SANDBOX_HOME}/.local"
