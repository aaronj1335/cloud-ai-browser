#!/usr/bin/env bash
# Starts the virtual X11 display, Openbox window manager, x11vnc (localhost only),
# and noVNC/websockify (localhost only, accessed privately via GCP IAP SSH port forwarding).
set -euo pipefail

export DISPLAY="${DISPLAY:-:1}"
SCREEN_RESOLUTION="${SCREEN_RESOLUTION:-1440x900x24}"
VNC_PORT="${VNC_PORT:-5901}"
NOVNC_PORT="${NOVNC_PORT:-6080}"

cleanup() {
  kill 0 2>/dev/null || true
}
trap cleanup EXIT INT TERM

# Start virtual framebuffer
Xvfb "${DISPLAY}" -screen 0 "${SCREEN_RESOLUTION}" -ac +extension RANDR &
XVFB_PID=$!

# Wait for X server to come up
for _ in $(seq 1 20); do
  if xdpyinfo -display "${DISPLAY}" >/dev/null 2>&1; then
    break
  fi
  sleep 0.5
done

# Start window manager inside a dbus session
dbus-launch --exit-with-session openbox-session &

# Bind x11vnc strictly to localhost (never exposed publicly)
x11vnc \
  -display "${DISPLAY}" \
  -localhost \
  -rfbport "${VNC_PORT}" \
  -forever \
  -shared \
  -nopw \
  -xkb \
  -quiet &

# Bind noVNC web gateway strictly to localhost (reached via GCP IAP SSH tunnel)
websockify \
  --web=/usr/share/novnc/ \
  "127.0.0.1:${NOVNC_PORT}" \
  "127.0.0.1:${VNC_PORT}" &

wait "${XVFB_PID}"
