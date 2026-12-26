#!/usr/bin/env bash
# Restores an encrypted restic snapshot of /data onto a GCP Compute Engine sandbox over IAP SSH.
set -euo pipefail

if [[ -f ".env" ]]; then
  set -a
  # shellcheck disable=SC1091
  source ".env"
  set +a
fi

GCP_PROJECT_ID="${GCP_PROJECT_ID:-}"
GCP_ZONE="${GCP_ZONE:-us-west1-a}"
GCP_INSTANCE_NAME="${GCP_INSTANCE_NAME:-cloud-ai-browser}"
SANDBOX_USER="${SANDBOX_USER:-sandbox}"
SNAPSHOT="${1:-latest}"

for var in GCP_PROJECT_ID RESTIC_REPOSITORY RESTIC_PASSWORD AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY; do
  if [[ -z "${!var:-}" ]]; then
    echo "Error: ${var} must be set in .env or environment." >&2
    exit 1
  fi
done

echo "Restoring snapshot '${SNAPSHOT}' onto ${SANDBOX_USER}@${GCP_INSTANCE_NAME} (${GCP_ZONE})..."

{
  printf 'export RESTIC_REPOSITORY=%q\n' "${RESTIC_REPOSITORY}"
  printf 'export RESTIC_PASSWORD=%q\n' "${RESTIC_PASSWORD}"
  printf 'export AWS_ACCESS_KEY_ID=%q\n' "${AWS_ACCESS_KEY_ID}"
  printf 'export AWS_SECRET_ACCESS_KEY=%q\n' "${AWS_SECRET_ACCESS_KEY}"
  cat <<'EOF'
set -euo pipefail
SNAPSHOT="$1"

export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
export DBUS_SESSION_BUS_ADDRESS="${DBUS_SESSION_BUS_ADDRESS:-unix:path=${XDG_RUNTIME_DIR}/bus}"

systemctl --user stop antigravity-app.service browser-chrome.service 2>/dev/null || true

restic restore "${SNAPSHOT}" --target / --overwrite always

# Clear stale Chromium/Electron singleton locks from previous hostname/PID
rm -f \
  /data/chrome-profile/SingletonLock \
  /data/chrome-profile/SingletonSocket \
  /data/chrome-profile/SingletonCookie \
  /data/antigravity-config/SingletonLock \
  /data/antigravity-config/SingletonSocket \
  /data/antigravity-config/SingletonCookie

# Re-ensure symlinks and permissions
sudo /opt/cloud-ai-browser/provision/link-persistent-data.sh

systemctl --user start browser-chrome.service antigravity-app.service 2>/dev/null || true
EOF
} | gcloud compute ssh "${SANDBOX_USER}@${GCP_INSTANCE_NAME}" \
  --zone="${GCP_ZONE}" \
  --project="${GCP_PROJECT_ID}" \
  --tunnel-through-iap \
  -- -T bash -s -- "${SNAPSHOT}"

echo "Restore complete."
