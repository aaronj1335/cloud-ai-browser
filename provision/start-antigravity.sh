#!/usr/bin/env bash
# Launches Google Antigravity App on the virtual display.
set -euo pipefail

export DISPLAY="${DISPLAY:-:1}"
export XAUTHORITY="${XAUTHORITY:-${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/Xauthority}"
DATA_DIR="${DATA_DIR:-/data}"
ENABLE_TOKEN_VAULT="${ENABLE_TOKEN_VAULT:-true}"
TOKEN_VAULT_PORT="${TOKEN_VAULT_PORT:-8888}"

# Wait for virtual display to be ready
for _ in $(seq 1 30); do
  if xdpyinfo -display "${DISPLAY}" >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

if ! xdpyinfo -display "${DISPLAY}" >/dev/null 2>&1; then
  echo "Error: X11 display ${DISPLAY} did not become ready." >&2
  exit 1
fi

if ! command -v antigravity-app >/dev/null 2>&1; then
  echo "Error: antigravity-app is not installed." >&2
  exit 1
fi

if [[ "${ENABLE_TOKEN_VAULT,,}" == "true" ]]; then
  for _ in $(seq 1 30); do
    if ss -tlnH "sport = :${TOKEN_VAULT_PORT}" 2>/dev/null | grep -q "127.0.0.1:${TOKEN_VAULT_PORT}"; then
      break
    fi
    sleep 0.5
  done

  if ! ss -tlnH "sport = :${TOKEN_VAULT_PORT}" 2>/dev/null | grep -q "127.0.0.1:${TOKEN_VAULT_PORT}"; then
    echo "Error: Token-Vault proxy did not start listening on 127.0.0.1:${TOKEN_VAULT_PORT}." >&2
    exit 1
  fi

  PROXY_URL="http://127.0.0.1:${TOKEN_VAULT_PORT}"
  export HTTP_PROXY="${PROXY_URL}"
  export HTTPS_PROXY="${PROXY_URL}"
  export ALL_PROXY="${PROXY_URL}"
  export http_proxy="${PROXY_URL}"
  export https_proxy="${PROXY_URL}"
  export NO_PROXY="127.0.0.1,localhost,::1"
  export no_proxy="127.0.0.1,localhost,::1"
  export AGY_LLM_GATEWAY_PROXY_URL="${PROXY_URL}"
  export AGY_CA_CERT="/etc/antigravity/token-vault-ca-bundle.pem"
  export AGY_LLM_GATEWAY_CA_CERT="/etc/antigravity/token-vault-ca-bundle.pem"
  export SSL_CERT_FILE="/etc/antigravity/token-vault-ca-bundle.pem"
  export NODE_EXTRA_CA_CERTS="/etc/antigravity/token-vault-ca.pem"
  export NODE_USE_SYSTEM_CA="1"
fi

# Clear stale Electron singleton locks left behind by unclean stops or PD snapshot restores
rm -f \
  "${DATA_DIR}/antigravity-config/SingletonLock" \
  "${DATA_DIR}/antigravity-config/SingletonSocket" \
  "${DATA_DIR}/antigravity-config/SingletonCookie"

exec antigravity-app
