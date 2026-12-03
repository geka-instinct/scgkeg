#!/bin/sh
# Interface selection and neighbour parsing.
set -u
. "$(dirname "$0")/lib.sh"
write_fixtures

iface=$(run_script hotspot.sh detect 2>/dev/null)
assert_eq "$iface" "wlan1" "hotspot interface wins over the default-route interface"

cat > "$FIXTURE/addrs" <<'EOF'
4: wlan0    inet 192.168.1.24/24 brd 192.168.1.255 scope global wlan0
EOF
cat > "$FIXTURE/links" <<'EOF'
1: lo: <LOOPBACK,UP>
4: wlan0: <BROADCAST,UP>
EOF
if run_script hotspot.sh detect >/dev/null 2>&1; then
    fail "detect selected the upstream interface as the hotspot"
else
    pass "detect refuses to use the upstream interface"
fi

write_fixtures
run_script hotspot.sh reconcile >/dev/null 2>&1
snapshot="$STATE/data/clients.snapshot"
assert_eq "$(wc -l < "$snapshot" | tr -d ' ')" "3" "snapshot keeps two IPv4 clients and one IPv6 entry"
assert_contains "$(cat "$snapshot")" "aa:bb:cc:dd:ee:01" "reachable client recorded"
assert_not_contains "$(cat "$snapshot")" "192.168.43.7" "FAILED neighbour is not a client"

run_script device_manager.sh refresh >/dev/null 2>&1
devices="$STATE/data/devices.conf"
assert_eq "$(wc -l < "$devices" | tr -d ' ')" "2" "one record per physical device (IPv6 entry folded in)"
assert_contains "$(cat "$devices")" "mac:aa:bb:cc:dd:ee:01" "MAC is the identity"
assert_not_contains "$(cat "$devices")" "fe80" "IPv6 link-local is not a device row"

cat > "$FIXTURE/neigh.wlan1" <<'EOF'
192.168.43.5 dev wlan1 lladdr aa:bb:cc:dd:ee:01 REACHABLE
EOF
run_script device_manager.sh refresh >/dev/null 2>&1
assert_eq "$(wc -l < "$devices" | tr -d ' ')" "2" "offline device is retained"
assert_contains "$(cat "$devices")" "offline" "missing device is marked offline"

finish
