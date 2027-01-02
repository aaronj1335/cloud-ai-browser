#!/usr/bin/env bash
# Builds and configures the root/service-isolated Antigravity Token-Vault
# Forward Proxy (dedicated agy-vault UID, local CA trust, /etc/profile.d hook,
# and systemd units).
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Please run as root (e.g. sudo $0)" >&2
  exit 1
fi

export SANDBOX_USER="${SANDBOX_USER:-sandbox}"
export TOKEN_VAULT_USER="${TOKEN_VAULT_USER:-agy-vault}"
ENABLE_TOKEN_VAULT="${ENABLE_TOKEN_VAULT:-true}"
TOKEN_VAULT_PORT="${TOKEN_VAULT_PORT:-8888}"
export DATA_DIR="${DATA_DIR:-/data}"
PROXY_SRC_DIR="${PROXY_SRC_DIR:-/opt/cloud-ai-browser/proxy}"
VAULT_BIN="/usr/local/bin/agy-token-vault"
PROFILE_SCRIPT="/etc/profile.d/cloud-ai-browser-proxy.sh"
REBUILD="false"

for arg in "$@"; do
  case "${arg}" in
    --rebuild)
      REBUILD="true"
      ;;
  esac
done

log() {
  printf '[configure-token-vault] %s\n' "$*"
}

if ! [[ "${TOKEN_VAULT_PORT}" =~ ^[0-9]+$ ]] || [[ "${TOKEN_VAULT_PORT}" -lt 1024 ]] || [[ "${TOKEN_VAULT_PORT}" -gt 65535 ]]; then
  echo "Error: TOKEN_VAULT_PORT '${TOKEN_VAULT_PORT}' must be between 1024 and 65535." >&2
  exit 1
fi

# Create dedicated unprivileged system user for the token vault (zero sudo, zero shell, zero SSH)
if ! id -u "${TOKEN_VAULT_USER}" >/dev/null 2>&1; then
  log "Creating dedicated system user '${TOKEN_VAULT_USER}'..."
  useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "${TOKEN_VAULT_USER}"
fi
passwd -l "${TOKEN_VAULT_USER}" >/dev/null 2>&1 || true

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ "${ENABLE_TOKEN_VAULT,,}" != "true" ]]; then
  log "ENABLE_TOKEN_VAULT is false; disabling token-vault proxy services and sandbox proxy profile."
  rm -f "${PROFILE_SCRIPT}"
  systemctl disable --now agy-token-vault.service agy-token-vault-init.service 2>/dev/null || true
  exit 0
fi

# Build the zero-dependency Go binary offline (GOPROXY=off) if missing or --rebuild requested
if [[ ! -x "${VAULT_BIN}" ]] || [[ "${REBUILD}" == "true" ]]; then
  if [[ ! -f "${PROXY_SRC_DIR}/go.mod" ]]; then
    echo "Error: proxy Go source not found at ${PROXY_SRC_DIR}." >&2
    exit 1
  fi
  if ! command -v go >/dev/null 2>&1; then
    echo "Error: 'go' compiler not found (install golang-go via install-runtime.sh)." >&2
    exit 1
  fi

  log "Building zero-dependency agy-token-vault binary from ${PROXY_SRC_DIR}..."
  BUILD_TMP="$(mktemp -d /tmp/agy-token-vault-build.XXXXXX)"
  trap 'rm -rf "${BUILD_TMP}"' EXIT
  (
    cd "${PROXY_SRC_DIR}"
    env \
      GOPROXY=off \
      CGO_ENABLED=0 \
      GOCACHE="${BUILD_TMP}/gocache" \
      GOPATH="${BUILD_TMP}/gopath" \
      go build -trimpath -o "${BUILD_TMP}/agy-token-vault" ./cmd/agy-token-vault
  )
  install -m 0755 -o root -g root "${BUILD_TMP}/agy-token-vault" "${VAULT_BIN}"
  rm -rf "${BUILD_TMP}"
  trap - EXIT
  log "Installed ${VAULT_BIN} (0755 root:root)."
fi

# Initialize local CA and sync ONLY the public CA cert to system, MDM, and sandbox NSS DB
"${SCRIPT_DIR}/sync-token-vault-ca.sh"

# Export proxy & CA environment variables strictly for SANDBOX_USER interactive/login shells
# (covers agy CLI sessions without affecting root or OS Login admin sessions).
TMP_PROFILE="$(mktemp /etc/profile.d/cloud-ai-browser-proxy.sh.XXXXXX)"
cat > "${TMP_PROFILE}" <<EOF
# Managed by cloud-ai-browser: route SANDBOX_USER shells (agy CLI) through Token-Vault Proxy.
if [ "\$(id -un 2>/dev/null)" = "${SANDBOX_USER}" ]; then
  export HTTP_PROXY="http://127.0.0.1:${TOKEN_VAULT_PORT}"
  export HTTPS_PROXY="http://127.0.0.1:${TOKEN_VAULT_PORT}"
  export ALL_PROXY="http://127.0.0.1:${TOKEN_VAULT_PORT}"
  export http_proxy="http://127.0.0.1:${TOKEN_VAULT_PORT}"
  export https_proxy="http://127.0.0.1:${TOKEN_VAULT_PORT}"
  export NO_PROXY="127.0.0.1,localhost,::1"
  export no_proxy="127.0.0.1,localhost,::1"
  export AGY_LLM_GATEWAY_PROXY_URL="http://127.0.0.1:${TOKEN_VAULT_PORT}"
  export AGY_CA_CERT="/etc/antigravity/token-vault-ca-bundle.pem"
  export AGY_LLM_GATEWAY_CA_CERT="/etc/antigravity/token-vault-ca-bundle.pem"
  export SSL_CERT_FILE="/etc/antigravity/token-vault-ca-bundle.pem"
  export NODE_EXTRA_CA_CERTS="/etc/antigravity/token-vault-ca.pem"
  export NODE_USE_SYSTEM_CA="1"
fi
EOF
install -m 0644 -o root -g root "${TMP_PROFILE}" "${PROFILE_SCRIPT}"
rm -f "${TMP_PROFILE}"

log "Token-Vault proxy binary, CA trust, and sandbox profile configured (port ${TOKEN_VAULT_PORT})."
