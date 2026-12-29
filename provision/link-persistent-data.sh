#!/usr/bin/env bash
# Ensures persistent /data directories exist with restrictive 0700 permissions
# and are symlinked into SANDBOX_USER's home without operating as root on
# user-writable paths (preventing symlink/TOCTOU escalation).
set -euo pipefail

SANDBOX_USER="${SANDBOX_USER:-sandbox}"
DATA_DIR="${DATA_DIR:-/data}"
SANDBOX_HOME="$(getent passwd "${SANDBOX_USER}" | cut -d: -f6)"

if [[ "${EUID}" -ne 0 ]]; then
  echo "Please run as root (e.g. sudo $0)" >&2
  exit 1
fi

# Ensure top-level /data exists (root-owned, traversable) and subdirectories are 0700 SANDBOX_USER
install -d -m 0755 -o root -g root "${DATA_DIR}"
for sub in gemini chrome-profile antigravity-config antigravity-local-share downloads workspace pki-nssdb; do
  target="${DATA_DIR}/${sub}"
  if [[ -L "${target}" ]]; then
    echo "Refusing to operate on symlinked data directory: ${target}" >&2
    exit 1
  fi
  install -d -m 0700 -o "${SANDBOX_USER}" -g "${SANDBOX_USER}" "${target}"
done

# Perform all operations inside SANDBOX_HOME strictly as SANDBOX_USER (never as root)
sudo -u "${SANDBOX_USER}" -H bash -euo pipefail -s -- "${DATA_DIR}" "${SANDBOX_HOME}" <<'EOF'
DATA_DIR="$1"
SANDBOX_HOME="$2"

mkdir -p "${SANDBOX_HOME}/.config" "${SANDBOX_HOME}/.local/share" "${SANDBOX_HOME}/.pki"
chmod 0700 "${SANDBOX_HOME}" "${SANDBOX_HOME}/.config" "${SANDBOX_HOME}/.local" "${SANDBOX_HOME}/.local/share" "${SANDBOX_HOME}/.pki"

link_dir() {
  local target="$1"
  local link_path="$2"

  if [[ -L "${link_path}" ]]; then
    if [[ "$(readlink "${link_path}")" == "${target}" ]]; then
      return 0
    fi
    rm -f "${link_path}"
  elif [[ -d "${link_path}" ]]; then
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
link_dir "${DATA_DIR}/pki-nssdb" "${SANDBOX_HOME}/.pki/nssdb"
EOF
