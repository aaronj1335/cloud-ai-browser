#!/usr/bin/env bash
# Restores the latest encrypted restic snapshot of /data onto a freshly provisioned sandbox
# on any cloud provider (GCP, Fly.io, etc.).
set -euo pipefail

if [[ -f ".env" ]]; then
  set -a
  # shellcheck disable=SC1091
  source ".env"
  set +a
fi

TS_HOSTNAME="${TS_HOSTNAME:-cloud-ai-browser}"
SANDBOX_USER="${SANDBOX_USER:-sandbox}"
SNAPSHOT="${1:-latest}"

for var in RESTIC_REPOSITORY RESTIC_PASSWORD AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY; do
  if [[ -z "${!var:-}" ]]; then
    echo "Error: ${var} must be set in .env or environment." >&2
    exit 1
  fi
done

echo "Restoring snapshot '${SNAPSHOT}' onto ${SANDBOX_USER}@${TS_HOSTNAME}..."

{
  printf 'export RESTIC_REPOSITORY=%q\n' "${RESTIC_REPOSITORY}"
  printf 'export RESTIC_PASSWORD=%q\n' "${RESTIC_PASSWORD}"
  printf 'export AWS_ACCESS_KEY_ID=%q\n' "${AWS_ACCESS_KEY_ID}"
  printf 'export AWS_SECRET_ACCESS_KEY=%q\n' "${AWS_SECRET_ACCESS_KEY}"
  cat <<'EOF'
set -euo pipefail
SNAPSHOT="$1"

# Stop Chrome if managed by user systemd (ignore if running under supervisor on Fly.io)
systemctl --user stop browser-chrome.service 2>/dev/null || true

restic restore "${SNAPSHOT}" --target / --overwrite always

# Clear stale Chrome singleton locks from previous hostname/PID
rm -f /data/chrome-profile/SingletonLock /data/chrome-profile/SingletonSocket /data/chrome-profile/SingletonCookie

# Re-ensure symlinks and permissions
sudo /opt/cloud-ai-browser/provision/link-persistent-data.sh

systemctl --user start browser-chrome.service 2>/dev/null || true
EOF
} | ssh "${SANDBOX_USER}@${TS_HOSTNAME}" bash -s -- "${SNAPSHOT}"

echo "Restore complete. If running on Fly.io, restart the machine with 'just stop fly && just start fly' to reload Chrome."
