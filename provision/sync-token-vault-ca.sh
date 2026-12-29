#!/usr/bin/env bash
# Initializes the Token-Vault local CA (if absent) as TOKEN_VAULT_USER and syncs
# ONLY the public CA certificate into root-owned Antigravity/system trust stores
# plus SANDBOX_USER's NSS DB (strictly as SANDBOX_USER, never as root on
# user-writable paths).
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Please run as root (e.g. sudo $0)" >&2
  exit 1
fi

if [[ -f /etc/cloud-ai-browser.env ]]; then
  set -a
  # shellcheck disable=SC1091
  source /etc/cloud-ai-browser.env
  set +a
fi

SANDBOX_USER="${SANDBOX_USER:-sandbox}"
TOKEN_VAULT_USER="${TOKEN_VAULT_USER:-agy-vault}"
DATA_DIR="${DATA_DIR:-/data}"
VAULT_DIR="${DATA_DIR}/token-vault"
CA_NICKNAME="cloud-ai-browser Token Vault Local CA"
CA_CERT_DST="/etc/antigravity/token-vault-ca.pem"
CA_BUNDLE_DST="/etc/antigravity/token-vault-ca-bundle.pem"
SYS_CA_DST="/usr/local/share/ca-certificates/agy-token-vault.crt"
VAULT_BIN="${VAULT_BIN:-/usr/local/bin/agy-token-vault}"

log() {
  printf '[sync-token-vault-ca] %s\n' "$*"
}

refuse_symlink() {
  local p="$1"
  if [[ -L "${p}" ]]; then
    echo "Error: refusing to operate on symlink: ${p}" >&2
    exit 1
  fi
}

refuse_symlink "${DATA_DIR}"
refuse_symlink "${VAULT_DIR}"
refuse_symlink "/etc/antigravity"
refuse_symlink "${CA_CERT_DST}"
refuse_symlink "${CA_BUNDLE_DST}"
refuse_symlink "${SYS_CA_DST}"

if ! id -u "${TOKEN_VAULT_USER}" >/dev/null 2>&1; then
  echo "Error: system user '${TOKEN_VAULT_USER}' does not exist." >&2
  exit 1
fi

if [[ ! -x "${VAULT_BIN}" ]]; then
  echo "Error: ${VAULT_BIN} is not installed or not executable." >&2
  exit 1
fi

# Ensure /data/token-vault is owned 0700 by TOKEN_VAULT_USER (inaccessible to SANDBOX_USER)
install -d -m 0755 -o root -g root "${DATA_DIR}"
install -d -m 0700 -o "${TOKEN_VAULT_USER}" -g "${TOKEN_VAULT_USER}" "${VAULT_DIR}"
chown "${TOKEN_VAULT_USER}:${TOKEN_VAULT_USER}" "${VAULT_DIR}"
chmod 0700 "${VAULT_DIR}"

# Generate or validate local CA strictly as TOKEN_VAULT_USER
sudo -u "${TOKEN_VAULT_USER}" "${VAULT_BIN}" --vault-dir "${VAULT_DIR}" --init-ca-only

CA_SRC="${VAULT_DIR}/ca-cert.pem"
refuse_symlink "${CA_SRC}"
if [[ ! -f "${CA_SRC}" ]]; then
  echo "Error: CA certificate missing at ${CA_SRC}." >&2
  exit 1
fi

# Publish ONLY the public root CA cert (never ca-key.pem) into root-owned paths
install -d -m 0755 -o root -g root /etc/antigravity
install -m 0644 -o root -g root "${CA_SRC}" "${CA_CERT_DST}"

install -d -m 0755 -o root -g root /usr/local/share/ca-certificates
install -m 0644 -o root -g root "${CA_SRC}" "${SYS_CA_DST}"

if command -v update-ca-certificates >/dev/null 2>&1; then
  update-ca-certificates >/dev/null
fi

# Build a combined PEM bundle (system root CAs + local Token-Vault CA) so clients
# whose SSL_CERT_FILE / caCertPath replaces the system pool still trust public websites.
TMP_BUNDLE="$(mktemp /etc/antigravity/token-vault-ca-bundle.pem.XXXXXX)"
trap 'rm -f "${TMP_BUNDLE}"' EXIT
if [[ -f /etc/ssl/certs/ca-certificates.crt ]]; then
  cat /etc/ssl/certs/ca-certificates.crt > "${TMP_BUNDLE}"
  if ! grep -Fq "$(sed -n '2p' "${CA_CERT_DST}")" "${TMP_BUNDLE}"; then
    printf '\n' >> "${TMP_BUNDLE}"
    cat "${CA_CERT_DST}" >> "${TMP_BUNDLE}"
  fi
else
  cat "${CA_CERT_DST}" > "${TMP_BUNDLE}"
fi
install -m 0644 -o root -g root "${TMP_BUNDLE}" "${CA_BUNDLE_DST}"
rm -f "${TMP_BUNDLE}"

# Trust the public CA cert inside SANDBOX_USER's NSS DB (used by Electron / Chrome on Linux)
# strictly as SANDBOX_USER — never operating as root inside user-writable directories.
if id -u "${SANDBOX_USER}" >/dev/null 2>&1 && command -v certutil >/dev/null 2>&1; then
  SANDBOX_HOME="$(getent passwd "${SANDBOX_USER}" | cut -d: -f6)"
  sudo -u "${SANDBOX_USER}" -H bash -euo pipefail -s -- "${SANDBOX_HOME}" "${CA_CERT_DST}" "${CA_NICKNAME}" <<'EOF'
SANDBOX_HOME="$1"
CA_CERT_DST="$2"
CA_NICKNAME="$3"
NSS_DIR="${SANDBOX_HOME}/.pki/nssdb"

mkdir -p "${SANDBOX_HOME}/.pki" "${NSS_DIR}"
chmod 0700 "${SANDBOX_HOME}/.pki" "${NSS_DIR}"

if [[ ! -f "${NSS_DIR}/cert9.db" ]]; then
  certutil -d "sql:${NSS_DIR}" -N --empty-password
fi

# Replace any previous entry with the current public CA certificate
certutil -d "sql:${NSS_DIR}" -D -n "${CA_NICKNAME}" 2>/dev/null || true
certutil -d "sql:${NSS_DIR}" -A -t "CT,C,C" -n "${CA_NICKNAME}" -i "${CA_CERT_DST}"
EOF
fi

log "Synced Token-Vault public CA to ${CA_CERT_DST}, ${CA_BUNDLE_DST}, system trust store, and ${SANDBOX_USER} NSS DB."
