#!/usr/bin/env bash
# Launches the Antigravity Token-Vault Forward Proxy under the dedicated
# agy-vault system user.
set -euo pipefail

DATA_DIR="${DATA_DIR:-/data}"
TOKEN_VAULT_PORT="${TOKEN_VAULT_PORT:-8888}"
TOKEN_VAULT_EXTRA_ALLOWED_HOSTS="${TOKEN_VAULT_EXTRA_ALLOWED_HOSTS:-}"
EXTRA_EGRESS_TCP_PORTS="${EXTRA_EGRESS_TCP_PORTS:-}"
VAULT_BIN="${VAULT_BIN:-/usr/local/bin/agy-token-vault}"

if [[ ! -x "${VAULT_BIN}" ]]; then
  echo "Error: ${VAULT_BIN} is not installed." >&2
  exit 1
fi

exec "${VAULT_BIN}" \
  --listen "127.0.0.1:${TOKEN_VAULT_PORT}" \
  --vault-dir "${DATA_DIR}/token-vault" \
  --extra-allowed-hosts "${TOKEN_VAULT_EXTRA_ALLOWED_HOSTS}" \
  --extra-egress-ports "${EXTRA_EGRESS_TCP_PORTS}"
