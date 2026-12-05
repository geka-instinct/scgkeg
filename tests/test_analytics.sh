#!/bin/sh
# Analytics: sampling, daily aggregation, retention.
set -u
. "$(dirname "$0")/lib.sh"
write_fixtures

mkdir -p "$NET/wlan1/statistics"
printf '1000\n' > "$NET/wlan1/statistics/rx_bytes"
printf '2000\n' > "$NET/wlan1/statistics/tx_bytes"

run_script analytics.sh sample >/dev/null 2>&1 && pass "first sample recorded" || fail "first sample failed"
sleep 1
printf '5000\n' > "$NET/wlan1/statistics/rx_bytes"
printf '3000\n' > "$NET/wlan1/statistics/tx_bytes"
run_script analytics.sh sample >/dev/null 2>&1 && pass "second sample recorded" || fail "second sample failed"
sleep 1
printf '9000\n' > "$NET/wlan1/statistics/rx_bytes"
printf '4000\n' > "$NET/wlan1/statistics/tx_bytes"
run_script analytics.sh sample >/dev/null 2>&1

assert_eq "$(wc -l < "$STATE/data/analytics.samples" | tr -d ' ')" "3" "raw samples appended"
assert_eq "$(wc -l < "$STATE/data/analytics.daily" | tr -d ' ')" "1" "daily history keeps one row per day"
assert_eq "$(awk -F'|' '{ print $3 }' "$STATE/data/analytics.daily")" "8000" "daily row accumulates the deltas"

status=$(run_script analytics.sh status)
assert_contains "$status" "RX bytes: 9000" "status reports the last counter"
assert_contains "$status" "Sample age:" "status reports sample age"

# A counter that reads back empty must not poison the samples file.
printf '\n' > "$NET/wlan1/statistics/rx_bytes"
before=$(wc -l < "$STATE/data/analytics.samples" | tr -d ' ')
run_script analytics.sh sample >/dev/null 2>&1 \
    && fail "sample recorded with a broken counter" \
    || pass "sample skipped when a counter is unreadable"
assert_eq "$(wc -l < "$STATE/data/analytics.samples" | tr -d ' ')" "$before" "no malformed sample appended"
printf '9000\n' > "$NET/wlan1/statistics/rx_bytes"

run_script analytics.sh prune >/dev/null 2>&1 && pass "prune ran" || fail "prune failed"
assert_eq "$(wc -l < "$STATE/data/analytics.daily" | tr -d ' ')" "1" "prune keeps today"

# --- Per-device accounting (V2-A) -------------------------------------------
# One limited device: MAC aa:bb:cc:dd:ee:01, class 1:100 down, ingress
# police slot pref 10 up. The catch-all pref 999 slot is present too: its
# bytes must never land on a device row.
MAC_A=aa:bb:cc:dd:ee:01
IP_A=192.168.43.5
mkdir -p "$TC_STATE"
printf '%s|500|1:100|wlan1|1700000000\n' "$IP_A" > "$STATE/data/qos.devices"
printf '%s|500|10|wlan1|1700000000\n' "$IP_A" > "$STATE/data/qos.devices.up"
printf 'down|%s|500|%s\nup|%s|500|%s\n' "$MAC_A" "$IP_A" "$MAC_A" "$IP_A" > "$STATE/data/device.bind"
printf '%s|%s|REACHABLE|wlan1|ipv4\n' "$IP_A" "$MAC_A" > "$STATE/data/clients.snapshot"
printf 'class htb 1:100 parent 1:1 rate 500Kbit ceil 500Kbit\n' > "$TC_STATE/classes.wlan1"
printf '1:100 100000\n' > "$TC_STATE/stats.wlan1"
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan1"
printf 'filter parent ffff: protocol ip pref 10 u32 match ip src %s/32 police rate 500Kbit burst 3000b drop flowid :1\n' "$IP_A" > "$TC_STATE/ingressfilters.wlan1"
printf 'filter parent ffff: protocol ip pref 999 u32 match u32 0x0 0x0 police rate 1024Kbit burst 3072b drop flowid :1\n' >> "$TC_STATE/ingressfilters.wlan1"
printf '10 80000 5\n999 999999 0\n' > "$TC_STATE/ingressstats.wlan1"

# Baseline: the first sample records the counters but folds no usage.
run_script analytics.sh sample >/dev/null 2>&1 && pass "baseline sample with device counters" || fail "baseline sample failed"
if [ -f "$STATE/data/analytics.devices" ] && [ -s "$STATE/data/analytics.devices" ]; then
    fail "baseline sample created a device row"
