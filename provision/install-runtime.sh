#!/usr/bin/env bash
# Ubuntu 24.04 runtime installer and OS hardener for cloud-ai-browser on GCP Compute Engine.
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

SANDBOX_USER="${SANDBOX_USER:-sandbox}"
TOKEN_VAULT_USER="${TOKEN_VAULT_USER:-agy-vault}"
INSTALL_ANTIGRAVITY_APP="${INSTALL_ANTIGRAVITY_APP:-true}"
INSTALL_ANTIGRAVITY_CLI="${INSTALL_ANTIGRAVITY_CLI:-true}"
INSTALL_CHROME="${INSTALL_CHROME:-true}"

log() {
  printf '[install-runtime] %s\n' "$*"
}

if [[ "${EUID}" -ne 0 ]]; then
  echo "Please run as root (e.g. sudo $0)" >&2
  exit 1
fi

ARCH="$(dpkg --print-architecture)"
log "Detected architecture: ${ARCH}"

log "Updating apt and installing base packages + lightweight desktop + security tooling..."
apt-get update
apt-get install -y --no-install-recommends \
  apt-listchanges \
  bubblewrap \
  ca-certificates \
  curl \
  dbus-x11 \
  dnsmasq \
  fonts-dejavu-core \
  fonts-liberation \
  fonts-noto-color-emoji \
  git \
  gnupg \
  golang-go \
  iproute2 \
  jq \
  libnss3-tools \
  nftables \
  openbox \
  procps \
  sudo \
  unattended-upgrades \
  unzip \
  x11-utils \
  x11vnc \
  xauth \
  xdg-utils \
  xterm \
  xvfb

# Create an UNPRIVILEGED sandbox runtime user (zero sudo, zero SSH login).
# Admin operations run via GCP OS Login IAM identities instead of SANDBOX_USER.
if ! id -u "${SANDBOX_USER}" >/dev/null 2>&1; then
  log "Creating unprivileged user '${SANDBOX_USER}'..."
  useradd -m -s /bin/bash "${SANDBOX_USER}"
fi
for priv_group in sudo adm docker lxd; do
  if getent group "${priv_group}" >/dev/null 2>&1; then
    gpasswd -d "${SANDBOX_USER}" "${priv_group}" >/dev/null 2>&1 || true
  fi
done
rm -f "/etc/sudoers.d/${SANDBOX_USER}"
passwd -l "${SANDBOX_USER}" >/dev/null 2>&1 || true

# Create a separate unprivileged system user for the OAuth Token-Vault Forward Proxy.
# Keeping real Google OAuth tokens in this separate UID prevents SANDBOX_USER from
# reading or exfiltrating credentials even under autonomous Turbo mode.
if ! id -u "${TOKEN_VAULT_USER}" >/dev/null 2>&1; then
  log "Creating dedicated system user '${TOKEN_VAULT_USER}' for Token-Vault Proxy..."
  useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "${TOKEN_VAULT_USER}"
fi
passwd -l "${TOKEN_VAULT_USER}" >/dev/null 2>&1 || true

SANDBOX_HOME="$(getent passwd "${SANDBOX_USER}" | cut -d: -f6)"
chmod 0700 "${SANDBOX_HOME}"

# Harden sshd: block SANDBOX_USER and TOKEN_VAULT_USER SSH logins, disable agent/X11 forwarding, allow local -L only
log "Configuring sshd hardening drop-in..."
install -d -m 0755 -o root -g root /etc/ssh/sshd_config.d
cat > /etc/ssh/sshd_config.d/99-cloud-ai-browser.conf <<EOF
# Managed by cloud-ai-browser: separate OS Login admin SSH from unprivileged runtime users.
PermitRootLogin no
DenyUsers ${SANDBOX_USER} ${TOKEN_VAULT_USER}
AllowAgentForwarding no
X11Forwarding no
AllowTcpForwarding local
EOF
chmod 0644 /etc/ssh/sshd_config.d/99-cloud-ai-browser.conf
if sshd -t 2>/dev/null; then
  systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true
fi

# Install Node.js 22 LTS (required for npx / chrome-devtools-mcp used by `agy /browser`)
if ! command -v node >/dev/null 2>&1 || [[ "$(node -v | sed 's/^v//' | cut -d. -f1)" -lt 20 ]]; then
  log "Installing Node.js 22 LTS..."
  install -d -m 0755 -o root -g root /etc/apt/keyrings
  curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
    | gpg --dearmor --yes -o /etc/apt/keyrings/nodesource.gpg
  chmod 0644 /etc/apt/keyrings/nodesource.gpg
  echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_22.x nodistro main" \
    > /etc/apt/sources.list.d/nodesource.list
  apt-get update
  apt-get install -y --no-install-recommends nodejs
fi

# Install Google Chrome via Google's GPG-signed APT repository (verifies initial install & enables auto-updates)
if [[ "${INSTALL_CHROME}" == "true" ]] && ! command -v google-chrome-stable >/dev/null 2>&1; then
  log "Installing Google Chrome (${ARCH}) via GPG-signed APT repository..."
  install -d -m 0755 -o root -g root /etc/apt/keyrings
  curl -fsSL https://dl.google.com/linux/linux_signing_key.pub \
    | gpg --dearmor --yes -o /etc/apt/keyrings/google-chrome.gpg
  chmod 0644 /etc/apt/keyrings/google-chrome.gpg
  if [[ "${ARCH}" == "amd64" ]]; then
    echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/google-chrome.gpg] https://dl.google.com/linux/chrome/deb/ stable main" \
      > /etc/apt/sources.list.d/google-chrome.list
    apt-get update
    apt-get install -y google-chrome-stable
  else
    CHROME_TMP="$(mktemp -d /tmp/chrome-install.XXXXXX)"
    curl -fsSL "https://dl.google.com/linux/direct/google-chrome-stable_current_${ARCH}.deb" -o "${CHROME_TMP}/chrome.deb"
    apt-get install -y "${CHROME_TMP}/chrome.deb"
    rm -rf "${CHROME_TMP}"
  fi
