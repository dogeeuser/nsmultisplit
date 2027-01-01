#!/usr/bin/env bash
set -euo pipefail

CONFIG_FILE=/etc/nsmultisplit/config

REQUIRED_CONFIG_VARS=(
    STATE_DIR
    NETNS_CONF
    CONTRACTS_DIR
    SUBNET_BASE
    DNS_SERVERS
    VETH_PREFIX_HOST
    VETH_PREFIX_PEER
    NAT_TABLE_PREFIX
    EDITOR
)

declare -a FixEnv=()
NS_LOCK_FD=""
_CLEANUP_NS=""
_CLEANUP_SUCCESS=0

die() { echo "ERROR: $*" >&2; exit 1; }

ensure_config() {
    [[ -f "$CONFIG_FILE" ]] && return 0
    [[ $EUID -eq 0 ]] || die "root required (run via sudo): $CONFIG_FILE not found"
    mkdir -p "$(dirname "$CONFIG_FILE")"
    cat > "$CONFIG_FILE" <<'EOF'
STATE_DIR=/run/nsmultisplit
NETNS_CONF=/etc/netns
CONTRACTS_DIR=/etc/nsmultisplit/contracts
SUBNET_BASE=10.100
DNS_SERVERS="1.1.1.1 9.9.9.9"
VETH_PREFIX_HOST=v
VETH_PREFIX_PEER=p
NAT_TABLE_PREFIX=nsmultisplit_nat_
EDITOR=vi
EOF
    chmod 644 "$CONFIG_FILE"
    chown root:root "$CONFIG_FILE"
    echo "Default config created: $CONFIG_FILE" >&2
}

