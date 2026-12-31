#!/usr/bin/env bash
set -u

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT="$REPO_DIR/reconnect-vpn.sh"
TMP_ROOT=$(mktemp -d)
trap 'rm -rf "$TMP_ROOT"' EXIT

PASS=0
FAIL=0

pass() {
	echo "PASS: $*"
	PASS=$((PASS + 1))
}

fail() {
	echo "FAIL: $*"
	FAIL=$((FAIL + 1))
}

setup_case() {
	local NAME=$1
	CASE_DIR="$TMP_ROOT/$NAME"
	mkdir -p "$CASE_DIR/bin" "$CASE_DIR/state" "$CASE_DIR/synovpn/openvpn" "$CASE_DIR/sysconfig/network-scripts"
	printf '[o1]\nconf_name=TestVPN\nreconnect=yes\n' > "$CASE_DIR/synovpn/openvpn/client.conf"

	cat > "$CASE_DIR/bin/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

	cat > "$CASE_DIR/bin/synovpnc" <<'EOF'
#!/usr/bin/env bash
STATE_DIR=${FAKE_STATE_DIR:?}
echo "synovpnc $*" >> "$STATE_DIR/calls.log"
case "$1" in
	get_conn)
		if [[ -f "$STATE_DIR/connected" ]]; then
			echo "Uptime: 123"
		fi
		;;
	kill_client)
		rm -f "$STATE_DIR/connected"
		;;
	connect)
		touch "$STATE_DIR/connected"
		;;
esac
EOF

	cat > "$CASE_DIR/bin/ip" <<'EOF'
#!/usr/bin/env bash
STATE_DIR=${FAKE_STATE_DIR:?}
echo "ip $*" >> "$STATE_DIR/ip.log"
if [[ $1 != route ]]; then
	echo "unsupported ip command: $*" >&2
	exit 1
fi
shift
case "$1" in
	show)
		shift
		if [[ ${1:-} == default ]]; then
			grep '^default ' "$STATE_DIR/routes" || true
		else
			cat "$STATE_DIR/routes"
		fi
		;;
	del)
		shift
		SPEC="$*"
		if grep -Fxq "$SPEC" "$STATE_DIR/routes"; then
			grep -Fxv "$SPEC" "$STATE_DIR/routes" > "$STATE_DIR/routes.tmp" || true
			mv "$STATE_DIR/routes.tmp" "$STATE_DIR/routes"
		else
			echo "route not found: $SPEC" >&2
			exit 1
		fi
		;;
	replace)
		shift
		if [[ $1 != default ]]; then
			echo "unsupported replace: $*" >&2
			exit 1
		fi
		shift
		GW=
		DEV=
		while [[ $# -gt 0 ]]; do
			case "$1" in
				via) GW=$2; shift 2 ;;
				dev) DEV=$2; shift 2 ;;
				*) shift ;;
			esac
		done
		grep -v '^default ' "$STATE_DIR/routes" > "$STATE_DIR/routes.tmp" || true
		if [[ -n $GW && -n $DEV ]]; then
			printf 'default via %s dev %s\n' "$GW" "$DEV" >> "$STATE_DIR/routes.tmp"
		elif [[ -n $GW ]]; then
			printf 'default via %s\n' "$GW" >> "$STATE_DIR/routes.tmp"
		fi
		mv "$STATE_DIR/routes.tmp" "$STATE_DIR/routes"
		;;
	*)
		echo "unsupported ip route command: $*" >&2
		exit 1
		;;
esac
EOF

	chmod +x "$CASE_DIR/bin/sleep" "$CASE_DIR/bin/synovpnc" "$CASE_DIR/bin/ip"
}

run_script() {
	PATH="$CASE_DIR/bin:$PATH" \
	SYNOVPNC_BIN="$CASE_DIR/bin/synovpnc" \
	SYNOVPN_DIR="$CASE_DIR/synovpn" \
	SYS_NETWORK_FILE="$CASE_DIR/sysconfig/network" \
	SYS_NETWORK_SCRIPTS_DIR="$CASE_DIR/sysconfig/network-scripts" \
	FAKE_STATE_DIR="$CASE_DIR/state" \
	bash "$SCRIPT" > "$CASE_DIR/output.log" 2>&1
	RC=$?
}

assert_contains() {
	local FILE=$1
	local PATTERN=$2
	local LABEL=$3
	if [[ -f $FILE ]] && grep -Fq -- "$PATTERN" "$FILE"; then
		pass "$LABEL"
	else
		fail "$LABEL (missing '$PATTERN' in $FILE)"
	fi
}

assert_not_contains() {
	local FILE=$1
	local PATTERN=$2
	local LABEL=$3
	if [[ -f $FILE ]] && grep -Fq -- "$PATTERN" "$FILE"; then
		fail "$LABEL (found '$PATTERN' in $FILE)"
	else
		pass "$LABEL"
	fi
}

