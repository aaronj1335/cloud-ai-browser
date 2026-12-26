#!/usr/bin/env bash
# Launches an ephemeral, password-authenticated, single-client x11vnc server on
# 127.0.0.1:5901 for the lifetime of an admin `just open` IAP SSH session.
# Reads the one-time VNC password from line 1 of stdin (never passed in argv),
# and shuts down immediately when stdin closes or the SSH tunnel terminates.
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Please run as root (e.g. sudo $0)" >&2
  exit 1
fi

if [[ -f /etc/cloud-ai-browser.env ]]; then
  set -a
  # shellcheck disable=SC1091
  source /etc/cloud-ai-browser.env
  set +a
fi

SANDBOX_USER="${SANDBOX_USER:-sandbox}"
DISPLAY_NUM="${DISPLAY:-:1}"
VNC_PORT="${VNC_PORT:-5901}"

if ! IFS= read -r VNC_PASS || [[ -z "${VNC_PASS}" ]]; then
  echo "Error: expected one-time VNC password on stdin." >&2
  exit 1
fi

SANDBOX_UID="$(id -u "${SANDBOX_USER}")"
XAUTH_FILE="/run/user/${SANDBOX_UID}/Xauthority"

if [[ ! -r "${XAUTH_FILE}" ]]; then
  echo "Error: Xauthority file ${XAUTH_FILE} not found. Is desktop-session.service running?" >&2
  exit 1
fi

if ! XAUTHORITY="${XAUTH_FILE}" xdpyinfo -display "${DISPLAY_NUM}" >/dev/null 2>&1; then
  echo "Error: X11 display ${DISPLAY_NUM} is not reachable." >&2
  exit 1
fi

TMP_DIR="$(mktemp -d /run/cloud-ai-browser-vnc.XXXXXX)"
chmod 0700 "${TMP_DIR}"
VNC_PID=""

cleanup() {
  if [[ -n "${VNC_PID}" ]] && kill -0 "${VNC_PID}" 2>/dev/null; then
    kill "${VNC_PID}" 2>/dev/null || true
    wait "${VNC_PID}" 2>/dev/null || true
  fi
  rm -rf "${TMP_DIR}"
}
trap cleanup EXIT INT TERM HUP

PASS_FILE="${TMP_DIR}/passwd"
printf '%s\n%s\ny\n' "${VNC_PASS}" "${VNC_PASS}" \
  | x11vnc -storepasswd "${PASS_FILE}" >/dev/null 2>&1
chmod 0600 "${PASS_FILE}"
unset VNC_PASS

# Run as root with -localhost -noshared -rfbauth; nftables also blocks SANDBOX_USER
# from connecting to 127.0.0.1:5901.
x11vnc \
  -display "${DISPLAY_NUM}" \
  -auth "${XAUTH_FILE}" \
  -localhost \
  -rfbport "${VNC_PORT}" \
  -rfbauth "${PASS_FILE}" \
  -forever \
  -noshared \
  -xkb \
  -quiet &
VNC_PID=$!

for _ in $(seq 1 30); do
  if ! kill -0 "${VNC_PID}" 2>/dev/null; then
    echo "Error: x11vnc exited prematurely." >&2
    exit 1
  fi
  if ss -tlnH "sport = :${VNC_PORT}" | grep -q "127.0.0.1:${VNC_PORT}"; then
    break
  fi
  sleep 0.25
done

echo "VNC_READY"

# Stay alive until stdin reaches EOF (SSH tunnel closed) or x11vnc exits
while kill -0 "${VNC_PID}" 2>/dev/null; do
  if read -r -t 2 _; then
    continue
  else
    rc=$?
    if [[ "${rc}" -le 128 ]]; then
      break
    fi
  fi
done
