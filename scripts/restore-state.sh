#!/usr/bin/env bash
# Restores a GCP Persistent Disk snapshot onto the /data disk of cloud-ai-browser.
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
SNAPSHOT="${1:-latest}"

if [[ -z "${GCP_PROJECT_ID}" ]]; then
  echo "Error: GCP_PROJECT_ID must be set in .env or environment." >&2
  exit 1
fi

if [[ "${SNAPSHOT}" == "latest" ]]; then
  SNAPSHOT="$(gcloud compute snapshots list \
    --project="${GCP_PROJECT_ID}" \
    --filter="labels.disk=${DATA_DISK_NAME} AND status=READY" \
    --sort-by="~creationTimestamp" \
    --limit=1 \
    --format="value(name)")"
  if [[ -z "${SNAPSHOT}" ]]; then
    echo "Error: no READY GCP snapshots found with label disk=${DATA_DISK_NAME}." >&2
    exit 1
  fi
fi

# Verify target snapshot exists and is READY
SNAP_STATUS="$(gcloud compute snapshots describe "${SNAPSHOT}" \
  --project="${GCP_PROJECT_ID}" \
  --format="value(status)")"
if [[ "${SNAP_STATUS}" != "READY" ]]; then
  echo "Error: snapshot '${SNAPSHOT}' is in status '${SNAP_STATUS}' (expected READY)." >&2
  exit 1
fi

# Inspect existing data disk properties so Terraform-managed name, type, size, and snapshot policy are preserved
DISK_TYPE="$(gcloud compute disks describe "${DATA_DISK_NAME}" \
  --zone="${GCP_ZONE}" \
  --project="${GCP_PROJECT_ID}" \
  --format="value(type.basename())")"
DISK_SIZE="$(gcloud compute disks describe "${DATA_DISK_NAME}" \
  --zone="${GCP_ZONE}" \
  --project="${GCP_PROJECT_ID}" \
  --format="value(sizeGb)")"
DISK_POLICIES="$(gcloud compute disks describe "${DATA_DISK_NAME}" \
  --zone="${GCP_ZONE}" \
  --project="${GCP_PROJECT_ID}" \
  --format="value(resourcePolicies[].basename().list(separator=,))" || true)"

VM_STATUS="$(gcloud compute instances describe "${GCP_INSTANCE_NAME}" \
  --zone="${GCP_ZONE}" \
  --project="${GCP_PROJECT_ID}" \
  --format="value(status)")"

WAS_RUNNING="false"
if [[ "${VM_STATUS}" == "RUNNING" ]]; then
  WAS_RUNNING="true"
  echo "Stopping ${GCP_INSTANCE_NAME} before swapping /data disk..."
  gcloud compute instances stop "${GCP_INSTANCE_NAME}" \
    --zone="${GCP_ZONE}" \
    --project="${GCP_PROJECT_ID}"
fi

# Take a cheap incremental safety snapshot before replacing the disk
SAFETY_PREFIX="$(printf '%s' "${DATA_DISK_NAME}" | cut -c1-24 | sed 's/-*$//')"
SAFETY_SNAP="${SAFETY_PREFIX}-pre-restore-$(date -u +%Y%m%d-%H%M%S)"
echo "Creating safety pre-restore snapshot '${SAFETY_SNAP}'..."
gcloud compute disks snapshot "${DATA_DISK_NAME}" \
  --zone="${GCP_ZONE}" \
  --project="${GCP_PROJECT_ID}" \
  --snapshot-names="${SAFETY_SNAP}" \
  --storage-location="${GCP_REGION}" \
  --labels="managed-by=cloud-ai-browser,disk=${DATA_DISK_NAME},kind=pre-restore"

echo "Detaching and replacing '${DATA_DISK_NAME}' from snapshot '${SNAPSHOT}'..."
gcloud compute instances detach-disk "${GCP_INSTANCE_NAME}" \
  --device-name="sandbox-data" \
  --zone="${GCP_ZONE}" \
  --project="${GCP_PROJECT_ID}"

gcloud compute disks delete "${DATA_DISK_NAME}" \
  --zone="${GCP_ZONE}" \
  --project="${GCP_PROJECT_ID}" \
  --quiet

gcloud compute disks create "${DATA_DISK_NAME}" \
  --source-snapshot="${SNAPSHOT}" \
  --type="${DISK_TYPE}" \
  --size="${DISK_SIZE}GB" \
  --zone="${GCP_ZONE}" \
  --project="${GCP_PROJECT_ID}"

if [[ -n "${DISK_POLICIES}" ]]; then
  gcloud compute disks add-resource-policies "${DATA_DISK_NAME}" \
    --resource-policies="${DISK_POLICIES}" \
    --zone="${GCP_ZONE}" \
    --project="${GCP_PROJECT_ID}"
fi

gcloud compute instances attach-disk "${GCP_INSTANCE_NAME}" \
  --disk="${DATA_DISK_NAME}" \
  --device-name="sandbox-data" \
  --mode="rw" \
  --zone="${GCP_ZONE}" \
  --project="${GCP_PROJECT_ID}"

if [[ "${WAS_RUNNING}" == "true" ]]; then
  echo "Restarting ${GCP_INSTANCE_NAME}..."
  gcloud compute instances start "${GCP_INSTANCE_NAME}" \
    --zone="${GCP_ZONE}" \
    --project="${GCP_PROJECT_ID}"
fi

echo "Restore complete from snapshot '${SNAPSHOT}' (previous disk saved as '${SAFETY_SNAP}')."
