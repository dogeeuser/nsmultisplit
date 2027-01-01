#!/usr/bin/env bash
set -euo pipefail
IFACE=tun0
LOCAL=10.8.0.2
REMOTE=10.8.0.1

case "${1:-}" in
    up)
        ip tuntap add dev "$IFACE" mode tun
        ip addr add "$LOCAL/24" dev "$IFACE"
        ip link set "$IFACE" up
        ip route add default via "$REMOTE" dev "$IFACE"
        echo "nameserver 10.8.0.1" > $NETNS_CONF/$ns/resolv.conf
        ;;
    down)
        ip link del "$IFACE" 2>/dev/null || true
        ;;
    status)
        ip -br a show "$IFACE" 2>/dev/null || echo "no $IFACE"
        ip route show default
        ;;
    *) echo "usage: $0 {up|down|status}" >&2; exit 1 ;;
esac
