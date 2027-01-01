# nsmultisplit
Isolated network namespaces for VPNs and applications on Linux. Run multiple VPNs concurrently, each in its own namespace with its own subnet, DNS, and NAT. Any VPN via bash contracts (up|down|status): WireGuard, OpenVPN, Amnezia, Tailscale, manual tun. One file, no dependencies beyond iproute2 and nftables.
