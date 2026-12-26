#!/usr/bin/env bash
# Creates a regional GCP Persistent Disk snapshot of the /data disk.
# Runs entirely through the GCP API from your local machine — zero backup
# credentials ever enter the untrusted sandbox VM.
set -euo pipefail

if [[ -f ".env" ]]; then
  set -a
  # shellcheck disable=SC1091
  source ".env"
  set +a
fi

GCP_PROJECT_ID="${GCP_PROJECT_ID:-}"
GCP_REGION="${GCP_REGION:-us-west1}"
GCP_ZONE="${GCP_ZONE:-us-west1-a}"
GCP_INSTANCE_NAME="${GCP_INSTANCE_NAME:-cloud-ai-browser}"
DATA_DISK_NAME="${GCP_INSTANCE_NAME}-data"

LIVE_MODE="false"
LABEL_RAW="manual"

for arg in "$@"; do
  case "${arg}" in
    --live)
      LIVE_MODE="true"
      ;;
    -h|--help)
      echo "Usage: $0 [label] [--live]"
      echo "  label   Optional short tag (e.g. 'golden'); default: 'manual'"
      echo "  --live  Skip briefly pausing Antigravity/Chrome before snapshotting"
      exit 0
      ;;
    *)
      LABEL_RAW="${arg}"
      ;;
  esac
done

if [[ -z "${GCP_PROJECT_ID}" ]]; then
  echo "Error: GCP_PROJECT_ID must be set in .env or environment." >&2
  exit 1
fi

# Sanitize label to GCP snapshot name rules (lowercase alphanumeric + hyphens, <= 63 chars total)
LABEL="$(printf '%s' "${LABEL_RAW}" | tr '[:upper:]' '[:lower:]' | tr -cs 'a-z0-9' '-' | sed 's/^-*//; s/-*$//' | cut -c1-16)"
if [[ -z "${LABEL}" ]]; then
  LABEL="manual"
fi
TIMESTAMP="$(date -u +%Y%m%d-%H%M%S)"
PREFIX="$(printf '%s' "${DATA_DISK_NAME}" | cut -c1-28 | sed 's/-*$//')"
SNAPSHOT_NAME="${PREFIX}-${LABEL}-${TIMESTAMP}"

VM_STATUS="$(gcloud compute instances describe "${GCP_INSTANCE_NAME}" \
  --zone="${GCP_ZONE}" \
  --project="${GCP_PROJECT_ID}" \
  --format="value(status)")"

PAUSED_SERVICES=""
SSH_OPTS=(
  -o ForwardAgent=no
  -o ForwardX11=no
  -o IdentitiesOnly=yes
  -o ClearAllForwardings=yes
)

resume_services() {
  if [[ -n "${PAUSED_SERVICES}" ]]; then
    echo "Resuming services on ${GCP_INSTANCE_NAME}: ${PAUSED_SERVICES}..."
    gcloud compute ssh "${GCP_INSTANCE_NAME}" \
      --zone="${GCP_ZONE}" \
      --project="${GCP_PROJECT_ID}" \
      --tunnel-through-iap \
      -- "${SSH_OPTS[@]}" "sudo systemctl start ${PAUSED_SERVICES}" || true
    PAUSED_SERVICES=""
  fi
}
trap resume_services EXIT INT TERM

if [[ "${VM_STATUS}" == "RUNNING" ]] && [[ "${LIVE_MODE}" != "true" ]]; then
  echo "VM is RUNNING; briefly pausing browser/Antigravity services and syncing /data for clean SQLite consistency..."
  # shellcheck disable=SC2016
  RAW_ACTIVE="$(gcloud compute ssh "${GCP_INSTANCE_NAME}" \
    --zone="${GCP_ZONE}" \
    --project="${GCP_PROJECT_ID}" \
    --tunnel-through-iap \
    -- "${SSH_OPTS[@]}" \
    'active=""; for s in antigravity-app.service browser-chrome.service; do if sudo systemctl is-active --quiet "$s"; then active="$active $s"; fi; done; if [ -n "$active" ]; then sudo systemctl stop $active; fi; sudo sync /data; printf "%s" "${active# }"' || true)"
  # Only accept exact known unit names returned from the VM before reusing them in resume_services
  for svc in ${RAW_ACTIVE}; do
    case "${svc}" in
      antigravity-app.service|browser-chrome.service)
        PAUSED_SERVICES="${PAUSED_SERVICES:+${PAUSED_SERVICES} }${svc}"
        ;;
    esac
  done
fi

echo "Creating regional GCP Persistent Disk snapshot '${SNAPSHOT_NAME}' of '${DATA_DISK_NAME}' (${GCP_ZONE} -> ${GCP_REGION})..."
gcloud compute disks snapshot "${DATA_DISK_NAME}" \
  --zone="${GCP_ZONE}" \
  --project="${GCP_PROJECT_ID}" \
  --snapshot-names="${SNAPSHOT_NAME}" \
  --storage-location="${GCP_REGION}" \
  --labels="managed-by=cloud-ai-browser,disk=${DATA_DISK_NAME},kind=${LABEL}"

resume_services

echo "Snapshot complete: ${SNAPSHOT_NAME}"
echo "Restore anytime with: just restore ${SNAPSHOT_NAME}"
