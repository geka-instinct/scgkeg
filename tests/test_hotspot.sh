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

# Real device: `ip route show default` printed the whole main table (no default
# line), and the first "dev" was the access point. It must not become upstream.
printf '10.249.89.0/24 dev wlan2 proto kernel scope link src 10.249.89.166\n192.168.1.0/24 dev wlan0 proto kernel scope link src 192.168.1.8\n' > "$FIXTURE/default"
upstream=$(run_script hotspot.sh status 2>/dev/null | sed -n 's/^Upstream (default route): //p')
assert_eq "$upstream" "wlan0" "a table dump without a default line does not name the AP as upstream"
iface=$(run_script hotspot.sh detect 2>/dev/null)
assert_eq "$iface" "wlan2" "the AP is still selected when ip ignores the default selector"
: > "$FIXTURE/default"

# An old iface= line in settings.conf is ignored: nothing reads an interface name.
printf 'iface=wlan0\n' > "$STATE/config/settings.conf"
iface=$(run_script hotspot.sh detect 2>/dev/null)
assert_eq "$iface" "wlan2" "a leftover iface= setting is ignored, the interface is detected"
rm -f "$STATE/config/settings.conf"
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
started=$(cat "$STATE/run/hotspot_started" 2>/dev/null)
case "$started" in
    ''|*[!0-9]*) fail "hotspot start time not recorded" ;;
    *) pass "hotspot start time recorded" ;;
esac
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

# --- list shows recorded devices even with no timers -------------------
# Regression (seen on-device 20:38/20:55): `list` printed only its header
# while a device record existed. list_devices() fed timers.conf to awk as
# the first file and used the FNR==NR idiom to tell the files apart; with
# no timers file the first file is empty, so FNR==NR stays true for every
# device row and each one is swallowed as a "timers" record. The awk array
# was also named `exp`, which collides with awk's builtin exp() function.
printf 'mac:aa:bb:cc:dd:ee:01|192.168.43.5|aa:bb:cc:dd:ee:01|online|wlan1|200kps|-|1000\n' > "$devices"
rm -f "$STATE/data/timers.conf"
listing=$(run_script device_manager.sh status 2>/dev/null)
assert_contains "$listing" "192.168.43.5" "list shows the recorded device with no timers file"
assert_contains "$listing" "200kps" "list shows the installed policy with no timers file"
assert_contains "$listing" "ID|IP|MAC" "list still prints its header"

# With a timer set, the row is still shown and the TIMER column counts down.
now=$(date +%s 2>/dev/null || echo 0)
printf 'device|192.168.43.5|%s|restore\n' "$((now + 7200))" > "$STATE/data/timers.conf"
listing=$(run_script device_manager.sh status 2>/dev/null)
assert_contains "$listing" "192.168.43.5" "list shows the device with a timer set"
case "$listing" in
    *"1000|1h59m"*|*"1000|2h00m"*) pass "timer column counts down from two hours" ;;
    *) fail "timer column counts down from two hours (got: $listing)" ;;
esac

# The full `list` path (refresh, then print) shows the device too.
listing=$(run_script device_manager.sh list 2>/dev/null)
assert_contains "$listing" "192.168.43.5" "list shows the device after refresh"
rm -f "$STATE/data/timers.conf"

# --- the cached interface and the client count ---------------------------
# `active` is the one-`cat` read the WebUI uses on every refresh, instead of
# a full detect. The status count is one row per MAC: the snapshot keeps the
# IPv6 link-local row of a phone (the unshaped-IPv6 check reads it), but a
# phone with both an IPv4 and an fe80 neighbour entry is one client.
write_fixtures
run_script hotspot.sh reconcile >/dev/null 2>&1
assert_eq "$(run_script hotspot.sh active 2>/dev/null)" "wlan1" "active prints the cached hotspot interface"
rm -f "$STATE/run/active_iface"
if run_script hotspot.sh active >/dev/null 2>&1; then
    fail "active fails with no cached interface"
else
    pass "active fails with no cached interface"
fi
run_script hotspot.sh reconcile >/dev/null 2>&1
status=$(run_script hotspot.sh status 2>/dev/null)
assert_contains "$status" "Clients: 2" "status counts one row per MAC, not one per neighbour entry"
assert_not_contains "$status" "fe80" "the IPv6 link-local row is not a second client in status"

# --- list is a pure read --------------------------------------------------
# list used to refresh first, which ran a full hotspot reconcile on every
# call — and the WebUI called list right after an apply that had already
# refreshed. One device-tab Apply paid for three reconciles.
printf 'mac:aa:bb:cc:dd:ee:01|192.168.43.5|aa:bb:cc:dd:ee:01|online|wlan1|200kps|-|1000\n' > "$devices"
listing=$(run_script device_manager.sh list 2>/dev/null)
assert_contains "$listing" "192.168.43.5" "list prints the recorded device"
assert_eq "$(cat "$devices")" "mac:aa:bb:cc:dd:ee:01|192.168.43.5|aa:bb:cc:dd:ee:01|online|wlan1|200kps|-|1000" "list does not rebuild the records"