else
    pass "baseline sample creates no device row"
fi
assert_contains "$(cat "$STATE/run/analytics.devices.last")" "$MAC_A|1:100|100000|10|80000|5" "baseline sample records the last counters"

# Deltas fold into one daily row per MAC; the catch-all slot adds nothing.
printf '1:100 250000\n' > "$TC_STATE/stats.wlan1"
printf '10 130000 9\n999 1999999 0\n' > "$TC_STATE/ingressstats.wlan1"
run_script analytics.sh sample >/dev/null 2>&1
assert_eq "$(awk -F'|' -v m="$MAC_A" '$2 == m { print $3 "|" $4 "|" $5 }' "$STATE/data/analytics.devices")" "150000|50000|4" "device deltas fold into the daily row"
assert_eq "$(wc -l < "$STATE/data/analytics.devices" | tr -d ' ')" "1" "catch-all slot creates no device row"

# A counter that went backwards (qdisc rebuild zeroes the counters) must
# not count as negative usage or a huge jump; sampling resumes from the
# new baseline.
printf '1:100 5000\n' > "$TC_STATE/stats.wlan1"
printf '10 1000 1\n999 2999999 0\n' > "$TC_STATE/ingressstats.wlan1"
run_script analytics.sh sample >/dev/null 2>&1
assert_eq "$(awk -F'|' -v m="$MAC_A" '$2 == m { print $3 "|" $4 "|" $5 }' "$STATE/data/analytics.devices")" "150000|50000|4" "counter reset does not jump the daily row"
printf '1:100 15000\n' > "$TC_STATE/stats.wlan1"
printf '10 6000 2\n999 3999999 0\n' > "$TC_STATE/ingressstats.wlan1"
run_script analytics.sh sample >/dev/null 2>&1
assert_eq "$(awk -F'|' -v m="$MAC_A" '$2 == m { print $3 "|" $4 "|" $5 }' "$STATE/data/analytics.devices")" "160000|55000|5" "sampling resumes from the reset baseline"

# The device moves to a new address (hotspot subnet change): the same MAC
# keeps one row, keyed by MAC, not IP.
IP_B=192.168.43.9
printf '%s|500|1:100|wlan1|1700000000\n' "$IP_B" > "$STATE/data/qos.devices"
printf '%s|500|10|wlan1|1700000000\n' "$IP_B" > "$STATE/data/qos.devices.up"
printf 'down|%s|500|%s\nup|%s|500|%s\n' "$MAC_A" "$IP_B" "$MAC_A" "$IP_B" > "$STATE/data/device.bind"
printf '%s|%s|REACHABLE|wlan1|ipv4\n' "$IP_B" "$MAC_A" > "$STATE/data/clients.snapshot"
printf 'filter parent ffff: protocol ip pref 10 u32 match ip src %s/32 police rate 500Kbit burst 3000b drop flowid :1\n' "$IP_B" > "$TC_STATE/ingressfilters.wlan1"
printf 'filter parent ffff: protocol ip pref 999 u32 match u32 0x0 0x0 police rate 1024Kbit burst 3072b drop flowid :1\n' >> "$TC_STATE/ingressfilters.wlan1"
printf '1:100 20000\n' > "$TC_STATE/stats.wlan1"
printf '10 9000 3\n999 4999999 0\n' > "$TC_STATE/ingressstats.wlan1"
run_script analytics.sh sample >/dev/null 2>&1
assert_eq "$(awk -F'|' -v m="$MAC_A" '$2 == m { print $3 "|" $4 "|" $5 }' "$STATE/data/analytics.devices")" "165000|58000|6" "history follows the MAC across an address change"
assert_eq "$(wc -l < "$STATE/data/analytics.devices" | tr -d ' ')" "1" "address change adds no second row"

