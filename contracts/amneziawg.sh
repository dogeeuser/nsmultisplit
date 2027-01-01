#!/usr/bin/env bash
set -euo pipefail
CONFIG=/etc/amnezia/amneziawg/work.conf

case "${1:-}" in
    up)     awg-quick up "$CONFIG" ;;
    down)   awg-quick down "$CONFIG" ;;
    status) awg show ;;
    *)      echo "usage: $0 {up|down|status}" >&2; exit 1 ;;
esac