#!/usr/bin/env bash
# Launches Google Chrome on the virtual display using the persistent profile under /data.
set -euo pipefail

export DISPLAY="${DISPLAY:-:1}"
DATA_DIR="${DATA_DIR:-/data}"
CHROME_PASSWORD_STORE="${CHROME_PASSWORD_STORE:-}"

# Wait for virtual display to be ready
for _ in $(seq 1 30); do
  if xdpyinfo -display "${DISPLAY}" >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

CHROME_FLAGS=(
  "--user-data-dir=${DATA_DIR}/chrome-profile"
  "--no-first-run"
  "--no-default-browser-check"
  "--disable-dev-shm-usage"
  "--window-size=1400,860"
)

if [[ -n "${CHROME_PASSWORD_STORE}" ]]; then
  CHROME_FLAGS+=("--password-store=${CHROME_PASSWORD_STORE}")
fi

# Containers without unprivileged userns may require --no-sandbox
if [[ -f "/.dockerenv" ]] && [[ "${CHROME_ALLOW_NO_SANDBOX:-true}" == "true" ]]; then
  CHROME_FLAGS+=("--no-sandbox")
fi

exec google-chrome-stable "${CHROME_FLAGS[@]}"