# The class id is reused by a different MAC: the new MAC starts at zero,
# the old MAC's history is untouched, and the old MAC drops out of the
# last-sample file (its bind row is gone).
MAC_B=bb:bb:cc:dd:ee:02
IP_C=192.168.43.6
printf '%s|500|1:100|wlan1|1700000000\n' "$IP_C" > "$STATE/data/qos.devices"
printf '%s|500|10|wlan1|1700000000\n' "$IP_C" > "$STATE/data/qos.devices.up"
printf 'down|%s|500|%s\nup|%s|500|%s\n' "$MAC_B" "$IP_C" "$MAC_B" "$IP_C" > "$STATE/data/device.bind"
printf '%s|%s|REACHABLE|wlan1|ipv4\n' "$IP_C" "$MAC_B" > "$STATE/data/clients.snapshot"
printf 'filter parent ffff: protocol ip pref 10 u32 match ip src %s/32 police rate 500Kbit burst 3000b drop flowid :1\n' "$IP_C" > "$TC_STATE/ingressfilters.wlan1"
printf 'filter parent ffff: protocol ip pref 999 u32 match u32 0x0 0x0 police rate 1024Kbit burst 3072b drop flowid :1\n' >> "$TC_STATE/ingressfilters.wlan1"
printf '1:100 700000\n' > "$TC_STATE/stats.wlan1"
printf '10 100000 10\n999 5999999 0\n' > "$TC_STATE/ingressstats.wlan1"
run_script analytics.sh sample >/dev/null 2>&1
assert_eq "$(awk -F'|' -v m="$MAC_B" '$2 == m' "$STATE/data/analytics.devices" | wc -l | tr -d ' ')" "0" "a new MAC on a reused class starts at zero, not at the old MAC's bytes"
assert_eq "$(awk -F'|' -v m="$MAC_A" '$2 == m { print $3 "|" $4 "|" $5 }' "$STATE/data/analytics.devices")" "165000|58000|6" "the old MAC's history is untouched by class reuse"
assert_contains "$(cat "$STATE/run/analytics.devices.last")" "$MAC_B|1:100|700000|10|100000|10" "reused class baselines the new MAC"
assert_not_contains "$(cat "$STATE/run/analytics.devices.last")" "$MAC_A" "removed device drops out of the last file"

# An unrecorded class (no qos.devices row, no bind) is skipped, not
# attributed to anyone; device-counters still exits 0.
printf 'class htb 1:100 parent 1:1 rate 500Kbit ceil 500Kbit\nclass htb 1:101 parent 1:1 rate 256Kbit ceil 256Kbit\n' > "$TC_STATE/classes.wlan1"
printf '1:100 710000\n1:101 12345\n' > "$TC_STATE/stats.wlan1"
run_script qos_engine.sh device-counters wlan1 >/dev/null 2>&1 \
    && pass "device-counters exits 0 with an unresolvable class" \
    || fail "device-counters failed with an unresolvable class"
out=$(run_script qos_engine.sh device-counters wlan1 2>/dev/null)
assert_contains "$out" "$MAC_B|1:100|710000|10|100000|10" "device-counters reports the resolvable device"
assert_not_contains "$out" "1:101" "device-counters skips an unrecorded class"
run_script analytics.sh sample >/dev/null 2>&1
assert_eq "$(awk -F'|' -v m="$MAC_B" '$2 == m { print $3 "|" $4 "|" $5 }' "$STATE/data/analytics.devices")" "10000|0|0" "the reused class accrues to the new MAC only"
assert_eq "$(wc -l < "$STATE/data/analytics.devices" | tr -d ' ')" "2" "unresolvable class adds no row"

# Prune: per-device rows share the 30-day daily retention.
printf '2025-01-01|%s|1|1|0\n' "$MAC_A" >> "$STATE/data/analytics.devices"
run_script analytics.sh prune >/dev/null 2>&1 && pass "prune ran with device rows" || fail "prune failed with device rows"
assert_not_contains "$(cat "$STATE/data/analytics.devices")" "2025-01-01" "prune drops per-device rows older than 30 days"
assert_contains "$(cat "$STATE/data/analytics.devices")" "$MAC_A" "prune keeps today's per-device rows"

# Engine-side data surface: devices, history devices, status.
devices=$(run_script analytics.sh devices)
assert_contains "$devices" "$MAC_A|165000|58000|6" "devices prints today's per-device rows"
assert_contains "$devices" "$MAC_B|10000|0|0" "devices prints the second MAC's row"
hist=$(run_script analytics.sh history devices)
assert_contains "$hist" "$MAC_A" "history devices prints the per-device rows"
status=$(run_script analytics.sh status)
assert_contains "$status" "Per-device today:" "status shows the per-device section"
assert_contains "$status" "$MAC_A" "status lists the per-device MAC"
assert_contains "$status" "Per-device rows: 2" "status counts per-device rows"

# The interface daily row is unaffected by device sampling.
assert_eq "$(awk -F'|' '{ print $3 }' "$STATE/data/analytics.daily")" "8000" "interface daily row is unaffected by device sampling"

finish
