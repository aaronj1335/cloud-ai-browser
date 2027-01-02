#!/usr/bin/env bash
# Installs root-owned system systemd units for the unprivileged SANDBOX_USER so
# the runtime user cannot tamper with its own service definitions or sandboxing.
set -euo pipefail

SANDBOX_USER="${SANDBOX_USER:-sandbox}"
TOKEN_VAULT_USER="${TOKEN_VAULT_USER:-agy-vault}"
ENABLE_TOKEN_VAULT="${ENABLE_TOKEN_VAULT:-true}"
ENABLE_CHROME_SERVICE="${ENABLE_CHROME_SERVICE:-false}"

log() {
  printf '[install-systemd-services] %s\n' "$*"
}

if [[ "${EUID}" -ne 0 ]]; then
  echo "Please run as root (e.g. sudo $0)" >&2
  exit 1
fi

SANDBOX_HOME="$(getent passwd "${SANDBOX_USER}" | cut -d: -f6)"
SANDBOX_UID="$(id -u "${SANDBOX_USER}")"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Enable lingering so /run/user/<SANDBOX_UID> and session D-Bus exist at boot
loginctl enable-linger "${SANDBOX_USER}"
systemctl start "user@${SANDBOX_UID}.service" 2>/dev/null || true
for _ in $(seq 1 20); do
  if [[ -d "/run/user/${SANDBOX_UID}" ]]; then
    break
  fi
  sleep 0.5
done

# Clean up any legacy user-writable systemd units if upgrading an existing VM
if [[ -d "${SANDBOX_HOME}/.config/systemd/user" ]]; then
  sudo -u "${SANDBOX_USER}" \
    XDG_RUNTIME_DIR="/run/user/${SANDBOX_UID}" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${SANDBOX_UID}/bus" \
    systemctl --user disable --now antigravity-app.service browser-chrome.service desktop-session.service \
    2>/dev/null || true
  sudo -u "${SANDBOX_USER}" rm -f \
    "${SANDBOX_HOME}/.config/systemd/user/antigravity-app.service" \
    "${SANDBOX_HOME}/.config/systemd/user/browser-chrome.service" \
    "${SANDBOX_HOME}/.config/systemd/user/desktop-session.service"
fi

render_unit() {
  local unit_name="$1"
  local src="${SCRIPT_DIR}/systemd/${unit_name}"
  local dst="/etc/systemd/system/${unit_name}"
  local tmp
  tmp="$(mktemp "/etc/systemd/system/${unit_name}.tmp.XXXXXX")"
  sed \
    -e "s|@SANDBOX_USER@|${SANDBOX_USER}|g" \
    -e "s|@SANDBOX_HOME@|${SANDBOX_HOME}|g" \
    -e "s|@SANDBOX_UID@|${SANDBOX_UID}|g" \
    -e "s|@TOKEN_VAULT_USER@|${TOKEN_VAULT_USER}|g" \
    "${src}" > "${tmp}"
  install -m 0644 -o root -g root "${tmp}" "${dst}"
  rm -f "${tmp}"
}

render_unit "agy-token-vault-init.service"
render_unit "agy-token-vault.service"
render_unit "desktop-session.service"
render_unit "browser-chrome.service"
render_unit "antigravity-app.service"

systemctl daemon-reload

if [[ "${ENABLE_TOKEN_VAULT,,}" == "true" ]]; then
  systemctl enable --now agy-token-vault-init.service
  systemctl enable --now agy-token-vault.service
else
  systemctl disable --now agy-token-vault.service agy-token-vault-init.service 2>/dev/null || true
fi

systemctl enable --now desktop-session.service
systemctl enable --now antigravity-app.service

if [[ "${ENABLE_CHROME_SERVICE,,}" == "true" ]]; then
  systemctl enable --now browser-chrome.service
  log "Enabled token-vault (${ENABLE_TOKEN_VAULT}), desktop-session, antigravity-app, and browser-chrome system services."
else
  systemctl disable --now browser-chrome.service 2>/dev/null || true
  log "Enabled token-vault (${ENABLE_TOKEN_VAULT}), desktop-session, and antigravity-app system services (browser-chrome left disabled by default)."
fi
