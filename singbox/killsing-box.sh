#!/usr/bin/env bash
set -u

pkill -u "$USER" -f "serv00sb" >/dev/null 2>&1 || true
pkill -u "$USER" -f "cloudflared" >/dev/null 2>&1 || true
sleep 1

if pgrep -u "$USER" -f "serv00sb" >/dev/null 2>&1; then
  pkill -9 -u "$USER" -f "serv00sb" >/dev/null 2>&1 || true
fi
