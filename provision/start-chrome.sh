#!/usr/bin/env bash
# Launches Google Chrome on the virtual display using the persistent profile under /data.
set -euo pipefail

export DISPLAY="${DISPLAY:-:1}"
export XAUTHORITY="${XAUTHORITY:-${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/Xauthority}"
DATA_DIR="${DATA_DIR:-/data}"
CHROME_PASSWORD_STORE="${CHROME_PASSWORD_STORE:-}"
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

# Clear stale Chromium singleton locks left behind by unclean stops or PD snapshot restores
rm -f \
  "${DATA_DIR}/chrome-profile/SingletonLock" \
  "${DATA_DIR}/chrome-profile/SingletonSocket" \
  "${DATA_DIR}/chrome-profile/SingletonCookie"

CHROME_FLAGS=(
  "--user-data-dir=${DATA_DIR}/chrome-profile"
  "--no-first-run"
  "--no-default-browser-check"
  "--disable-dev-shm-usage"
  "--window-size=1400,860"
)

if [[ "${ENABLE_TOKEN_VAULT,,}" == "true" ]]; then
  PROXY_URL="http://127.0.0.1:${TOKEN_VAULT_PORT}"
  export HTTP_PROXY="${PROXY_URL}"
  export HTTPS_PROXY="${PROXY_URL}"
  export NO_PROXY="127.0.0.1,localhost,::1"
  CHROME_FLAGS+=(
    "--proxy-server=${PROXY_URL}"
    "--proxy-bypass-list=<-loopback>"
    "--disable-quic"
  )
fi

if [[ -n "${CHROME_PASSWORD_STORE}" ]]; then
  CHROME_FLAGS+=("--password-store=${CHROME_PASSWORD_STORE}")
fi

exec google-chrome-stable "${CHROME_FLAGS[@]}"