# --- device identity: vendor, DHCP name, confidence ----------------------
# 00:13:77 is a Samsung OUI (real MAC, table hit); aa:bb:cc:dd:ee:01 is
# locally administered (second hex digit a), so its OUI says nothing and
# the name is only a likely model; 00:11:22 is a real MAC outside the
# table with no name, so it stays unknown.
cat > "$FIXTURE/dnsmasq.leases" <<'EOF'
1700000000 00:13:77:aa:bb:01 192.168.43.5 Galaxy-S23 *
1700000000 aa:bb:cc:dd:ee:01 192.168.43.6 Redmi-Note-12 *
EOF
export SCGKEG_DHCP_LEASES="$FIXTURE/dnsmasq.leases"
printf '%s\n' \
    'mac:00:13:77:aa:bb:01|192.168.43.5|00:13:77:aa:bb:01|REACHABLE|wlan1|-|-|1000' \
    'mac:aa:bb:cc:dd:ee:01|192.168.43.6|aa:bb:cc:dd:ee:01|REACHABLE|wlan1|-|-|1000' \
    'mac:00:11:22:33:44:55|192.168.43.7|00:11:22:33:44:55|REACHABLE|wlan1|-|-|1000' > "$devices"
listing=$(run_script device_manager.sh list 2>/dev/null)
assert_contains "$listing" "ID|IP|MAC|STATE|INTERFACE|POLICY|QUOTA|LAST_SEEN|TIMER|VENDOR|NAME|BADGE" "list header names the identity fields"
assert_contains "$listing" "|Samsung|Galaxy S23|confirmed" "real MAC with an OUI hit shows the vendor as confirmed"
assert_contains "$listing" "|Random MAC|Redmi Note 12|likely" "randomized MAC is labelled, never guessed; the DHCP name is a likely model"
assert_contains "$listing" "|Unknown||unknown" "a real MAC outside the table with no name is unknown"
unset SCGKEG_DHCP_LEASES
write_fixtures
run_script hotspot.sh reconcile >/dev/null 2>&1
run_script device_manager.sh refresh >/dev/null 2>&1



# --- the access point is chosen by evidence, not by name order --------
cat > "$FIXTURE/addrs" <<'EOF'
1: lo    inet 127.0.0.1/8 scope host lo
30: wlan0    inet 192.168.1.8/24 brd 192.168.1.255 scope global wlan0
32: wlan2    inet 10.249.89.166/24 brd 10.249.89.255 scope global wlan2
EOF
cat > "$FIXTURE/links" <<'EOF'
1: lo: <LOOPBACK,UP>
30: wlan0: <BROADCAST,UP>
32: wlan2: <BROADCAST,UP>
EOF
: > "$FIXTURE/default"
printf '1.1.1.1 via 192.168.1.1 dev wlan0 src 192.168.1.8 uid 0\n' > "$FIXTURE/getroute"
printf 'default via 192.168.1.1 dev wlan0 proto static\n' > "$FIXTURE/routes.all"
printf 'Interface wlan2\n\ttype AP\n' > "$FIXTURE/iw.wlan2"
printf '192.168.43.5 dev wlan2 lladdr aa:bb:cc:dd:ee:01 REACHABLE\n192.168.1.1 dev wlan2 lladdr 74:b5:7e:07:ae:48 REACHABLE\n' > "$FIXTURE/neigh.wlan2"
assert_eq "$(run_script hotspot.sh detect 2>/dev/null)" "wlan2" "the access point wins over the station interface"
explain=$(run_script hotspot.sh explain 2>&1)
assert_contains "$explain" "wlan0: excluded (upstream)" "the station link is excluded as upstream"
assert_contains "$explain" "wlan2: score=" "the access point carries evidence"
assert_contains "$explain" "neighbours=1" "the router is not counted as a station"

# --- a cellular link is never a hotspot -------------------------------
cat >> "$FIXTURE/addrs" <<'EOF'
40: rmnet_data1    inet 10.20.30.40/24 brd 10.20.30.255 scope global rmnet_data1
EOF
cat >> "$FIXTURE/links" <<'EOF'
40: rmnet_data1: <BROADCAST,UP>
EOF
mkdir -p "$TC_STATE"
printf 'qdisc htb 1: dev rmnet_data1 root refcnt 32 r2q 10 default 10\n' > "$TC_STATE/qdisc.rmnet_data1"
assert_eq "$(run_script hotspot.sh detect 2>/dev/null)" "wlan2" "a cellular link is never selected"
assert_contains "$(run_script hotspot.sh explain 2>&1)" "rmnet_data1: excluded (cellular)" "the cellular link is named as excluded"
status=$(run_script qos_engine.sh status 2>&1)
assert_contains "$status" "Foreign roots (not touched): rmnet_data1(htb)" "a foreign root is reported"
assert_contains "$(cat "$TC_STATE/qdisc.rmnet_data1")" "htb" "the foreign root is left untouched"

