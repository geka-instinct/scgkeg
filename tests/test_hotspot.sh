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

# Android keeps the default route out of the main table. The kernel still knows
# which device the internet leaves through, and the station interface must not
# be mistaken for the access point (that shaped the phone's own Wi-Fi).
cat > "$FIXTURE/addrs" <<'EOF'
30: wlan0    inet 192.168.1.8/24 brd 192.168.1.255 scope global wlan0
32: wlan2    inet 10.249.89.166/24 brd 10.249.89.255 scope global wlan2
EOF
cat > "$FIXTURE/links" <<'EOF'
30: wlan0: <BROADCAST,UP>
32: wlan2: <BROADCAST,UP>
EOF
: > "$FIXTURE/default"
printf '1.1.1.1 via 192.168.1.1 dev wlan0 src 192.168.1.8 uid 0\n' > "$FIXTURE/getroute"
iface=$(run_script hotspot.sh detect 2>/dev/null)
assert_eq "$iface" "wlan2" "route get names the upstream, so the AP is chosen"

printf 'default via 192.168.1.1 dev wlan0 proto static\n' > "$FIXTURE/routes.all"
iface=$(run_script hotspot.sh detect 2>/dev/null)
assert_eq "$iface" "wlan2" "route table all is the last resort for the upstream"

printf 'iface=wlan2\n' > "$STATE/config/settings.conf"
iface=$(run_script hotspot.sh detect 2>/dev/null)
assert_eq "$iface" "wlan2" "settings.conf iface pins the interface"
rm -f "$STATE/config/settings.conf"

# A steady cycle must not write the same summary line every 30 s.
write_fixtures
run_script hotspot.sh reconcile >/dev/null 2>&1
run_script hotspot.sh reconcile >/dev/null 2>&1
run_script hotspot.sh reconcile >/dev/null 2>&1
assert_eq "$(grep -c 'hotspot reconciled' "$SCGKEG_LOG_FILE")" "1" "reconcile logs once while nothing changes"

printf '192.168.43.99 dev wlan1 lladdr aa:bb:cc:dd:ee:99 REACHABLE\n' >> "$FIXTURE/neigh.wlan1"
run_script hotspot.sh reconcile >/dev/null 2>&1
assert_eq "$(grep -c 'hotspot reconciled' "$SCGKEG_LOG_FILE")" "2" "reconcile logs when the client count changes"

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
