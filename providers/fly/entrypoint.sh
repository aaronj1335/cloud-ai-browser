#!/usr/bin/env bash
# Fly.io Machine entrypoint: prepares persistent /data symlinks (including Tailscale state)
# and hands process management to supervisord.
set -euo pipefail

DATA_DIR="${DATA_DIR:-/data}"
SANDBOX_USER="${SANDBOX_USER:-sandbox}"

# Persist Tailscale node identity across Machine restarts & redeployments
mkdir -p "${DATA_DIR}/tailscale" /var/run/tailscale
if [[ ! -L /var/lib/tailscale ]]; then
  rm -rf /var/lib/tailscale
  ln -s "${DATA_DIR}/tailscale" /var/lib/tailscale
fi

# Ensure browser profiles and Antigravity state live on the persistent Fly Volume
/opt/cloud-ai-browser/provision/link-persistent-data.sh

# Clean stale Chrome lock files left behind if the Fly Machine was stopped abruptly
rm -f \
  "${DATA_DIR}/chrome-profile/SingletonLock" \
  "${DATA_DIR}/chrome-profile/SingletonSocket" \
  "${DATA_DIR}/chrome-profile/SingletonCookie"

exec /usr/bin/supervisord -n -c /etc/supervisor/supervisord.conf