# --- the router and non-private neighbours are not clients ------------
run_script hotspot.sh reconcile >/dev/null 2>&1
snapshot=$(cat "$STATE/data/clients.snapshot")
assert_contains "$snapshot" "192.168.43.5" "the hotspot client is listed"
assert_not_contains "$snapshot" "192.168.1.1" "the upstream gateway is not a client"

printf '192.168.43.9 dev wlan2 lladdr aa:bb:cc:dd:ee:09 REACHABLE\n8.8.8.8 dev wlan2 lladdr aa:bb:cc:dd:ee:99 REACHABLE\n' >> "$FIXTURE/neigh.wlan2"
run_script hotspot.sh reconcile >/dev/null 2>&1
snapshot=$(cat "$STATE/data/clients.snapshot")
assert_contains "$snapshot" "192.168.43.9" "a second client in the hotspot is listed"
assert_not_contains "$snapshot" "8.8.8.8" "a public address is not a client"

# --- one empty discovery does not wipe the state ----------------------
: > "$FIXTURE/addrs"
: > "$FIXTURE/links"
: > "$SCGKEG_LOG_FILE"
run_script hotspot.sh reconcile >/dev/null 2>&1 && fail "an empty cycle reported success" || pass "an empty cycle reports failure"
assert_contains "$(cat "$SCGKEG_LOG_FILE")" "keeping the last choice" "the empty cycle is logged once"
[ -f "$STATE/run/active_iface" ] && pass "one empty cycle keeps the last choice" || fail "one empty cycle cleared the state"
run_script hotspot.sh reconcile >/dev/null 2>&1
run_script hotspot.sh reconcile >/dev/null 2>&1
run_script hotspot.sh reconcile >/dev/null 2>&1
[ -f "$STATE/run/active_iface" ] && fail "the state survived past the grace period" || pass "the state is cleared after the grace period"

# --- hardening: odd names, USB tether, P2P group owner, no iw ---------
reset_net() {
    rm -f "$FIXTURE"/iw.* "$FIXTURE"/neigh.* "$FIXTURE/default" "$FIXTURE/routes.all"
    : > "$FIXTURE/default"
    printf '1.1.1.1 via 192.168.1.1 dev %s src 192.168.1.8 uid 0\n' "$1" > "$FIXTURE/getroute"
    printf 'default via 192.168.1.1 dev %s proto static\n' "$1" > "$FIXTURE/routes.all"
}
# Unusual names: the station is "foo0", the access point "bar1". Nothing here
# looks like wlan/ap, so only kernel evidence can tell them apart.
cat > "$FIXTURE/addrs" <<'EOF'
30: foo0    inet 192.168.1.8/24 brd 192.168.1.255 scope global foo0
32: bar1    inet 10.249.89.166/24 brd 10.249.89.255 scope global bar1
EOF
printf '30: foo0: <BROADCAST,UP>\n32: bar1: <BROADCAST,UP>\n' > "$FIXTURE/links"
reset_net foo0
printf 'Interface foo0\n\ttype managed\n' > "$FIXTURE/iw.foo0"
printf 'Interface bar1\n\ttype AP\n' > "$FIXTURE/iw.bar1"
assert_eq "$(run_script hotspot.sh detect 2>/dev/null)" "bar1" "unusual interface names: iw type decides"

# Same, but the upstream is cellular and iw reports nothing: the interface that
# owns the gateway's subnet is still the station.
cat > "$FIXTURE/addrs" <<'EOF'
30: foo0    inet 192.168.1.8/24 brd 192.168.1.255 scope global foo0
32: bar1    inet 10.249.89.166/24 brd 10.249.89.255 scope global bar1
EOF
reset_net rmnet_data0
assert_eq "$(run_script hotspot.sh detect 2>/dev/null)" "bar1" "no iw and a cellular default route: the gateway subnet marks the station"
assert_contains "$(run_script hotspot.sh explain 2>&1)" "foo0: excluded (station" "explain names the station exclusion"

# A managed link is excluded even when the AP is idle and has no stations.
reset_net foo0
printf 'Interface foo0\n\ttype managed\n' > "$FIXTURE/iw.foo0"
printf 'Interface bar1\n\ttype AP\n' > "$FIXTURE/iw.bar1"
assert_eq "$(run_script hotspot.sh detect 2>/dev/null)" "bar1" "an idle AP with zero clients is still selected"