load_config() {
    [[ -f "$CONFIG_FILE" ]] || die "Config not found: $CONFIG_FILE"
    [[ -r "$CONFIG_FILE" ]] || die "Cannot read: $CONFIG_FILE (check permissions)"

    if ! bash -n "$CONFIG_FILE" 2>/dev/null; then
        local err
        err=$(bash -n "$CONFIG_FILE" 2>&1 || true)
        die "Syntax error in $CONFIG_FILE:
$err"
    fi

    # shellcheck disable=SC1090
    source "$CONFIG_FILE"

    local missing=() v
    for v in "${REQUIRED_CONFIG_VARS[@]}"; do
        if [[ -z "${!v+x}" ]]; then
            missing+=("$v")
        fi
    done
    if (( ${#missing[@]} > 0 )); then
        die "Missing required variables in $CONFIG_FILE: ${missing[*]}
Delete the file and re-run the script — it will be recreated with defaults, or add the missing lines manually."
    fi
}

require_root() {
    [[ $EUID -eq 0 ]]        || die "root required (run via sudo)"
    [[ -n "${SUDO_USER:-}" ]] || die "Run via sudo (not as root directly)"
    [[ $SUDO_USER != root ]]  || die "SUDO_USER must not be root"
}

require_cmd() { for c in "$@"; do command -v "$c" >/dev/null || die "Missing command: $c"; done; }

validate_ns_name() {
    local ns="$1"
    local max_host=$((15 - ${#VETH_PREFIX_HOST}))
    local max_peer=$((15 - ${#VETH_PREFIX_PEER}))
    local max_len=$max_host
    (( max_peer < max_len )) && max_len=$max_peer
    [[ "$ns" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ ]] || \
        die "Invalid namespace name: '$ns' (a-zA-Z0-9_-, must start with a letter or digit)"
    [[ ${#ns} -le $max_len ]] || \
        die "Namespace name '$ns' is longer than $max_len chars (IFNAMSIZ=15 limit for veth)"
}

ns_dir()   { echo "$STATE_DIR/$1"; }
ns_state() { echo "$STATE_DIR/$1/state"; }
ns_lock()  { echo "$STATE_DIR/$1/lock"; }

acquire_ns_lock() {
    local ns="$1"
    mkdir -p "$(ns_dir "$ns")"
    exec {NS_LOCK_FD}>"$(ns_lock "$ns")"
    if ! flock -n "$NS_LOCK_FD"; then
        exec {NS_LOCK_FD}>&-
        NS_LOCK_FD=""
        die "ns '$ns': already locked by another process"
    fi
}

release_ns_lock() {
    if [[ -n "${NS_LOCK_FD:-}" ]]; then
        flock -u "$NS_LOCK_FD" 2>/dev/null || true
        exec {NS_LOCK_FD}>&- 2>/dev/null || true
        NS_LOCK_FD=""
    fi
}

load_state() {
    local ns="$1"
    local f; f=$(ns_state "$ns")
    [[ -f "$f" ]] || die "ns '$ns': does not exist (no $f)"
    # shellcheck disable=SC1090
    source "$f"
}

update_state_field() {
    local ns="$1" key="$2" val="$3"
    local f; f=$(ns_state "$ns")
    local tmp="${f}.tmp.$$"
    grep -v "^${key}=" "$f" > "$tmp" || true
    printf '%s=%s\n' "$key" "$val" >> "$tmp"
    mv "$tmp" "$f"
}

get_wan() { ip -o route show default | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'; }

ns_exists() {
    local ns_list
    ns_list=$(ip netns list 2>/dev/null || true)
    grep -q "^${1}\b" <<< "$ns_list"
}

alloc_subnet() {
    local n c found d
    for n in $(seq 0 255); do
        c="${SUBNET_BASE}.$n.0/24"
        found=0
        if [[ -d "$STATE_DIR" ]]; then
            for d in "$STATE_DIR"/*/; do
                [[ -f "$d/state" ]] || continue
                if grep -qxF "SUBNET=$c" "$d/state"; then
                    found=1; break
                fi
            done
        fi
        if (( found == 0 )); then echo "$c"; return; fi
    done
    die "No free subnets in ${SUBNET_BASE}.0.0/16"
}

enable_ip_forward() {
    mkdir -p "$STATE_DIR"
    if [[ ! -f "$IP_FWD_COUNT" ]]; then
        sysctl -n net.ipv4.ip_forward > "$IP_FWD_ORIG"
        echo 0 > "$IP_FWD_COUNT"
    fi
    local count
    count=$(cat "$IP_FWD_COUNT")
    (( count == 0 )) && sysctl -qw net.ipv4.ip_forward=1
    echo $((count + 1)) > "$IP_FWD_COUNT"
}

disable_ip_forward() {
    [[ -f "$IP_FWD_COUNT" ]] || return 0
    [[ -f "$IP_FWD_ORIG" ]] || { rm -f "$IP_FWD_COUNT"; return 0; }
    local count
    count=$(cat "$IP_FWD_COUNT")
    count=$((count - 1))
    if (( count <= 0 )); then
        local orig
        orig=$(cat "$IP_FWD_ORIG" 2>/dev/null || echo 1)
        (( orig == 0 )) && sysctl -qw net.ipv4.ip_forward=0
        rm -f "$IP_FWD_COUNT" "$IP_FWD_ORIG"
    else
        echo "$count" > "$IP_FWD_COUNT"
    fi
}

build_env() {
    local user_home
    user_home=$(getent passwd "$SUDO_USER" | cut -d: -f6)

    FixEnv=(
        "XDG_RUNTIME_DIR=/run/user/$SUDO_UID"
        "NOTIFY_SOCKET=/run/user/$SUDO_UID/systemd/notify"
        "USER=$SUDO_USER"
        "HOME=$user_home"
    )

    local -A seen=()
    local pid k v
    local session_vars='XDG_CURRENT_DESKTOP|XDG_SESSION_DESKTOP|DESKTOP_SESSION|WAYLAND_DISPLAY|DISPLAY|XAUTHORITY|DBUS_SESSION_BUS_ADDRESS|XDG_SESSION_TYPE'

    # 1) systemd --user
    while IFS='=' read -r k v; do
        if [[ "$k" =~ ^($session_vars)$ && -z "${seen[$k]:-}" ]]; then
            FixEnv+=("$k=$v"); seen[$k]=1
        fi
    done < <(sudo -u "$SUDO_USER" systemctl --user show-environment 2>/dev/null || true)

    # 2) /proc/<session-pid>/environ (only if neither WAYLAND_DISPLAY nor DISPLAY seen yet)
    if [[ -z "${seen[WAYLAND_DISPLAY]:-}" && -z "${seen[DISPLAY]:-}" ]]; then
        pid=$(pgrep -u "$SUDO_USER" -f \
            'plasmashell|gnome-shell|kwin_wayland|kwin_x11|sway|Hyprland|xfce4-session|xfwm4|mate-session|marco|cinnamon|lxsession|lxqt-session' \
            2>/dev/null | head -1 || true)
        if [[ -n "$pid" ]]; then
            while IFS='=' read -r k v; do
                if [[ "$k" =~ ^($session_vars)$ && -z "${seen[$k]:-}" ]]; then
                    FixEnv+=("$k=$v"); seen[$k]=1
                fi
            done < <(tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null || true)
        fi
    fi

    # 3) Wayland socket fallback
    if [[ -z "${seen[WAYLAND_DISPLAY]:-}" ]]; then
        local wl_sock
        wl_sock=$(ls -1t "/run/user/$SUDO_UID"/wayland-* 2>/dev/null | head -n1 || true)
        if [[ -n "$wl_sock" ]]; then
            FixEnv+=("WAYLAND_DISPLAY=$(basename "$wl_sock")")
            seen[WAYLAND_DISPLAY]=1
        fi
    fi

    # 4) X11 socket fallback
    if [[ -z "${seen[DISPLAY]:-}" ]]; then
        local x_sock
        x_sock=$(ls -1t /tmp/.X11-unix/X* 2>/dev/null | head -n1 || true)
        if [[ -n "$x_sock" ]]; then
            FixEnv+=("DISPLAY=:${x_sock##*/X}")
            seen[DISPLAY]=1
        fi
    fi

    # 5) XAUTHORITY fallback
    if [[ -z "${seen[XAUTHORITY]:-}" ]]; then
        local xauth
        for xauth in \
            "$user_home/.Xauthority" \
            "/run/user/$SUDO_UID/gdm/Xauthority"; do
            if [[ -f "$xauth" ]]; then
                FixEnv+=("XAUTHORITY=$xauth")
                seen[XAUTHORITY]=1
                break
            fi
        done
        if [[ -z "${seen[XAUTHORITY]:-}" ]]; then
            xauth=$(ls -1t "/run/user/$SUDO_UID"/xauth_* 2>/dev/null | head -n1 || true)
            if [[ -n "$xauth" ]]; then
                FixEnv+=("XAUTHORITY=$xauth")
                seen[XAUTHORITY]=1
            fi
        fi
        if [[ -z "${seen[XAUTHORITY]:-}" ]]; then
            xauth=$(ls -1t "/run/user/$SUDO_UID"/.mutter-Xwaylandauth.* 2>/dev/null | head -n1 || true)
            if [[ -n "$xauth" ]]; then
                FixEnv+=("XAUTHORITY=$xauth")
                seen[XAUTHORITY]=1
            fi
        fi
    fi

    # 6) DBus fallback
    if [[ -z "${seen[DBUS_SESSION_BUS_ADDRESS]:-}" ]]; then
        if [[ -S "/run/user/$SUDO_UID/bus" ]]; then
            FixEnv+=("DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$SUDO_UID/bus")
            seen[DBUS_SESSION_BUS_ADDRESS]=1
        fi
    fi

    # 7) XDG_SESSION_TYPE (only if not set from systemd/proc)
    if [[ -z "${seen[XDG_SESSION_TYPE]:-}" ]]; then
        if [[ -n "${seen[WAYLAND_DISPLAY]:-}" ]]; then
            FixEnv+=("XDG_SESSION_TYPE=wayland")
        elif [[ -n "${seen[DISPLAY]:-}" ]]; then
            FixEnv+=("XDG_SESSION_TYPE=x11")
        fi
    fi
}

find_contract() {
    local name="$1" cand
    for cand in "$CONTRACTS_DIR/$name" "$CONTRACTS_DIR/$name.sh"; do
        if [[ -f "$cand" ]]; then echo "$cand"; return 0; fi
    done
    return 1
}

validate_contract() {
    local s="$1"
    [[ -f "$s" ]] || { echo "Not found: $s" >&2; return 1; }
    [[ -L "$s" ]] && { echo "$s: symlinks are not allowed" >&2; return 1; }
    [[ -x "$s" ]] || { echo "$s: not executable" >&2; return 1; }
    local owner group mode
    read -r owner group mode < <(stat -c '%U %G %a' "$s")
    [[ "$owner" == "root" ]] || { echo "$s: owner must be root (currently: $owner)" >&2; return 1; }
    if (( (8#$mode & 8#002) != 0 )); then
        echo "$s: world-writable (mode $mode)" >&2; return 1
    fi
    if (( (8#$mode & 8#020) != 0 )) && [[ "$group" != "root" ]]; then
        echo "$s: group-writable by non-root group ($group, mode $mode)" >&2; return 1
    fi
    return 0
}

_do_start_cleanup() {
    trap - EXIT
    if (( _CLEANUP_SUCCESS == 0 )) && [[ -n "${_CLEANUP_NS:-}" ]]; then
        cmd_stop "$_CLEANUP_NS" || true
    fi
    release_ns_lock
}

cmd_start() {
    require_root
    (( $# >= 1 )) || die "start: specify namespace name"
    local ns="$1"
    validate_ns_name "$ns"

    require_cmd ip nft sysctl flock
    acquire_ns_lock "$ns"

    local state; state=$(ns_state "$ns")
    [[ -f "$state" ]] && { release_ns_lock; die "ns '$ns': already exists"; }

    if ns_exists "$ns"; then
        release_ns_lock
        die "netns '$ns' already exists (not from this script). Remove: ip netns del $ns"
    fi

    local veth_host="${VETH_PREFIX_HOST}${ns}"
    local veth_peer="${VETH_PREFIX_PEER}${ns}"

    [[ ${#veth_host} -le 15 ]] || { release_ns_lock; die "Interface name '$veth_host' longer than 15 (IFNAMSIZ limit)"; }
    [[ ${#veth_peer} -le 15 ]] || { release_ns_lock; die "Interface name '$veth_peer' longer than 15 (IFNAMSIZ limit)"; }

    if ip link show dev "$veth_host" >/dev/null 2>&1; then
        release_ns_lock
        die "Interface '$veth_host' already exists on host. Remove: ip link del $veth_host"
    fi
    if ip link show dev "$veth_peer" >/dev/null 2>&1; then
        release_ns_lock
        die "Interface '$veth_peer' already exists on host. Remove: ip link del $veth_peer"
    fi
    if nft list table inet "${NAT_TABLE_PREFIX}${ns}" >/dev/null 2>&1; then
        release_ns_lock
        die "NAT table '${NAT_TABLE_PREFIX}${ns}' already exists. Remove: nft delete table inet ${NAT_TABLE_PREFIX}${ns}"
    fi

    local WAN; WAN=$(get_wan)
    [[ -n "$WAN" ]] || { release_ns_lock; die "No default iface found (check: ip route show default)"; }

    local SUBNET PREFIX
    SUBNET=$(alloc_subnet)
    PREFIX="${SUBNET%.0/24}"

    local host_ip="${PREFIX}.1"
    local peer_ip="${PREFIX}.2"

    mkdir -p "$(ns_dir "$ns")"
    cat > "$state" <<EOF
NS=$ns
SUBNET=$SUBNET
HOST_IP=$host_ip
PEER_IP=$peer_ip
WAN=$WAN
VETH_HOST=$veth_host
VETH_PEER=$veth_peer
VPN_NAME=
EOF

    _CLEANUP_NS="$ns"
    _CLEANUP_SUCCESS=0
    trap '_do_start_cleanup' EXIT

    ip netns add "$ns"
    ip link add "$veth_host" type veth peer name "$veth_peer"
    ip link set "$veth_peer" netns "$ns"
    ip addr add "$host_ip/24" dev "$veth_host"
    ip netns exec "$ns" ip addr add "$peer_ip/24" dev "$veth_peer"
    ip link set "$veth_host" up
    ip netns exec "$ns" ip link set "$veth_peer" up
    ip netns exec "$ns" ip link set lo up

    ip netns exec "$ns" sysctl -qw net.ipv6.conf.all.disable_ipv6=1
    ip netns exec "$ns" sysctl -qw net.ipv6.conf.default.disable_ipv6=1

    mkdir -p "$NETNS_CONF/$ns"
    : > "$NETNS_CONF/$ns/resolv.conf"
    local dns
    for dns in $DNS_SERVERS; do
        printf 'nameserver %s\n' "$dns" >> "$NETNS_CONF/$ns/resolv.conf"
    done

    ip netns exec "$ns" ip route add default via "$host_ip"

    enable_ip_forward

    nft -f - <<EOF
table inet ${NAT_TABLE_PREFIX}${ns} {
    comment "nsmultisplit:$ns"
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        ip saddr ${SUBNET} oifname "${WAN}" masquerade comment "nsmultisplit:$ns"
    }
}
EOF

    _CLEANUP_SUCCESS=1
    trap - EXIT
    release_ns_lock
    echo "started: ns=$ns subnet=$SUBNET veth=$veth_host"
}

cmd_stop() {
    require_root
    (( $# >= 1 )) || die "stop: <ns> | --all"

    if [[ "$1" == "--all" ]]; then
        local d
        if [[ -d "$STATE_DIR" ]]; then
            for d in "$STATE_DIR"/*/; do
                [[ -f "$d/state" ]] || continue
                cmd_stop "$(basename "$d")" || true
            done
        fi
        return 0
    fi

    local ns="$1"
    validate_ns_name "$ns"

    local state; state=$(ns_state "$ns")
    [[ -f "$state" ]] || { echo "ns '$ns': does not exist"; return 0; }

    local acquired_lock=0
    if [[ -z "$NS_LOCK_FD" ]]; then
        acquire_ns_lock "$ns"
        acquired_lock=1
        trap 'release_ns_lock' EXIT
    fi

    # shellcheck disable=SC1090
    source "$state"

    if [[ -n "${VPN_NAME:-}" ]]; then
        local contract
        if contract=$(find_contract "$VPN_NAME"); then
            if validate_contract "$contract" 2>/dev/null; then
                ip netns exec "$ns" "$contract" down 2>/dev/null || true
            else
                echo "WARNING: VPN contract '$VPN_NAME' failed validation" >&2
            fi
        fi
    fi

    if ns_exists "$ns"; then
        ip netns pids "$ns" 2>/dev/null | xargs -r kill -9 2>/dev/null || true
    fi

    nft delete table inet "${NAT_TABLE_PREFIX}${ns}" 2>/dev/null || true
    ip netns del "$ns" 2>/dev/null || true
    ip link del "$VETH_HOST" 2>/dev/null || true
    rm -rf "$NETNS_CONF/$ns"

    disable_ip_forward
    rm -rf "$(ns_dir "$ns")"

    if (( acquired_lock )); then
        release_ns_lock
        trap - EXIT
    fi
    echo "stopped: ns=$ns"
}

cmd_list() {
    require_root
    local d ns
    local found=0
    if [[ -d "$STATE_DIR" ]]; then
        for d in "$STATE_DIR"/*/; do
            [[ -f "$d/state" ]] || continue
            found=1
            break
        done
    fi
    if (( found == 0 )); then
        echo "No active namespaces"
        return 0
    fi

    printf '%-20s %-18s %-20s %s\n' "NAMESPACE" "SUBNET" "VPN" "STATUS"
    for d in "$STATE_DIR"/*/; do
        [[ -f "$d/state" ]] || continue
        ns=$(basename "$d")
        (
            # shellcheck disable=SC1090
            source "$d/state"
            st="ok"
            ns_exists "$ns" || st="MISSING"
            printf '%-20s %-18s %-20s %s\n' "$ns" "${SUBNET:-?}" "${VPN_NAME:-<none>}" "$st"
        )
    done
}

cmd_vpn_list() {
    require_root
    if [[ ! -d "$CONTRACTS_DIR" ]]; then
        echo "No such directory: $CONTRACTS_DIR"
        return 0
    fi

    declare -A active=()
    local d ns vpn
    if [[ -d "$STATE_DIR" ]]; then
        for d in "$STATE_DIR"/*/; do
            [[ -f "$d/state" ]] || continue
            ns=$(basename "$d")
            vpn=$(awk '/^VPN_NAME=/{print substr($0, length("VPN_NAME=")+1); exit}' "$d/state")
            if [[ -n "$vpn" ]]; then
                active[$vpn]="${active[$vpn]:+${active[$vpn]}, }$ns"
            fi
        done
    fi

    echo "VPN contracts ($CONTRACTS_DIR):"
    local found=0 f base
    for f in "$CONTRACTS_DIR"/*; do
        [[ -f "$f" ]] || continue
        found=1
        base=$(basename "$f"); base="${base%.sh}"
        if [[ -n "${active[$base]:-}" ]]; then
            printf '  %-25s [active in: %s]\n' "$base" "${active[$base]}"
        else
            printf '  %-25s\n' "$base"
        fi
    done
    (( found == 0 )) && echo "  (empty)"
}

cmd_vpn_up() {
    require_root
    (( $# >= 1 )) || die "vpn up: <contract> [ns]"
    local contract_name="$1"; shift
    [[ "$contract_name" != */* ]] || die "Contract name must not contain /"

    local ns="${1:-$contract_name}"
    (( $# > 0 )) && shift || true
    validate_ns_name "$ns"

    [[ -d "$CONTRACTS_DIR" ]] || die "No such directory: $CONTRACTS_DIR"
    local contract
    contract=$(find_contract "$contract_name") || die "Contract not found: $contract_name (in $CONTRACTS_DIR)"
    validate_contract "$contract" || die "VPN contract '$contract_name' failed validation"

    if [[ ! -f "$(ns_state "$ns")" ]]; then
        echo "ns '$ns' does not exist, creating..."
        cmd_start "$ns"
    fi

    acquire_ns_lock "$ns"
    trap 'release_ns_lock' EXIT
    load_state "$ns"

    if ! ns_exists "$ns"; then
        die "ns '$ns': state exists but netns doesn't (race with stop?)"
    fi

    if [[ -n "${VPN_NAME:-}" ]]; then
        die "ns '$ns': VPN '$VPN_NAME' is already active (first: vpn down $ns)"
    fi

    echo "Starting VPN '$contract_name' in ns '$ns'..."
    local rc=0
    if ! ip netns exec "$ns" "$contract" up "$@"; then
        rc=$?
        echo "Contract '$contract_name' returned $rc. Checking status..." >&2
        ip netns exec "$ns" "$contract" status 2>&1 || true
        die "VPN '$contract_name' did not come up (exit $rc)"
    fi

    update_state_field "$ns" VPN_NAME "$contract_name"
    release_ns_lock
    trap - EXIT
    echo "VPN up: $ns ($contract_name)"
}

cmd_vpn_down() {
    require_root
    (( $# >= 1 )) || die "vpn down: <ns>"
    local ns="$1"
    validate_ns_name "$ns"

    load_state "$ns"
    if [[ -z "${VPN_NAME:-}" ]]; then
        echo "ns '$ns': VPN not running"
        return 0
    fi

    acquire_ns_lock "$ns"
    trap 'release_ns_lock' EXIT

    local name="$VPN_NAME" contract
    if ! contract=$(find_contract "$name"); then
        echo "WARNING: contract '$name' disappeared, resetting state" >&2
        update_state_field "$ns" VPN_NAME ""
        release_ns_lock
        trap - EXIT
        return 0
    fi

    if ! validate_contract "$contract" 2>/dev/null; then
        echo "WARNING: contract '$name' failed validation. Try: stop $ns" >&2
        update_state_field "$ns" VPN_NAME ""
        release_ns_lock
        trap - EXIT
        return 0
    fi

    echo "Stopping VPN '$name' in ns '$ns'..."
    ip netns exec "$ns" "$contract" down || echo "WARNING: down returned an error" >&2

    update_state_field "$ns" VPN_NAME ""
    release_ns_lock
    trap - EXIT
    echo "VPN down: $ns"
}

cmd_vpn_status() {
    require_root
    (( $# >= 1 )) || die "vpn status: <ns>"
    local ns="$1"
    load_state "$ns"

    if [[ -z "${VPN_NAME:-}" ]]; then
        echo "ns '$ns': VPN not running"
        return 0
    fi

    echo "ns '$ns': VPN=$VPN_NAME"
    local contract
    if ! contract=$(find_contract "$VPN_NAME"); then
        echo "  (contract disappeared from $CONTRACTS_DIR)"
        return 0
    fi
    echo "--- output of '$VPN_NAME status' ---"
    ip netns exec "$ns" "$contract" status 2>&1 || true
}

cmd_vpn_create() {
    require_root
    (( $# >= 1 )) || die "vpn create: specify name"
    local name="$1"
    [[ "$name" != */* && "$name" != .* && "$name" != -* ]] || \
        die "Invalid name '$name' (no /, must not start with . or -)"

    mkdir -p "$CONTRACTS_DIR"
    local path="$CONTRACTS_DIR/$name.sh"
    [[ -e "$path" ]] && die "Already exists: $path (edit it: vpn edit $name)"

    cat > "$path" <<'TEMPLATE'
#!/usr/bin/env bash
# VPN contract for nsmultisplit.sh. $1 = up | down | status
#
# The contract is launched inside a network namespace:
#   ip netns exec <ns> <this-contract> <up|down|status> [args...]
#
# Tasks:
#   up     — bring up VPN and RETURN (daemonize yourself: setsid -f, --daemon, ...)
#   down   — stop what up started (idempotent, don't fail if not running)
#   status — print state, exit 0
#
# Available inside:
#   - Namespace network: own interfaces, routes, default, /etc/resolv.conf
#   - iptables/nft inside namespace (netfilter is isolated)
#   - Host processes, files, D-Bus, systemctl — as usual
#   - Own loopback (lo is up), own routes (default via host veth)
#
# Examples:
#   WireGuard:
#     up)     wg-quick up /etc/wireguard/work.conf ;;
#     down)   wg-quick down /etc/wireguard/work.conf ;;
#     status) wg show ;;
#
#   Amnezia via service:
#     up)     systemctl stop AmneziaVPN 2>/dev/null || true
#             setsid -f /opt/AmneziaVPN/bin/AmneziaVPN-service >/dev/null 2>&1
#             sleep 2
#             pgrep -f AmneziaVPN-service >/dev/null || exit 1 ;;
#     down)   pkill -f AmneziaVPN-service || true
#             systemctl start AmneziaVPN 2>/dev/null || true ;;
#     status) pgrep -af AmneziaVPN-service || echo "not running" ;;
#
# IMPORTANT: prefer `pgrep -f <pattern>` over `pgrep -x <name>`.
#   `pgrep -x` matches against `comm`, which the kernel truncates to 15 chars.
#   Long names like `AmneziaVPN-service` become `AmneziaVPN-serv` and won't match.

set -euo pipefail

case "${1:-}" in
    up)
        echo "up: not implemented" >&2
        exit 1
        ;;
    down)
        echo "down: not implemented" >&2
        ;;
    status)
        echo "status: not implemented"
        ;;
    *)
        echo "usage: $0 {up|down|status}" >&2
        exit 1
        ;;
esac
TEMPLATE
    chmod 755 "$path"
    chown root:root "$path"
    validate_contract "$path" || die "Internal error: newly created contract failed validation"
    echo "Created: $path"
    echo "Edit it: sudo $0 vpn edit $name"
    echo "Then run: sudo $0 vpn up $name"
}

cmd_vpn_edit() {
    require_root
    (( $# >= 1 )) || die "vpn edit: specify name"
    local name="$1"
    [[ "$name" != */* ]] || die "Name must not contain /"

    local contract
    contract=$(find_contract "$name") || die "Not found: $name (create it: vpn create $name)"

    local tmp
    tmp=$(mktemp --suffix=.sh)
    cp "$contract" "$tmp"
    chown "$SUDO_USER:" "$tmp" 2>/dev/null || true

    echo "Editing $contract (in $EDITOR)"
    if ! sudo -u "$SUDO_USER" $EDITOR "$tmp"; then
        rm -f "$tmp"
        die "Editor '$EDITOR' exited with an error"
    fi

    install -m 755 -o root -g root "$tmp" "$contract"
    rm -f "$tmp"

    validate_contract "$contract" || die "Contract failed validation — fix or delete: rm $contract"
    echo "OK: $contract"
}

cmd_vpn() {
    local sub="${1:-}"; shift || true
    case "$sub" in
        list|ls)    cmd_vpn_list ;;
        up)         cmd_vpn_up "$@" ;;
        down)       cmd_vpn_down "$@" ;;
        status|st)  cmd_vpn_status "$@" ;;
        create|new) cmd_vpn_create "$@" ;;
        edit)       cmd_vpn_edit "$@" ;;
        *)          die "vpn: subcommand (list|up|down|status|create|edit)" ;;
    esac
}

cmd_run() {
    require_root
    local daemonize=1
    if [[ "${1:-}" == "--no-daemonize" ]]; then
        daemonize=0
        shift
    fi
    (( $# >= 2 )) || die "run: [--no-daemonize] <ns> <command> [args...]"
    local ns="$1"; shift
    load_state "$ns"
    build_env

    if (( daemonize )); then
        local log_dir="$STATE_DIR/$ns/logs"
        mkdir -p "$log_dir"
        local log_file
        log_file="$log_dir/run-$(date +%Y%m%d-%H%M%S)-$$.log"
        : > "$log_file"
        chmod 644 "$log_file"
        nohup ip netns exec "$ns" sudo -u "$SUDO_USER" env "${FixEnv[@]}" "$@" \
            >"$log_file" 2>&1 </dev/null &
        local pid=$!
        disown "$pid" 2>/dev/null || true
        echo "PID: $pid"
        echo "LOG: $log_file"
    else
        exec ip netns exec "$ns" sudo -u "$SUDO_USER" env "${FixEnv[@]}" "$@"
    fi
}

cmd_enter() {
    require_root
    (( $# >= 1 )) || die "enter: <ns>"
    local ns="$1"
    load_state "$ns"
    build_env
    exec ip netns exec "$ns" sudo -u "$SUDO_USER" env "${FixEnv[@]}" "${SHELL:-/bin/bash}" -i
}

cmd_status() {
    require_root
    if (( $# == 0 )); then cmd_list; return 0; fi

    local ns="$1"
    load_state "$ns"

    echo "NS:        $NS"
    echo "SUBNET:    $SUBNET"
    echo "WAN:       $WAN"
    echo "VPN:       ${VPN_NAME:-<not running>}"
    ns_exists "$NS" && echo "namespace: ok" || echo "namespace: MISSING"
    ip -br a show "$VETH_HOST" 2>/dev/null || echo "veth host: MISSING"

    echo "--- routes in ns ---"
    ip netns exec "$NS" ip route 2>/dev/null || echo "  ns unreachable"

    echo "--- DNS in ns ---"
    cat "$NETNS_CONF/$NS/resolv.conf" 2>/dev/null || echo "  no resolv.conf"

    echo "--- NAT ---"
    nft list table inet "${NAT_TABLE_PREFIX}${NS}" 2>/dev/null || echo "  no table"

    echo "--- processes in ns ---"
    local pids
    pids=$(ip netns pids "$NS" 2>/dev/null | paste -sd, || true)
    if [[ -n "$pids" ]]; then
        ps -o pid,user,cmd -p "$pids" 2>/dev/null || true
    else
        echo "  no processes"
    fi
}

cmd_config() {
    require_root
    echo "=== $CONFIG_FILE ==="
    cat "$CONFIG_FILE"
    echo
    echo "--- effective values ---"
    echo "STATE_DIR=$STATE_DIR"
    echo "NETNS_CONF=$NETNS_CONF"
    echo "CONTRACTS_DIR=$CONTRACTS_DIR"
    echo "SUBNET_BASE=$SUBNET_BASE"
    echo "DNS_SERVERS=$DNS_SERVERS"
    echo "VETH_PREFIX_HOST=$VETH_PREFIX_HOST"
    echo "VETH_PREFIX_PEER=$VETH_PREFIX_PEER"
    echo "NAT_TABLE_PREFIX=$NAT_TABLE_PREFIX"
    echo "EDITOR=$EDITOR"
    echo "IP_FWD_COUNT=$IP_FWD_COUNT"
    echo "IP_FWD_ORIG=$IP_FWD_ORIG"
}

cmd_help() {
    [[ -r "$CONFIG_FILE" ]] && source "$CONFIG_FILE" 2>/dev/null || true
    local c="${CONTRACTS_DIR:-/etc/nsmultisplit/contracts}"
    local h="${VETH_PREFIX_HOST:-v}"
    local p="${VETH_PREFIX_PEER:-p}"
    local n="${NAT_TABLE_PREFIX:-nsmultisplit_nat_}"
    local e="${EDITOR:-vi}"

    cat <<EOF
Usage: $0 <command>

Namespace:
  start <ns>                  create a namespace without VPN
  stop <ns> | --all           tear down a namespace (with auto vpn down)
  list                        list namespaces
  status [ns]                 status of one ns or list of all
  run <ns> <cmd> [args]       run an application in ns (daemonize → PID + LOG)
  run --no-daemonize <ns> <cmd> [args]  run in foreground, wait for exit
  enter <ns>                  interactive shell in ns
  config                      show current config and effective values

VPN:
  vpn list                    VPN contracts and where they are active
  vpn up <contract> [ns]      start a VPN contract (ns defaults to contract)
  vpn down <ns>               stop VPN in ns (ns remains)
  vpn status <ns>             invoke status of the active VPN
  vpn create <name>           create an empty contract in $c/<name>.sh
  vpn edit <name>             open the contract in $e

Examples:
  sudo $0 vpn create work-wg
  sudo $0 vpn edit work-wg
  sudo $0 vpn up work-wg
  sudo $0 run work-wg firefox                      # daemonize → PID and LOG
  sudo $0 run --no-daemonize work-wg curl https://ifconfig.me
  sudo $0 vpn up home-ovpn home
  sudo $0 run home transmission-gtk
  sudo $0 list
  sudo $0 vpn down work-wg
  sudo $0 stop --all

VPN contract:
  - Lives in $c, executable, owner root, symlinks forbidden
  - \$1 = up | down | status; runs inside the namespace
  - 'up' must return after bringing the VPN up (daemonize inside the contract)
  - 'down' stops what 'up' started (idempotent)
  - 'status' prints state, exit 0

Interface and object names:
  ${h}<ns>              — veth on host
  ${p}<ns>              — peer veth (moves into ns)
  ${n}<ns>              — nft NAT table
  Namespace name length is limited so that prefix + name fit in IFNAMSIZ (15).
  On collision with an existing object, start fails with a removal instruction.

Configuration:
  Global parameters — in $CONFIG_FILE.
  If the file is missing — it's created on the first root run with defaults.
  If a variable is missing or the file is broken — the script fails with an error.
  Inspect: $0 config

About run:
  Arguments after <ns> are passed as-is to 'env'. If the first argument is
  KEY=VALUE, it becomes an environment variable for the command (multiple
  allowed: run ns FOO=1 BAR=2 cmd). Flags like -u VAR are interpreted as
  'env' options.

  By default run daemonizes the process: returns PID and log path, exits
  immediately. Log: $STATE_DIR/<ns>/logs/run-<timestamp>-<pid>.log
  (root:root 644, readable without sudo).

  With --no-daemonize, runs in foreground, the script waits for completion
  and returns the command's exit code. Use it for interactive tools
  (htop, less), CLI utilities (curl, ssh), or when output is needed.

  On 'stop <ns>', all its processes and logs are removed (the
  $STATE_DIR/<ns>/ directory disappears entirely).

  GUI environment (Wayland or X11) is collected from:
    1. systemd --user show-environment
    2. /proc/<session-pid>/environ
    3. socket fallbacks: /run/user/<uid>/wayland-*, /tmp/.X11-unix/X*,
       ~/.Xauthority, /run/user/<uid>/gdm/Xauthority, etc.

EOF
}

case "${1:-}" in
    help|--help|-h|"")
        cmd_help
        exit 0
        ;;
esac

ensure_config
load_config

IP_FWD_COUNT="$STATE_DIR/ip_forward_refcount"
IP_FWD_ORIG="$STATE_DIR/ip_forward_orig"

case "${1:-}" in
    start)        cmd_start  "${@:2}" ;;
    stop)         cmd_stop   "${@:2}" ;;
    list|ls)      cmd_list ;;
    run)          cmd_run    "${@:2}" ;;
    enter)        cmd_enter  "${@:2}" ;;
    status)       cmd_status "${@:2}" ;;
    config|cfg)   cmd_config ;;
    vpn)          cmd_vpn    "${@:2}" ;;
    *) die "Unknown command: $1 (see $0 help)" ;;
esac