fi

# Install Google Antigravity App via official GPG-signed APT repository
if [[ "${INSTALL_ANTIGRAVITY_APP}" == "true" ]] && ! command -v antigravity-app >/dev/null 2>&1; then
  log "Installing Google Antigravity App..."
  install -d -m 0755 -o root -g root /etc/apt/keyrings
  curl -fsSL https://us-central1-apt.pkg.dev/doc/repo-signing-key.gpg \
    | gpg --dearmor --yes -o /etc/apt/keyrings/antigravity-repo-key.gpg
  chmod 0644 /etc/apt/keyrings/antigravity-repo-key.gpg
  echo "deb [signed-by=/etc/apt/keyrings/antigravity-repo-key.gpg] https://us-central1-apt.pkg.dev/projects/antigravity-auto-updater-dev/ antigravity-app-debian main" \
    > /etc/apt/sources.list.d/antigravity-app.list
  apt-get update
  apt-get install -y antigravity-app
fi

# Ensure Ubuntu 24.04 AppArmor allows unprivileged user namespaces for antigravity-app
# so Electron's Chromium sandbox and Antigravity's Linux terminal sandbox work cleanly.
if command -v antigravity-app >/dev/null 2>&1 && command -v apparmor_parser >/dev/null 2>&1 && [[ -d /etc/apparmor.d ]]; then
  AG_BIN="$(readlink -f "$(command -v antigravity-app)")"
  if [[ -x "${AG_BIN}" ]] && [[ ! -f /etc/apparmor.d/antigravity-app ]]; then
    log "Adding Ubuntu 24.04 AppArmor userns profile for ${AG_BIN}..."
    cat > /etc/apparmor.d/antigravity-app <<EOF
abi <abi/4.0>,
include <tunables/global>

profile antigravity-app "${AG_BIN}" flags=(unconfined) {
  userns,
  include if exists <local/antigravity-app>
}
EOF
    chmod 0644 /etc/apparmor.d/antigravity-app
    apparmor_parser -r /etc/apparmor.d/antigravity-app || true
  fi
fi

# Install Google Antigravity CLI (`agy`) for SANDBOX_USER
if [[ "${INSTALL_ANTIGRAVITY_CLI}" == "true" ]] && [[ ! -x "${SANDBOX_HOME}/.local/bin/agy" ]]; then
  log "Installing Google Antigravity CLI (agy) for '${SANDBOX_USER}'..."
  AGY_TMP="$(mktemp /tmp/agy-install.XXXXXX.sh)"
  curl -fsSL https://antigravity.google/cli/install.sh -o "${AGY_TMP}"
  chmod 0644 "${AGY_TMP}"
  sudo -u "${SANDBOX_USER}" -H bash "${AGY_TMP}"
  rm -f "${AGY_TMP}"
  # Ensure ~/.local/bin is on PATH for login and non-login shells
  if ! sudo -u "${SANDBOX_USER}" grep -q 'HOME/.local/bin' "${SANDBOX_HOME}/.bashrc" 2>/dev/null; then
    # shellcheck disable=SC2016
    sudo -u "${SANDBOX_USER}" tee -a "${SANDBOX_HOME}/.bashrc" >/dev/null <<< 'export PATH="$HOME/.local/bin:$PATH"'
  fi
fi

# Configure automatic security & browser updates (Ubuntu security, Google Chrome, Antigravity App)
log "Configuring unattended-upgrades for Ubuntu security, Chrome, and Antigravity..."
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
cat > /etc/apt/apt.conf.d/50unattended-upgrades-cloud-ai-browser <<'EOF'
Unattended-Upgrade::Origins-Pattern {
        "origin=Ubuntu,codename=${distro_codename}-security";
        "origin=Google LLC,label=Google";
        "site=us-central1-apt.pkg.dev";
};
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
EOF
chmod 0644 /etc/apt/apt.conf.d/20auto-upgrades /etc/apt/apt.conf.d/50unattended-upgrades-cloud-ai-browser
systemctl enable --now unattended-upgrades 2>/dev/null || true

# Install Openbox right-click menu cleanly as SANDBOX_USER
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f "${SCRIPT_DIR}/openbox-menu.xml" ]]; then
  sudo -u "${SANDBOX_USER}" mkdir -p "${SANDBOX_HOME}/.config/openbox"
  sudo -u "${SANDBOX_USER}" cp "${SCRIPT_DIR}/openbox-menu.xml" "${SANDBOX_HOME}/.config/openbox/menu.xml"
  sudo -u "${SANDBOX_USER}" chmod 0600 "${SANDBOX_HOME}/.config/openbox/menu.xml"
fi

# Clean apt caches to keep VM disk lean
apt-get clean
rm -rf /var/lib/apt/lists/*

log "Runtime installation complete."