# Wi-Fi Direct group owner counts as an access point; the P2P device does not.
cat > "$FIXTURE/addrs" <<'EOF'
30: wlan0    inet 192.168.1.8/24 brd 192.168.1.255 scope global wlan0
33: p2p-wlan0-0    inet 192.168.49.1/24 brd 192.168.49.255 scope global p2p-wlan0-0
EOF
printf '30: wlan0: <BROADCAST,UP>\n33: p2p-wlan0-0: <BROADCAST,UP>\n' > "$FIXTURE/links"
reset_net wlan0
printf 'Interface wlan0\n\ttype managed\n' > "$FIXTURE/iw.wlan0"
printf 'Interface p2p-wlan0-0\n\ttype P2P-GO\n' > "$FIXTURE/iw.p2p-wlan0-0"
assert_eq "$(run_script hotspot.sh detect 2>/dev/null)" "p2p-wlan0-0" "a Wi-Fi Direct group owner is a hotspot"

# USB tethering (rndis) while the phone is on Wi-Fi.
cat > "$FIXTURE/addrs" <<'EOF'
30: wlan0    inet 192.168.1.8/24 brd 192.168.1.255 scope global wlan0
35: rndis0    inet 192.168.42.129/24 brd 192.168.42.255 scope global rndis0
EOF
printf '30: wlan0: <BROADCAST,UP>\n35: rndis0: <BROADCAST,UP>\n' > "$FIXTURE/links"
reset_net wlan0
printf '192.168.42.20 dev rndis0 lladdr aa:bb:cc:00:00:09 REACHABLE\n' > "$FIXTURE/neigh.rndis0"
assert_eq "$(run_script hotspot.sh detect 2>/dev/null)" "rndis0" "USB tethering is chosen over the station"

# Bluetooth PAN.
cat > "$FIXTURE/addrs" <<'EOF'
30: wlan0    inet 192.168.1.8/24 brd 192.168.1.255 scope global wlan0
36: bt-pan    inet 192.168.44.1/24 brd 192.168.44.255 scope global bt-pan
EOF
printf '30: wlan0: <BROADCAST,UP>\n36: bt-pan: <BROADCAST,UP>\n' > "$FIXTURE/links"
reset_net wlan0
assert_eq "$(run_script hotspot.sh detect 2>/dev/null)" "bt-pan" "Bluetooth tethering is chosen over the station"

# Bridged hotspot: the bridge carries the address, the AP port has none.
cat > "$FIXTURE/addrs" <<'EOF'
30: wlan0    inet 192.168.1.8/24 brd 192.168.1.255 scope global wlan0
40: br0    inet 192.168.50.1/24 brd 192.168.50.255 scope global br0
EOF
printf '30: wlan0: <BROADCAST,UP>\n40: br0: <BROADCAST,UP>\n41: wlan2: <BROADCAST,UP>\n' > "$FIXTURE/links"
reset_net wlan0
printf 'Interface wlan0\n\ttype managed\n' > "$FIXTURE/iw.wlan0"
assert_eq "$(run_script hotspot.sh detect 2>/dev/null)" "br0" "a bridged hotspot is shaped on the bridge that has the address"

# --- IPv6 neighbours are recorded with their family ----------------------
write_fixtures
printf '2001:db8::5 dev wlan1 lladdr aa:bb:cc:dd:ee:05 REACHABLE\n' >> "$FIXTURE/neigh.wlan1"
run_script hotspot.sh reconcile >/dev/null 2>&1
snapshot=$(cat "$STATE/data/clients.snapshot")
assert_contains "$snapshot" "2001:db8::5|aa:bb:cc:dd:ee:05|REACHABLE|wlan1|ipv6" "a global IPv6 neighbour is recorded with its family"
assert_contains "$(run_script hotspot.sh status 2>/dev/null)" "Clients: 3" "a global IPv6 neighbour counts as its own client"

# --- upstream route lookups are cached per process -----------------------
# Wrap the ip mock with a counter: one detect used to run `ip route ...`
# again per candidate. With the per-process cache it is a handful of
# lookups (show default, show table all, route get as fallback).
write_fixtures
mv "$BIN/ip" "$BIN/ip.real"
{
    printf '#!/bin/sh\n'
    printf 'printf "%%s\\n" "$*" >> "%s"\n' "$TMP/ip.calls"
    printf 'exec "%s/ip.real" "$@"\n' "$BIN"
} > "$BIN/ip"
chmod 0755 "$BIN/ip"
: > "$TMP/ip.calls"
run_script hotspot.sh detect >/dev/null 2>&1
n=$(grep -c '^route' "$TMP/ip.calls" 2>/dev/null || true)
[ "$n" -le 4 ] && pass "one detect runs $n route lookups (upstream cached)" || fail "detect ran $n route lookups; the upstream cache is not working"

finish
