#!/usr/bin/env bash
# Starts the virtual X11 display (Xvfb) with Xauthority access control (no -ac,
# no TCP listener) and Openbox window manager.
# VNC is NOT started 24/7; `just open` launches an on-demand authenticated
# x11vnc session strictly for the duration of the admin IAP SSH tunnel.
set -euo pipefail

export DISPLAY="${DISPLAY:-:1}"
SCREEN_RESOLUTION="${SCREEN_RESOLUTION:-1440x900x24}"
XAUTH_FILE="${XAUTHORITY:-${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/Xauthority}"
export XAUTHORITY="${XAUTH_FILE}"

cleanup() {
  kill 0 2>/dev/null || true
}
trap cleanup EXIT INT TERM

# Generate a fresh 0600 Xauthority cookie so only SANDBOX_USER (and root for on-demand VNC) can connect
mkdir -p "$(dirname "${XAUTH_FILE}")"
chmod 0700 "$(dirname "${XAUTH_FILE}")"
rm -f "${XAUTH_FILE}"
touch "${XAUTH_FILE}"
chmod 0600 "${XAUTH_FILE}"
COOKIE="$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')"
xauth -f "${XAUTH_FILE}" add "${DISPLAY}" . "${COOKIE}"

# Start virtual framebuffer with access control enabled and TCP listening disabled
Xvfb "${DISPLAY}" -screen 0 "${SCREEN_RESOLUTION}" -nolisten tcp -auth "${XAUTH_FILE}" +extension RANDR &
XVFB_PID=$!

# Wait for X server to come up
for _ in $(seq 1 20); do
  if xdpyinfo -display "${DISPLAY}" >/dev/null 2>&1; then
    break
  fi
  sleep 0.5
done

if ! xdpyinfo -display "${DISPLAY}" >/dev/null 2>&1; then
  echo "Error: Xvfb failed to start on ${DISPLAY}." >&2
  exit 1
fi

# Start window manager on the existing user D-Bus session (or dbus-launch fallback)
if [[ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ]]; then
  openbox-session &
else
  dbus-launch --exit-with-session openbox-session &
fi

wait "${XVFB_PID}"
