#!/usr/bin/env bash
# Launches Google Antigravity App on the virtual display.
set -euo pipefail

export DISPLAY="${DISPLAY:-:1}"

# Wait for virtual display to be ready
for _ in $(seq 1 30); do
  if xdpyinfo -display "${DISPLAY}" >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

if ! xdpyinfo -display "${DISPLAY}" >/dev/null 2>&1; then
  echo "Error: X11 display ${DISPLAY} did not become ready." >&2
  exit 1
fi

if ! command -v antigravity-app >/dev/null 2>&1; then
  echo "Error: antigravity-app is not installed." >&2
  exit 1
fi

exec antigravity-app
