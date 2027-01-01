#!/usr/bin/env bash
set -euo pipefail
CONFIG=/etc/wireguard/work.conf

case "${1:-}" in
    up)     wg-quick up "$CONFIG" ;;
    down)   wg-quick down "$CONFIG" ;;
    status) wg show ;;
    *)      echo "usage: $0 {up|down|status}" >&2; exit 1 ;;
esac