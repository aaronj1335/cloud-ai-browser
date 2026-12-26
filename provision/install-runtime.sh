#!/usr/bin/env bash
# Provider-agnostic Ubuntu 24.04 runtime installer for cloud-ai-browser.
# Works identically on GCP Compute Engine, Fly.io Docker builds, or any Linux VM/mini PC.
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

SANDBOX_USER="${SANDBOX_USER:-sandbox}"
INSTALL_ANTIGRAVITY_APP="${INSTALL_ANTIGRAVITY_APP:-true}"
INSTALL_ANTIGRAVITY_CLI="${INSTALL_ANTIGRAVITY_CLI:-true}"
INSTALL_CHROME="${INSTALL_CHROME:-true}"
INSTALL_TAILSCALE="${INSTALL_TAILSCALE:-true}"

log() {
  printf '[install-runtime] %s\n' "$*"
}

if [[ "${EUID}" -ne 0 ]]; then
  echo "Please run as root (e.g. sudo $0)" >&2
  exit 1
fi

ARCH="$(dpkg --print-architecture)"
log "Detected architecture: ${ARCH}"

log "Updating apt and installing base packages + lightweight desktop (Xvfb, Openbox, x11vnc, noVNC)..."
apt-get update
apt-get install -y --no-install-recommends \
  ca-certificates \
  curl \
  dbus-x11 \
  fonts-dejavu-core \
  fonts-liberation \
  fonts-noto-color-emoji \
  git \
  gnupg \
  jq \
  novnc \
  openbox \
  procps \
  restic \
  sudo \
  supervisor \
  unzip \
  websockify \
  x11-utils \
  x11vnc \
  xdg-utils \
  xterm \
  xvfb

# Create non-root sandbox user if not present
if ! id -u "${SANDBOX_USER}" >/dev/null 2>&1; then
  log "Creating user '${SANDBOX_USER}'..."
  useradd -m -s /bin/bash -G sudo "${SANDBOX_USER}"
  echo "${SANDBOX_USER} ALL=(ALL) NOPASSWD:ALL" > "/etc/sudoers.d/${SANDBOX_USER}"
  chmod 0440 "/etc/sudoers.d/${SANDBOX_USER}"
fi

SANDBOX_HOME="$(getent passwd "${SANDBOX_USER}" | cut -d: -f6)"

# Install Node.js 22 LTS (required for npx / chrome-devtools-mcp used by `agy /browser`)
if ! command -v node >/dev/null 2>&1 || [[ "$(node -v | sed 's/^v//' | cut -d. -f1)" -lt 20 ]]; then
  log "Installing Node.js 22 LTS..."
  mkdir -p /etc/apt/keyrings
  curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
    | gpg --dearmor --yes -o /etc/apt/keyrings/nodesource.gpg
  echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_22.x nodistro main" \
    > /etc/apt/sources.list.d/nodesource.list
  apt-get update
  apt-get install -y --no-install-recommends nodejs
fi

# Install Google Chrome (official .deb supports both amd64 and arm64)
if [[ "${INSTALL_CHROME}" == "true" ]] && ! command -v google-chrome-stable >/dev/null 2>&1; then
  log "Installing Google Chrome (${ARCH})..."
  CHROME_DEB="/tmp/google-chrome-stable_${ARCH}.deb"
  curl -fsSL "https://dl.google.com/linux/direct/google-chrome-stable_current_${ARCH}.deb" -o "${CHROME_DEB}"
  apt-get install -y "${CHROME_DEB}"
  rm -f "${CHROME_DEB}"
fi

# Install Tailscale
if [[ "${INSTALL_TAILSCALE}" == "true" ]] && ! command -v tailscale >/dev/null 2>&1; then
  log "Installing Tailscale..."
  curl -fsSL https://tailscale.com/install.sh | sh
fi

# Install Google Antigravity App via official APT repository
if [[ "${INSTALL_ANTIGRAVITY_APP}" == "true" ]] && ! command -v antigravity-app >/dev/null 2>&1; then
  log "Installing Google Antigravity App..."
  mkdir -p /etc/apt/keyrings
  curl -fsSL https://us-central1-apt.pkg.dev/doc/repo-signing-key.gpg \
    | gpg --dearmor --yes -o /etc/apt/keyrings/antigravity-repo-key.gpg
  echo "deb [signed-by=/etc/apt/keyrings/antigravity-repo-key.gpg] https://us-central1-apt.pkg.dev/projects/antigravity-auto-updater-dev/ antigravity-app-debian main" \
    > /etc/apt/sources.list.d/antigravity-app.list
  apt-get update
  apt-get install -y antigravity-app
fi

# Install Google Antigravity CLI (`agy`) for SANDBOX_USER
if [[ "${INSTALL_ANTIGRAVITY_CLI}" == "true" ]] && [[ ! -x "${SANDBOX_HOME}/.local/bin/agy" ]]; then
  log "Installing Google Antigravity CLI (agy) for '${SANDBOX_USER}'..."
  su - "${SANDBOX_USER}" -c 'curl -fsSL https://antigravity.google/cli/install.sh | bash'
  # Ensure ~/.local/bin is on PATH for login and non-login shells
  if ! grep -q 'HOME/.local/bin' "${SANDBOX_HOME}/.bashrc" 2>/dev/null; then
    # shellcheck disable=SC2016
    printf '\nexport PATH="$HOME/.local/bin:$PATH"\n' >> "${SANDBOX_HOME}/.bashrc"
  fi
fi

# Install Openbox right-click menu if present alongside this script
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f "${SCRIPT_DIR}/openbox-menu.xml" ]]; then
  mkdir -p "${SANDBOX_HOME}/.config/openbox"
  cp "${SCRIPT_DIR}/openbox-menu.xml" "${SANDBOX_HOME}/.config/openbox/menu.xml"
  chown -R "${SANDBOX_USER}:${SANDBOX_USER}" "${SANDBOX_HOME}/.config/openbox"
fi

# Clean apt caches to keep container/VM images lean
apt-get clean
rm -rf /var/lib/apt/lists/*

log "Runtime installation complete."
