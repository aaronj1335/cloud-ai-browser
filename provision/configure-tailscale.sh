#!/usr/bin/env bash
# Configures Tailscale on the sandbox: joins tailnet with Tailscale SSH,
# optional home exit node, and private Tailscale Serve proxy for noVNC (:6080).
set -euo pipefail

TS_AUTHKEY="${TS_AUTHKEY:-}"
TS_HOSTNAME="${TS_HOSTNAME:-cloud-ai-browser}"
TS_EXIT_NODE="${TS_EXIT_NODE:-}"
NOVNC_PORT="${NOVNC_PORT:-6080}"

log() {
  printf '[configure-tailscale] %s\n' "$*"
}

if [[ "${EUID}" -ne 0 ]]; then
  echo "Please run as root (e.g. sudo $0)" >&2
  exit 1
fi

if [[ -z "${TS_AUTHKEY}" ]]; then
  # Check if node is already authenticated (e.g. persisted in /data/tailscale)
  if tailscale status >/dev/null 2>&1; then
    log "Tailscale is already authenticated; skipping authkey login."
  else
    echo "Error: TS_AUTHKEY is required on first boot." >&2
    exit 1
  fi
fi

# Wait for tailscaled socket to become ready
for _ in $(seq 1 30); do
  if tailscale status >/dev/null 2>&1 || [[ -S /var/run/tailscale/tailscaled.sock ]]; then
    break
  fi
  sleep 1
done

UP_ARGS=(
  "--hostname=${TS_HOSTNAME}"
  "--ssh"
  "--accept-dns=true"
)

if [[ -n "${TS_AUTHKEY}" ]]; then
  UP_ARGS+=("--authkey=${TS_AUTHKEY}")
fi

if [[ -n "${TS_EXIT_NODE}" ]]; then
  log "Routing outbound traffic via Tailscale exit node: ${TS_EXIT_NODE}"
  UP_ARGS+=("--exit-node=${TS_EXIT_NODE}" "--exit-node-allow-lan-access=false")
fi

log "Bringing up Tailscale as '${TS_HOSTNAME}'..."
tailscale up "${UP_ARGS[@]}"

log "Configuring private Tailscale Serve HTTPS proxy -> http://127.0.0.1:${NOVNC_PORT}"
tailscale serve --bg "http://127.0.0.1:${NOVNC_PORT}"

log "Tailscale status:"
tailscale status || true
