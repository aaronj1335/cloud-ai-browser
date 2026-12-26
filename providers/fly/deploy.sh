#!/usr/bin/env bash
# Idempotent Fly.io deployment helper: creates app, persistent /data volume,
# syncs Tailscale auth key as a Fly secret, and deploys a single private Machine.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${ROOT_DIR}"

if [[ -f ".env" ]]; then
  set -a
  # shellcheck disable=SC1091
  source ".env"
  set +a
fi

FLY_APP_NAME="${FLY_APP_NAME:-cloud-ai-browser}"
FLY_REGION="${FLY_REGION:-sjc}"
FLY_VOLUME_NAME="${FLY_VOLUME_NAME:-sandbox_data}"
FLY_VOLUME_SIZE_GB="${FLY_VOLUME_SIZE_GB:-20}"
TS_HOSTNAME="${TS_HOSTNAME:-cloud-ai-browser}"
TS_EXIT_NODE="${TS_EXIT_NODE:-}"
SCREEN_RESOLUTION="${SCREEN_RESOLUTION:-1440x900x24}"
CHROME_PASSWORD_STORE="${CHROME_PASSWORD_STORE:-}"

if [[ -z "${TS_AUTHKEY:-}" ]]; then
  echo "Error: TS_AUTHKEY must be set in .env before deploying to Fly.io." >&2
  exit 1
fi

# Render gitignored providers/fly/fly.toml from template
sed \
  -e "s|__FLY_APP_NAME__|${FLY_APP_NAME}|g" \
  -e "s|__FLY_REGION__|${FLY_REGION}|g" \
  -e "s|__FLY_VOLUME_NAME__|${FLY_VOLUME_NAME}|g" \
  -e "s|__TS_HOSTNAME__|${TS_HOSTNAME}|g" \
  -e "s|__TS_EXIT_NODE__|${TS_EXIT_NODE}|g" \
  -e "s|__SCREEN_RESOLUTION__|${SCREEN_RESOLUTION}|g" \
  -e "s|__CHROME_PASSWORD_STORE__|${CHROME_PASSWORD_STORE}|g" \
  providers/fly/fly.toml.example > providers/fly/fly.toml

# Create Fly app if it doesn't exist yet
if ! flyctl status --app "${FLY_APP_NAME}" >/dev/null 2>&1; then
  echo "Creating Fly app '${FLY_APP_NAME}'..."
  flyctl apps create "${FLY_APP_NAME}"
fi

# Create persistent volume if none exists yet
if [[ "$(flyctl volumes list --app "${FLY_APP_NAME}" --json | jq 'length')" -eq 0 ]]; then
  echo "Creating ${FLY_VOLUME_SIZE_GB} GB volume '${FLY_VOLUME_NAME}' in '${FLY_REGION}'..."
  flyctl volumes create "${FLY_VOLUME_NAME}" \
    --app "${FLY_APP_NAME}" \
    --region "${FLY_REGION}" \
    --size "${FLY_VOLUME_SIZE_GB}" \
    --yes
fi

# Store Tailscale auth key securely as a Fly secret (never baked into image/config)
flyctl secrets set --app "${FLY_APP_NAME}" --stage "TS_AUTHKEY=${TS_AUTHKEY}"

echo "Deploying '${FLY_APP_NAME}' (1 private Machine, zero public ports)..."
flyctl deploy \
  --config providers/fly/fly.toml \
  --ha=false \
  --yes

echo ""
echo "Deployment complete!"
echo "  SSH:     ssh sandbox@${TS_HOSTNAME}"
echo "  Desktop: just open"