setup_case stuck_route_discovery
cat > "$CASE_DIR/state/routes" <<'EOF'
default via 10.8.0.1 dev tun0
10.8.0.0/20 dev tun0 proto kernel scope link src 10.8.0.2
192.168.1.0/24 dev eth0 proto kernel scope link src 192.168.1.10
203.0.113.5 via 192.168.1.1 dev eth0
EOF
run_script
[[ $RC -eq 1 ]] && pass "stuck route: reconnect exits with success code 1" || fail "stuck route: expected exit 1, got $RC"
assert_contains "$CASE_DIR/state/ip.log" "ip route del default via 10.8.0.1 dev tun0" "stuck route: stale tunnel default removed"
assert_contains "$CASE_DIR/state/ip.log" "ip route replace default via 192.168.1.1 dev eth0" "stuck route: LAN default restored from route table"
assert_not_contains "$CASE_DIR/state/routes" "default via 10.8.0.1 dev tun0" "stuck route: no tunnel default remains"
assert_contains "$CASE_DIR/state/routes" "default via 192.168.1.1 dev eth0" "stuck route: LAN default is active"
assert_contains "$CASE_DIR/state/calls.log" "synovpnc connect --id=o1" "stuck route: reconnect attempted"

setup_case already_on_lan
cat > "$CASE_DIR/state/routes" <<'EOF'
default via 192.168.1.1 dev eth0
192.168.1.0/24 dev eth0 proto kernel scope link src 192.168.1.10
EOF
run_script
[[ $RC -eq 1 ]] && pass "already on LAN: reconnect exits with success code 1" || fail "already on LAN: expected exit 1, got $RC"
assert_not_contains "$CASE_DIR/state/ip.log" "ip route replace" "already on LAN: no route replacement"
assert_not_contains "$CASE_DIR/state/ip.log" "ip route del" "already on LAN: no route deletion"
assert_contains "$CASE_DIR/output.log" "[I] Default route is already using a LAN interface." "already on LAN: repair skipped"

setup_case config_network_file
cat > "$CASE_DIR/state/routes" <<'EOF'
default via 10.8.0.1 dev tun0
192.168.1.0/24 dev eth0 proto kernel scope link src 192.168.1.10
EOF
cat > "$CASE_DIR/sysconfig/network" <<'EOF'
NETWORKING=yes
GATEWAY=192.168.1.254
EOF
run_script
[[ $RC -eq 1 ]] && pass "config file: reconnect exits with success code 1" || fail "config file: expected exit 1, got $RC"
assert_contains "$CASE_DIR/state/ip.log" "ip route replace default via 192.168.1.254" "config file: LAN default restored from /etc/sysconfig/network"
assert_contains "$CASE_DIR/state/routes" "default via 192.168.1.254" "config file: no-device route restored"

setup_case config_ifcfg_file
cat > "$CASE_DIR/state/routes" <<'EOF'
default via 10.8.0.1 dev tun0
192.168.1.0/24 dev eth0 proto kernel scope link src 192.168.1.10
EOF
cat > "$CASE_DIR/sysconfig/network-scripts/ifcfg-eth0" <<'EOF'
DEVICE=eth0
BOOTPROTO=none
GATEWAY="192.168.1.253"
EOF
run_script
[[ $RC -eq 1 ]] && pass "ifcfg file: reconnect exits with success code 1" || fail "ifcfg file: expected exit 1, got $RC"
assert_contains "$CASE_DIR/state/ip.log" "ip route replace default via 192.168.1.253 dev eth0" "ifcfg file: LAN default restored with device"

setup_case no_gateway_found
cat > "$CASE_DIR/state/routes" <<'EOF'
default via 10.8.0.1 dev tun0
192.168.1.0/24 dev eth0 proto kernel scope link src 192.168.1.10
EOF
run_script
[[ $RC -eq 1 ]] && pass "no gateway: reconnect still attempted" || fail "no gateway: expected exit 1, got $RC"
assert_contains "$CASE_DIR/output.log" "Could not determine the LAN gateway" "no gateway: warning emitted"
assert_contains "$CASE_DIR/state/routes" "default via 10.8.0.1 dev tun0" "no gateway: existing route left unchanged"
assert_not_contains "$CASE_DIR/state/ip.log" "ip route replace" "no gateway: no route replacement"

setup_case connected
cat > "$CASE_DIR/state/routes" <<'EOF'
default via 10.8.0.1 dev tun0
192.168.1.0/24 dev eth0 proto kernel scope link src 192.168.1.10
EOF
touch "$CASE_DIR/state/connected"
run_script
[[ $RC -eq 0 ]] && pass "connected: exits without reconnecting (code 0)" || fail "connected: expected exit 0, got $RC"
assert_not_contains "$CASE_DIR/state/calls.log" "kill_client" "connected: no kill_client call"
assert_not_contains "$CASE_DIR/state/ip.log" "ip route" "connected: no routing changes"

echo
echo "Passed: $PASS"
echo "Failed: $FAIL"
[[ $FAIL -eq 0 ]]
