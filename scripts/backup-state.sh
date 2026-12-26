#!/usr/bin/env bash
# Encrypted off-cloud backup of /data (browser profiles & Antigravity state) using restic.
# Runs from your local machine over GCP IAP SSH without exposing any public ports.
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
DATA_DIR="${DATA_DIR:-/data}"

for var in GCP_PROJECT_ID RESTIC_REPOSITORY RESTIC_PASSWORD AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY; do
  if [[ -z "${!var:-}" ]]; then
    echo "Error: ${var} must be set in .env or environment." >&2
    exit 1
  fi
done

echo "Backing up ${DATA_DIR} on ${SANDBOX_USER}@${GCP_INSTANCE_NAME} (${GCP_ZONE}) to ${RESTIC_REPOSITORY}..."

# Pass restic credentials over stdin (never in remote argv) alongside a single-quoted remote script
{
  printf 'export RESTIC_REPOSITORY=%q\n' "${RESTIC_REPOSITORY}"
  printf 'export RESTIC_PASSWORD=%q\n' "${RESTIC_PASSWORD}"
  printf 'export AWS_ACCESS_KEY_ID=%q\n' "${AWS_ACCESS_KEY_ID}"
  printf 'export AWS_SECRET_ACCESS_KEY=%q\n' "${AWS_SECRET_ACCESS_KEY}"
  cat <<'EOF'
set -euo pipefail
DATA_DIR="$1"

if ! restic snapshots >/dev/null 2>&1; then
  echo "Initializing new restic repository..."
  restic init
fi

restic backup \
  "${DATA_DIR}/gemini" \
  "${DATA_DIR}/chrome-profile" \
  "${DATA_DIR}/antigravity-config" \
  "${DATA_DIR}/antigravity-local-share" \
  --exclude='**/Cache/**' \
  --exclude='**/Code Cache/**' \
  --exclude='**/GPUCache/**' \
  --exclude='**/SingletonLock' \
  --exclude='**/SingletonSocket' \
  --exclude='**/SingletonCookie' \
  --tag cloud-ai-browser

restic forget --keep-daily 7 --keep-weekly 4 --prune
EOF
} | gcloud compute ssh "${SANDBOX_USER}@${GCP_INSTANCE_NAME}" \
  --zone="${GCP_ZONE}" \
  --project="${GCP_PROJECT_ID}" \
  --tunnel-through-iap \
  -- -T bash -s -- "${DATA_DIR}"

echo "Backup complete."
