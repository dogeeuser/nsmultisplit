#!/usr/bin/env bash
# Shared helpers for VPN contracts (kill switch).
# Source this file from your contract: source /etc/nsmultisplit/lib/killswitch.sh

detect_veth() {
    local prefix="p"
    if [[ -r /etc/nsmultisplit/config ]]; then
        # shellcheck disable=SC1091
        source /etc/nsmultisplit/config 2>/dev/null || true
        prefix="${VETH_PREFIX_PEER:-p}"
    fi
    ip -o link show | awk -F': ' '{print $2}' | grep "^${prefix}" | head -1
}

# setup_killswitch <veth> [fwmark]
#   veth   — peer veth interface name inside the namespace (e.g. pwork)
#   fwmark — optional firewall mark (for kernel-originated WireGuard packets)
setup_killswitch() {
    local veth="$1" fwmark="${2:-}"
    [[ -n "$veth" ]] || { echo "setup_killswitch: veth is empty" >&2; return 1; }
    nft -f - <<EOF
table inet killswitch {
    chain output {
        type filter hook output priority filter; policy accept;
        oifname != "$veth" accept
        meta skuid 0 accept
$( [[ -n "$fwmark" ]] && printf '        meta mark %s accept\n' "$fwmark" )
        drop
    }
}
EOF
}

teardown_killswitch() {
    nft delete table inet killswitch 2>/dev/null || true
}

killswitch_active() {
    nft list table inet killswitch >/dev/null 2>&1
}

# example

#set -euo pipefail
#source /etc/nsmultisplit/lib/killswitch.sh  <-------------- Here!
#
#CONFIG=/etc/wireguard/work.conf
#IFACE=wg0
#
#case "${1:-}" in
#    up)
#        wg-quick up "$CONFIG"
#        sleep 1
#        VETH=$(detect_veth) <----------------------------------- Here!
#        FWMARK=$(wg show "$IFACE" fwmark 2>/dev/null || true)
#        [[ "$FWMARK" == "off" ]] && FWMARK=""
#        setup_killswitch "$VETH" "$FWMARK" <--------------------------- Here!
#        echo "killswitch active (veth=$VETH, fwmark=${FWMARK:-none})"
#        ;;
#    down)
#        teardown_killswitch    <------------------------------ Here!
#        wg-quick down "$CONFIG" 2>/dev/null || true
#        ;;
#    status)
#        wg show "$IFACE" 2>/dev/null || echo "wg: not running"
#        killswitch_active && echo "killswitch: active" || echo "killswitch: not active"
#        ;;
#    *) echo "usage: $0 {up|down|status}" >&2; exit 1 ;;
#esac