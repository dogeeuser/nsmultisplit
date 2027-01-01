#!/usr/bin/env bash
set -euo pipefail

SERVICE_BIN=/opt/AmneziaVPN/bin/AmneziaVPN-service
SERVICE_UNIT=AmneziaVPN

case "${1:-}" in
    up)
        systemctl stop "$SERVICE_UNIT" 2>/dev/null || true
        sleep 1
        pkill -9 -f "$SERVICE_BIN" 2>/dev/null || true
        setsid -f "$SERVICE_BIN" >/dev/null 2>&1
        sleep 2
        pgrep -f "$SERVICE_BIN" >/dev/null || { echo "service did not start" >&2; exit 1; }
        echo "OK: service started in namespace, press Connect in AmneziaVPN GUI"
        ;;
    down)
        pkill -f "$SERVICE_BIN" 2>/dev/null || true
        sleep 1
        pkill -9 -f "$SERVICE_BIN" 2>/dev/null || true
        systemctl start "$SERVICE_UNIT" 2>/dev/null || true
        ;;
    status)
        if pgrep -f "$SERVICE_BIN" >/dev/null; then
            echo "service: running"
            pgrep -af "$SERVICE_BIN"
            ip -br a
            ip route show default
            grep -E '^nameserver' /etc/resolv.conf 2>/dev/null || true
        else
            echo "service: not running"
        fi
        ;;
    *) echo "usage: $0 {up|down|status}" >&2; exit 1 ;;
esac
