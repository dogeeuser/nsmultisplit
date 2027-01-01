# nsmultisplit

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
![Platform: Linux](https://img.shields.io/badge/Platform-Linux-lightgrey)
![Shell](https://img.shields.io/badge/Shell-Bash-4EAA25?logo=gnu-bash&logoColor=white)

**Isolated network namespaces in Linux for VPNs and applications.**

`nsmultisplit` lets you run multiple VPNs at the same time — each in its own network namespace — and route individual applications through them, without any of them interfering with each other or with the host.

```mermaid
flowchart TB
    subgraph work["ns: work"]
        direction TB
        w_veth["vwork 10.100.0.1 ↔ pwork 10.100.0.2"]
        w_vpn["wg0 ← WireGuard work"]
        w_apps["firefox, telegram, curl"]
        w_veth --- w_vpn
        w_vpn --- w_apps
    end

    subgraph home["ns: home"]
        direction TB
        h_veth["vhome 10.100.1.1 ↔ phome 10.100.1.2"]
        h_vpn["tun0 ← OpenVPN home"]
        h_apps["transmission, ssh"]
        h_veth --- h_vpn
        h_vpn --- h_apps
    end
```

- **Multiple VPNs concurrently** — each in its own namespace, with its own subnet, NAT, and DNS
- **Any VPN** — a contract is a bash script with `up | down | status`. WireGuard, OpenVPN, Amnezia, AmneziaWG, Tailscale, sing-box, manual `ip tuntap` — anything
- **Application isolation** — `run <ns> <cmd>` launches a program in the required namespace. Its traffic physically cannot bypass that namespace's VPN
- **One file** — a single bash script. No compilation, no dependencies beyond `iproute2` and `nftables`
- **GUI-friendly** — `WAYLAND_DISPLAY`, `XDG_CURRENT_DESKTOP`, `DBUS_SESSION_BUS_ADDRESS`, `XAUTHORITY` are collected from the user's session; Firefox, Discord, Electron apps work out of the box

---

## Table of Contents

- [Requirements](#requirements)
- [Installation](#installation)
- [Quick Start](#quick-start)
- [Commands](#commands)
- [VPN Contract](#vpn-contract)
- [Contract Examples](#contract-examples)
- [Kill Switch](#kill-switch)
- [Configuration](#configuration)
- [How It Works](#how-it-works)
- [Files and Directories](#files-and-directories)
- [Names and Limits](#names-and-limits)
- [Security](#security)
- [Debugging](#debugging)
- [Limitations](#limitations)
- [License](#license)

---

## Requirements

- Linux with network namespace support (kernel ≥ 4.x)
- `iproute2` (`ip`)
- `nftables` (`nft`)
- `util-linux` (`flock`)
- `sudo`
- root privileges

For VPN contracts (optional):

- **WireGuard** — `wireguard-tools` (`wg-quick`, `wg`)
- **AmneziaWG** — `amneziawg-tools` (`awg-quick`)
- **AmneziaVPN** (GUI + service) — `/opt/AmneziaVPN/bin/AmneziaVPN-service`
- **OpenVPN** — `openvpn`
- **vi** — for `vpn edit`

Check:

```bash
for c in ip nft flock sudo vi; do command -v "$c" || echo "missing: $c"; done
```

---

## Installation

```bash
sudo install -m 755 nsmultisplit.sh /usr/local/bin/nsmultisplit
```

On the first root run, `/etc/nsmultisplit/config` is created with defaults:

```bash
sudo nsmultisplit config
```

Optionally, set the editor for `vpn edit`:

```bash
sudo sed -i 's/^EDITOR=.*/EDITOR=vim/' /etc/nsmultisplit/config
```

---

## Quick Start

```bash
# 1. Create a contract
sudo nsmultisplit vpn create work-wg

# 2. Edit it for your VPN (opens $EDITOR, default is vi)
sudo nsmultisplit vpn edit work-wg
```

Inside the contract (WireGuard example):

```bash
#!/usr/bin/env bash
set -euo pipefail
CONFIG=/etc/wireguard/work.conf
case "${1:-}" in
    up)     wg-quick up "$CONFIG" ;;
    down)   wg-quick down "$CONFIG" ;;
    status) wg show ;;
    *) echo "usage: $0 {up|down|status}" >&2; exit 1 ;;
esac
```

```bash
# 3. Bring up the VPN (the namespace is created automatically)
sudo nsmultisplit vpn up work-wg
# ns 'work-wg' does not exist, creating...
# started: ns=work-wg subnet=10.100.0.0/24 veth=vwork-wg
# Starting VPN 'work-wg' in ns 'work-wg'...
# VPN up: work-wg (work-wg)

# 4. Verify traffic goes through the VPN
sudo nsmultisplit run --no-daemonize work-wg curl -sS https://ifconfig.me
# 185.x.x.x  ← VPN IP

# 5. Launch an application (daemonizes by default)
sudo nsmultisplit run work-wg firefox
# PID: 12345
# LOG: /run/nsmultisplit/work-wg/logs/run-20260101-170500-12345.log

# 6. Stop the VPN (namespace remains)
sudo nsmultisplit vpn down work-wg

# 7. Tear down the namespace
sudo nsmultisplit stop work-wg
```

**Multiple VPNs at once:**

```bash
sudo nsmultisplit vpn up work-wg                   # ns "work-wg"
sudo nsmultisplit vpn up amnezia home              # ns "home", contract amnezia

sudo nsmultisplit run work-wg firefox
sudo nsmultisplit run home transmission-gtk

sudo nsmultisplit list
# NAMESPACE   SUBNET         VPN       STATUS
# work-wg     10.100.0.0/24  work-wg   ok
# home        10.100.1.0/24  amnezia   ok

sudo nsmultisplit stop --all
```

---

## Commands

### Namespace

| Command | Description |
|---------|-------------|
| `start <ns>` | Create a namespace without VPN |
| `stop <ns>` | Tear down a namespace (with auto vpn down) |
| `stop --all` | Tear down all namespaces |
| `list` | List namespaces and their status |
| `status [ns]` | Status of one ns or the list of all |
| `run <ns> <cmd> [args...]` | Run an application in ns (daemonize by default) |
| `run --no-daemonize <ns> <cmd> [args...]` | Same, but in foreground, wait for exit |
| `enter <ns>` | Interactive shell in ns |
| `config` | Show config and effective values |

### VPN

| Command | Description |
|---------|-------------|
| `vpn list` | VPN contracts and where they are active |
| `vpn up <contract> [ns]` | Start a VPN contract (ns defaults to contract) |
| `vpn down <ns>` | Stop VPN in ns (ns remains) |
| `vpn status <ns>` | Invoke `status` of the active VPN |
| `vpn create <name>` | Create an empty contract in `CONTRACTS_DIR/<name>.sh` |
| `vpn edit <name>` | Open the contract in `$EDITOR` |

### `run` in detail

**Daemonize (default).** The process is detached from the terminal via `nohup ... & disown`, stdout/stderr go to a log file, and the script returns the PID and log path:

```bash
sudo nsmultisplit run work-wg firefox
# PID: 12345
# LOG: /run/nsmultisplit/work-wg/logs/run-20260101-170500-12345.log

# Log is readable without sudo (root:root 644)
cat /run/nsmultisplit/work-wg/logs/run-20260101-170500-12345.log

# Process survives terminal / SSH close
```

**`--no-daemonize`.** Runs the command in foreground; the script waits for completion and returns the command's exit code:

```bash
sudo nsmultisplit run --no-daemonize work-wg curl -sS https://ifconfig.me
# 185.x.x.x

sudo nsmultisplit run --no-daemonize work-wg htop
sudo nsmultisplit run --no-daemonize work-wg ssh user@host
```

Useful for CLI utilities (`curl`, `dig`, `ssh`), interactive tools (`htop`, `less`), or when output is needed.

**Environment variables.** Leading `KEY=VALUE` arguments become variables for the command:

```bash
sudo nsmultisplit run work-wg FOO=1 BAR=2 bash -c 'echo $FOO $BAR'
# 1 2
```

**Logs** are removed together with the namespace on `stop <ns>`.

---

## VPN Contract

A contract is an executable bash script in `/etc/nsmultisplit/contracts/`. It is launched inside the network namespace and receives one argument:

| `$1` | What it must do |
|------|-----------------|
| `up` | Bring up VPN and **return** (daemonization is on the contract) |
| `down` | Stop what `up` started (idempotent) |
| `status` | Print state, exit 0 |

### File requirements

- Owner `root:root`
- Not a symlink
- Executable (`chmod 755`)
- Not world-writable; if group-writable — the group must also be `root`

Validation runs on every invocation (`vpn up`, `vpn down`, `stop`). A contract that fails validation will not run.

### What is available inside the contract

- Namespace network: `ip link`, `ip route`, `ip tuntap`, `ip addr`, `iptables`/`nft` inside ns (netfilter is isolated)
- Its own loopback (`lo` is up), its own `default` via the host veth
- `/etc/resolv.conf` is isolated (bind-mount from `/etc/netns/<ns>/resolv.conf`)
- Host processes, filesystem, D-Bus, `systemctl` — as usual

### Authoring rules

1. **`up` must return** after the VPN is brought up. If the tunnel daemon holds foreground — use `setsid -f`, `nohup ... &`, or `--daemon` on the daemon itself.
2. **`up` must confirm the VPN actually came up** before `exit 0`. `sleep` + `pgrep` / `ip link show tun0` — otherwise `vpn up` reports "ok" while there is no tunnel.
3. **`down` must be idempotent** — `pkill ... || true`, `ip link del ... || true`. Don't fail if the VPN isn't running.
4. **`status` prints state** and returns 0.

### Note about pgrep and comm

`pgrep -x <name>` matches against `comm` (the process name in `/proc/<pid>/comm`), and the kernel truncates `comm` to **15 characters**. If the process name is longer (e.g. `AmneziaVPN-service` — 19 chars → `AmneziaVPN-serv`), `pgrep -x` will **not find it**.

Use `pgrep -f <path-or-pattern-from-cmdline>`:

```bash
# bad
pgrep -x AmneziaVPN-service

# good
pgrep -f /opt/AmneziaVPN/bin/AmneziaVPN-service
```

If you see the contract fail with a non-zero exit code but the VPN service is alive and `VPN_NAME=` in the state file is empty — this is almost always the cause.

---

## Contract Examples

### WireGuard

`/etc/nsmultisplit/contracts/work-wg.sh`:

```bash
#!/usr/bin/env bash
set -euo pipefail
CONFIG=/etc/wireguard/work.conf

case "${1:-}" in
    up)     wg-quick up "$CONFIG" ;;
    down)   wg-quick down "$CONFIG" ;;
    status) wg show ;;
    *)      echo "usage: $0 {up|down|status}" >&2; exit 1 ;;
esac
```

### OpenVPN

`/etc/nsmultisplit/contracts/home-ovpn.sh`:

```bash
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
```

### AmneziaVPN (via service + GUI)

`/etc/nsmultisplit/contracts/amnezia.sh`:

```bash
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
```

> **How this works.** `AmneziaVPN-service` is launched inside the namespace, and the GUI on the host picks it up through the shared Unix socket (the filesystem is not isolated by netns). After `vpn up amnezia` you open the GUI and press **Connect** — the tunnel is created inside the namespace. Only one AmneziaVPN per system (one IPC socket).

### AmneziaWG (headless, exported config)

If you export a `.conf` from AmneziaVPN (⋮ → Export → WireGuard config) and install `amneziawg-tools`:

```bash
#!/usr/bin/env bash
set -euo pipefail
CONFIG=/etc/amnezia/amneziawg/work.conf

case "${1:-}" in
    up)     awg-quick up "$CONFIG" ;;
    down)   awg-quick down "$CONFIG" ;;
    status) awg show ;;
    *)      echo "usage: $0 {up|down|status}" >&2; exit 1 ;;
esac
```

### Manual tun + static routes

```bash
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
        echo "nameserver 10.8.0.1" > /etc/resolv.conf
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
```

---

## Kill Switch

Netfilter is isolated per network namespace, and the contract is already running inside the namespace. That means **a kill switch fits entirely inside a contract** — no changes to `nsmultisplit` needed.

The idea: drop anything that tries to use the veth peer (the interface to the host) outside the VPN, but let the VPN's own traffic through.

```
1. Everything not going to veth (tun*, wg*, awg*, lo) — accept     # VPN traffic, loopback
2. Processes from root (skuid 0) going to veth — accept            # userspace VPN daemons
3. Everything else going to veth — drop                            # not VPN traffic
```

For **WireGuard** (kernel-originated packets have no `skuid`), add one more rule using `fwmark`:

```
4. meta mark <wg_fwmark> accept                                    # kernel WG packets
```

### WireGuard with kill switch

```bash
#!/usr/bin/env bash
set -euo pipefail

CONFIG=/etc/wireguard/work.conf
IFACE=wg0

detect_veth() {
    local prefix="p"
    if [[ -r /etc/nsmultisplit/config ]]; then
        # shellcheck disable=SC1091
        source /etc/nsmultisplit/config 2>/dev/null || true
        prefix="${VETH_PREFIX_PEER:-p}"
    fi
    ip -o link show | awk -F': ' '{print $2}' | grep "^${prefix}" | head -1
}

setup_killswitch() {
    local veth="$1" fwmark="$2"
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

case "${1:-}" in
    up)
        wg-quick up "$CONFIG"
        sleep 1
        VETH=$(detect_veth)
        if [[ -z "$VETH" ]]; then
            echo "ERROR: could not detect veth, killswitch not activated" >&2
            wg-quick down "$CONFIG" 2>/dev/null || true
            exit 1
        fi
        FWMARK=$(wg show "$IFACE" fwmark 2>/dev/null || true)
        [[ "$FWMARK" == "off" ]] && FWMARK=""
        setup_killswitch "$VETH" "$FWMARK"
        echo "killswitch active (veth=$VETH, fwmark=${FWMARK:-none})"
        ;;
    down)
        teardown_killswitch
        wg-quick down "$CONFIG" 2>/dev/null || true
        ;;
    status)
        if wg show "$IFACE" >/dev/null 2>&1; then
            echo "wg: up"
            wg show "$IFACE"
        else
            echo "wg: not running"
        fi
        if nft list table inet killswitch >/dev/null 2>&1; then
            echo "killswitch: active"
            nft list table inet killswitch
        else
            echo "killswitch: not active"
        fi
        ;;
    *) echo "usage: $0 {up|down|status}" >&2; exit 1 ;;
esac
```

### AmneziaVPN with kill switch

```bash
#!/usr/bin/env bash
set -euo pipefail

SERVICE_BIN=/opt/AmneziaVPN/bin/AmneziaVPN-service
SERVICE_UNIT=AmneziaVPN

detect_veth() {
    local prefix="p"
    if [[ -r /etc/nsmultisplit/config ]]; then
        # shellcheck disable=SC1091
        source /etc/nsmultisplit/config 2>/dev/null || true
        prefix="${VETH_PREFIX_PEER:-p}"
    fi
    ip -o link show | awk -F': ' '{print $2}' | grep "^${prefix}" | head -1
}

setup_killswitch() {
    local veth="$1"
    nft -f - <<EOF
table inet killswitch {
    chain output {
        type filter hook output priority filter; policy accept;
        oifname != "$veth" accept
        meta skuid 0 accept
        drop
    }
}
EOF
}

teardown_killswitch() {
    nft delete table inet killswitch 2>/dev/null || true
}

case "${1:-}" in
    up)
        systemctl stop "$SERVICE_UNIT" 2>/dev/null || true
        sleep 1
        pkill -9 -f "$SERVICE_BIN" 2>/dev/null || true
        setsid -f "$SERVICE_BIN" >/dev/null 2>&1
        sleep 2
        pgrep -f "$SERVICE_BIN" >/dev/null || { echo "service did not start" >&2; exit 1; }
        VETH=$(detect_veth)
        if [[ -z "$VETH" ]]; then
            echo "ERROR: could not detect veth, killswitch not activated" >&2
            pkill -9 -f "$SERVICE_BIN" 2>/dev/null || true
            systemctl start "$SERVICE_UNIT" 2>/dev/null || true
            exit 1
        fi
        setup_killswitch "$VETH"
        echo "killswitch active (veth=$VETH). Press Connect in AmneziaVPN GUI"
        ;;
    down)
        teardown_killswitch
        pkill -f "$SERVICE_BIN" 2>/dev/null || true
        sleep 1
        pkill -9 -f "$SERVICE_BIN" 2>/dev/null || true
        systemctl start "$SERVICE_UNIT" 2>/dev/null || true
        ;;
    status)
        if pgrep -f "$SERVICE_BIN" >/dev/null; then
            echo "service: running"
            ip -br a
            ip route show default
        else
            echo "service: not running"
        fi
        if nft list table inet killswitch >/dev/null 2>&1; then
            echo "killswitch: active"
        else
            echo "killswitch: not active"
        fi
        ;;
    *) echo "usage: $0 {up|down|status}" >&2; exit 1 ;;
esac
```

### Shared killswitch helper

If you use the kill switch in several contracts, extract the shared logic into `/etc/nsmultisplit/lib/killswitch.sh`. **Do not put it in `contracts/`** — otherwise `vpn list` will show it as a contract and `validate_contract` will check it.

```bash
#!/usr/bin/env bash
# Shared helpers for VPN contracts (kill switch).
# Source from your contract: source /etc/nsmultisplit/lib/killswitch.sh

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
```

### Notes about kill switch

- **Ordering in `up`.** In the examples above, the kill switch is installed **after** the VPN. There is a ~1 second window between `wg-quick up` and `nft -f` where traffic can leak. If that matters — install the kill switch **before** bringing up the VPN. For OpenVPN/AmneziaVPN this is trivial (`skuid 0` works from the first second). For WireGuard you either know the fwmark in advance or re-install rules after `wg show fwmark`.
- **`meta skuid` for scripts launched via `run`/`enter`.** Everything you launch through `nsmultisplit run <ns> <cmd>` runs as `$SUDO_USER` (skuid ≠ 0) → dropped when it tries to go to veth. That's what you want. But `enter <ns>` gives you a shell as `$SUDO_USER` too — if you want to reach the host directly inside that shell for debugging, use `sudo ip netns exec <ns> ...` to get root inside ns.
- **OpenVPN with `--user nobody`.** If OpenVPN drops privileges, its veth traffic has skuid `nobody` → `meta skuid 0` won't match → VPN breaks. Either don't use `--user`, or add `meta skuid nobody accept` to the rules.
- **Multiple WG interfaces in one namespace.** `detect_veth` only gets the veth; `wg show <iface> fwmark` is per-interface. If you have several WG tunnels, add one `meta mark ... accept` per tunnel (or use `wg show all fwmark`).
- **IPv6.** `nsmultisplit start` disables IPv6 in the namespace. Kill switch has no IPv6 rules because there is no IPv6 traffic. If you ever enable IPv6 in the namespace, add `meta nfproto ipv6` chains or a separate table.

---

## Configuration

`/etc/nsmultisplit/config` — created with defaults on the first root run. Format: `KEY=VALUE`, one variable per line.

```bash
# /etc/nsmultisplit/config

# Runtime state directory
STATE_DIR=/run/nsmultisplit

# Directory where iproute2 looks for per-ns resolv.conf
NETNS_CONF=/etc/netns

# Directory with VPN contracts
CONTRACTS_DIR=/etc/nsmultisplit/contracts

# First two octets of the subnet pool (each ns gets a /24 from 10.100.0.0/16)
SUBNET_BASE=10.100

# DNS servers in /etc/netns/<ns>/resolv.conf (space-separated)
DNS_SERVERS="1.1.1.1 9.9.9.9"

# veth interface name prefixes: <PREFIX_HOST><ns>, <PREFIX_PEER><ns>
VETH_PREFIX_HOST=v
VETH_PREFIX_PEER=p

# NAT nft table name prefix: <NAT_TABLE_PREFIX><ns>
NAT_TABLE_PREFIX=nsmultisplit_nat_

# Editor for vpn edit
EDITOR=vi
```

### Behavior

| Scenario | Behavior |
|----------|----------|
| File absent, running as root | Created with defaults, stderr notification |
| File absent, running as non-root | `ERROR: root required (run via sudo): /etc/nsmultisplit/config not found` |
| File present, syntax error | `ERROR: Syntax error in ...` + `bash -n` output |
| File present, unreadable | `ERROR: Cannot read: ... (check permissions)` |
| File present, missing variable | `ERROR: Missing required variables in ...: ...` |
| File present, everything in place | Normal operation |

**No silent fallbacks** — if the config is broken, the script fails with an explicit error. Exception: `help` works without a config and does not create it.

### Inspection

```bash
sudo nsmultisplit config
# === /etc/nsmultisplit/config ===
# ... file contents ...
# --- effective values ---
# STATE_DIR=/run/nsmultisplit
# ...
```

### Changing prefixes

`VETH_PREFIX_HOST`, `VETH_PREFIX_PEER`, `NAT_TABLE_PREFIX` are read from the config on every run. **Change them only when all ns are stopped** — `stop` uses the current prefix, but `VETH_HOST` is already baked into the state file. Changing prefixes at runtime means existing ns won't be found. After changing `NAT_TABLE_PREFIX`, manually clean up old tables:

```bash
sudo nft list tables | grep nsmultisplit_nat
sudo nft delete table inet <old-name>
```

---

## How It Works

```mermaid
flowchart TB
    subgraph host["host"]
        direction LR
        nat["NAT (nft)"]
        vhost["v&lt;ns&gt; 10.100.N.1"]
        nat <-->|masquerade| vhost
    end

    subgraph ns["network namespace &lt;ns&gt;"]
        direction TB
        vpeer["p&lt;ns&gt; 10.100.N.2<br/>default via 10.100.N.1"]
        vpn["VPN contract<br/>tun0 / wg0 / ..."]
        apps["applications<br/>run &lt;ns&gt; ..."]
        vpeer --- vpn
        vpn --- apps
    end

    vhost <-->|"veth pair"| vpeer
```

- Each namespace gets its own `/24` from `SUBNET_BASE.0.0/16`.
- On the host — veth `<VETH_PREFIX_HOST><ns>` with address `.1`; in the namespace — peer `<VETH_PREFIX_PEER><ns>` with address `.2`.
- NAT on the host — a dedicated nftables table `<NAT_TABLE_PREFIX><ns>` (masquerade to the host's default interface).
- `ip_forward` is enabled via a refcount: on the first ns, off with the last, restored to its original value.
- DNS — a dedicated file `/etc/netns/<ns>/resolv.conf`. Applications see it as `/etc/resolv.conf`. The VPN contract may overwrite it.
- IPv6 is forcibly disabled in the namespace — otherwise it would be a leak channel past the VPN.

### GUI environment

`run`/`enter` collect the user's environment from three sources (in priority order):

1. `sudo -u $SUDO_USER systemctl --user show-environment`
2. `/proc/<session-pid>/environ` (first matching `plasmashell|gnome-shell|kwin_wayland|sway|Hyprland`)
3. Socket fallback: `ls -1t /run/user/<uid>/wayland-* | head -n1` → `WAYLAND_DISPLAY=<basename>`

Passed through: `WAYLAND_DISPLAY`, `DISPLAY`, `XDG_CURRENT_DESKTOP`, `XDG_SESSION_DESKTOP`, `DESKTOP_SESSION`, `XAUTHORITY`, `DBUS_SESSION_BUS_ADDRESS`, `XDG_RUNTIME_DIR`, `NOTIFY_SOCKET`, `USER`, `XDG_SESSION_TYPE=wayland`.

---

## Files and Directories

```
/usr/local/bin/nsmultisplit           main script
/etc/nsmultisplit/config              config (created automatically)
/etc/nsmultisplit/contracts/          VPN contracts (root:root, 755)
/etc/nsmultisplit/lib/                shared helper scripts (optional)
/etc/netns/<ns>/resolv.conf           DNS for the namespace
/run/nsmultisplit/<ns>/state          namespace state
/run/nsmultisplit/<ns>/lock           per-ns flock lock
/run/nsmultisplit/<ns>/logs/          run logs (daemonize)
/run/nsmultisplit/ip_forward_*        refcount and original ip_forward value
```

### State file format

```bash
NS=work-wg
SUBNET=10.100.0.0/24
HOST_IP=10.100.0.1
PEER_IP=10.100.0.2
WAN=enp0s3
VETH_HOST=vwork-wg
VETH_PEER=pwork-wg
VPN_NAME=work-wg
```

---

## Names and Limits

| Object | Name |
|--------|------|
| veth on host | `<VETH_PREFIX_HOST><ns>` (default `v<ns>`) |
| peer veth | `<VETH_PREFIX_PEER><ns>` (default `p<ns>`) |
| NAT nft table | `<NAT_TABLE_PREFIX><ns>` (default `nsmultisplit_nat_<ns>`) |
| state / lock / log | `/run/nsmultisplit/<ns>/...` |
| DNS | `/etc/netns/<ns>/resolv.conf` |

**Namespace name length is limited** so that prefix + name fit within `IFNAMSIZ` (15 chars). With default prefixes (`v`, `p` — 1 char each), the limit is **14 characters**, `[a-zA-Z0-9_-]`, starting with a letter or digit.

If you change `VETH_PREFIX_HOST`/`VETH_PREFIX_PEER` to longer ones, the limit shrinks automatically (`15 - len(prefix)`).

### Collisions

Before creation, the script checks and, on collision, fails with a removal hint:

- netns `<ns>` — `ip netns del <ns>`
- veth `<VETH_PREFIX_HOST><ns>` on host — `ip link del ...`
- veth `<VETH_PREFIX_PEER><ns>` — `ip link del ...`
- nft table `<NAT_TABLE_PREFIX><ns>` — `nft delete table inet ...`

### Subnets

`alloc_subnet` iterates `10.100.0.0/24` … `10.100.255.0/24` and picks the first one not present in any state file. **256 namespaces max** in the `SUBNET_BASE.0.0/16` pool.

VPN subnets inside different namespaces may coincide — that's **safe**, because each namespace has its own routing table. Packets from one ns physically cannot reach another.

---

## Security

- The script requires root (via `sudo`). `SUDO_USER` is mandatory — otherwise `run`/`enter` cannot properly drop privileges.
- VPN contracts are validated: owner `root`, not a symlink, not world-writable, not group-writable by a non-root group. Validation runs on every `up`/`down`/`stop`.
- `vpn edit` works through a temporary copy: the user edits their own file in `/tmp` (chowned to `$SUDO_USER`), then root ownership is restored via `install -m 755 -o root -g root`. This gives GUI editors (VSCode, Kate) access to the user's display/D-Bus.

---

## Debugging

```bash
# state of a specific ns
sudo nsmultisplit status work-wg

# list all ns
sudo nsmultisplit list

# all VPN contracts and where they are active
sudo nsmultisplit vpn list

# what the contract sees
sudo nsmultisplit vpn status work-wg

# enter the namespace and inspect with your own eyes
sudo nsmultisplit enter work-wg
ip a
ip route
cat /etc/resolv.conf
exit

# NAT nft table
sudo nft list table inet nsmultisplit_nat_work-wg

# check environment that an application receives
sudo nsmultisplit run --no-daemonize work-wg env | grep -E 'WAYLAND|XDG_CURRENT|DBUS'

# restart
sudo nsmultisplit stop work-wg
sudo nsmultisplit vpn up work-wg

# look at run logs
ls /run/nsmultisplit/work-wg/logs/
cat /run/nsmultisplit/work-wg/logs/run-*.log
```

### Discord cannot see Wayland

Symptom: `Failed to connect to Wayland display: No such file or directory`.

The script collects `WAYLAND_DISPLAY` from three sources (systemd user env, `/proc/<pid>/environ`, and a socket fallback). If after `run work-wg discord` there is no `WAYLAND_DISPLAY` in `env` — the socket is physically absent (the system is on X11, or the compositor isn't running). In that case `DISPLAY` works and Discord runs via XWayland (screen sharing will only see X11 windows). Or check manually:

```bash
ls -la /run/user/$UID/wayland-*
sudo nsmultisplit run --no-daemonize work-wg env | grep WAYLAND
```

If `WAYLAND_DISPLAY` is still missing after `--no-daemonize` — that confirms the socket is missing. Install/start a Wayland compositor or use X11.

### Contract returns non-zero, but the VPN is alive

Symptom: `vpn up` says "did not come up", but the service runs, and `VPN_NAME=` in the state file is empty. Most likely the contract has `pgrep -x <long-name>` — see the [note about pgrep and comm](#note-about-pgrep-and-comm). `nsmultisplit` prints the contract's exit code and `status` output on failure — read what the contract prints.

---

## Limitations

- **Filesystem, PID, IPC, users are shared.** This is a network namespace, not a full container. Applications in different ns see the same `/tmp`, the same processes (via `ps`), but they are isolated by network.
- **One VPN per namespace.** Reason: one routing table, one default route. For two VPNs — two namespaces.
- **One AmneziaVPN per system.** The service's IPC socket is global; a second service in another namespace cannot bind the same socket.
- **Split-tunneling by IP** (some traffic through VPN, some direct) — works: set `AllowedIPs` in the WireGuard/AmneziaWG config to the needed subnets, the rest goes through the host veth.
- **Split-tunneling by application within a single ns** — not supported at the script level. Use different ns for different applications.
- **256 namespaces max** in the `SUBNET_BASE.0.0/16` pool.
- **Kill switch** — not built-in, but easily implemented in a contract (see [Kill Switch](#kill-switch)).

---

## License

MIT
