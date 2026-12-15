#!/bin/sh
#
# k3portal-lib.sh -- shared helpers for the k3portal state tracker.
#
# Pure POSIX sh + awk + uci/ubus.  No firewall, DNS or routing changes.
#

# Read UCI settings into K3P_* variables, falling back to safe defaults.
k3p_read_uci() {
	K3P_ENABLED=1
	K3P_CIDR='10.20.132.0/24'
	K3P_INTERVAL=5

	local v
	v=$(uci -q get k3portal.main.enabled 2>/dev/null || true)
	[ "$v" = '0' ] && K3P_ENABLED=0

	v=$(uci -q get k3portal.main.auth_cidr 2>/dev/null || true)
	if [ -n "$v" ]; then
		K3P_CIDR="$v"
	fi

	v=$(uci -q get k3portal.main.interval 2>/dev/null || true)
	case "$v" in
		''|*[!0-9]*) ;;
		*)
			if [ "$v" -ge 1 ] && [ "$v" -le 3600 ]; then
				K3P_INTERVAL="$v"
			fi
			;;
	esac
}

# k3p_is_ipv4 <addr> : 0 when addr is a dotted-quad IPv4 address.
k3p_is_ipv4() {
	awk -v ip="$1" '
	BEGIN {
		n = split(ip, p, ".")
		if (n != 4) exit 1
		for (i = 1; i <= 4; i++) {
			if (p[i] !~ /^[0-9]+$/) exit 1
			if (p[i] + 0 > 255) exit 1
		}
		exit 0
	}'
}

# k3p_cidr_valid <addr/prefix> : 0 when the CIDR is well formed.
k3p_cidr_valid() {
	case "$1" in
		*/*) ;;
		*) return 1 ;;
	esac
	local net="${1%/*}" mask="${1#*/}"
	case "$mask" in
		''|*[!0-9]*) return 1 ;;
	esac
	[ "$mask" -ge 0 ] && [ "$mask" -le 32 ] || return 1
	k3p_is_ipv4 "$net"
}

# k3p_cidr_match <ip> <addr/prefix> : 0 when ip belongs to the CIDR.
# awk uses doubles, so the 32-bit arithmetic below stays exact (< 2^53).
k3p_cidr_match() {
	local ip="$1" cidr="$2"
	[ -n "$ip" ] && [ -n "$cidr" ] || return 1
	k3p_cidr_valid "$cidr" || return 1
	local net="${cidr%/*}" mask="${cidr#*/}"
	awk -v ip="$ip" -v net="$net" -v mask="$mask" '
	function v4(s,   p, n, i, v) {
		n = split(s, p, ".")
		if (n != 4) return -1
		v = 0
		for (i = 1; i <= 4; i++) {
			if (p[i] !~ /^[0-9]+$/ || p[i] + 0 > 255) return -1
			v = v * 256 + (p[i] + 0)
		}
		return v
	}
	BEGIN {
		a = v4(ip); b = v4(net)
		if (a < 0 || b < 0) exit 1
		div = 2 ^ (32 - mask)
		if (mask == 0) div = 4294967296
		if (int(a / div) == int(b / div)) exit 0
		exit 1
	}'
}

# k3p_wan_ip : print the current WAN IPv4 address (empty when there is none).
k3p_wan_ip() {
	local ip="" dev=""

	if command -v ubus >/dev/null 2>&1; then
		if command -v jq >/dev/null 2>&1; then
			ip=$(ubus call network.interface.wan status 2>/dev/null \
				| jq -r '."ipv4-address"[0].address // empty' 2>/dev/null || true)
		elif command -v jsonfilter >/dev/null 2>&1; then
			ip=$(ubus call network.interface.wan status 2>/dev/null \
				| jsonfilter -e '@["ipv4-address"][0].address' 2>/dev/null || true)
		fi
	fi

	if [ -z "$ip" ]; then
		dev=$(uci -q get network.wan.device 2>/dev/null || true)
		[ -n "$dev" ] || dev=wan
		if command -v ip >/dev/null 2>&1; then
			ip=$(ip -4 -o addr show dev "$dev" 2>/dev/null \
				| awk '{print $4}' | cut -d/ -f1 | head -n1)
		fi
	fi

	if [ -z "$ip" ] && command -v ifconfig >/dev/null 2>&1; then
		dev=$(uci -q get network.wan.device 2>/dev/null || true)
		[ -n "$dev" ] || dev=wan
		ip=$(ifconfig "$dev" 2>/dev/null | awk '
			/inet addr:/ { sub(/.*inet addr:/, ""); print $1; exit }
			inet / { for (i = 1; i <= NF; i++) if ($i == "inet") { print $(i + 1); exit } }')
		ip="${ip%%/*}"
	fi

	printf '%s\n' "$ip"
}
