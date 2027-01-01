#!/usr/bin/env bash
set -euo pipefail
CONFIG=/etc/openvpn/home.ovpn
LOG=/tmp/openvpn-home.log

case "${1:-}" in
    up)
        openvpn --config "$CONFIG" --daemon --log "$LOG"
        sleep 2
        pgrep -f "openvpn.*$CONFIG" >/dev/null || { echo "openvpn did not start, see $LOG" >&2; exit 1; }
        ;;
    down)   pkill -f "openvpn.*$CONFIG" || true ;;
    status) pgrep -af "openvpn.*$CONFIG" || echo "not running" ;;
    *)      echo "usage: $0 {up|down|status}" >&2; exit 1 ;;
esac
