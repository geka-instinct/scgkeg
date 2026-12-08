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

# --- Weekly per-device history (V2-C) ---------------------------------------
# Fixture: analytics.devices rows written directly (the V2-A contract
# day|mac|down|up|drops), as if the V2-A sampler had folded them. The clock
# is faked so the retention window is deterministic no matter when the
# suite runs: today is 2026-12-04 (Friday) and retention is 62 days, so the
# cutoff day is 2026-10-03. The fake date only answers the formats common.sh uses and
# delegates everything else to the real date.
set_fake_today() {
    fake_ymd="$1"
    fake_epoch=$(date -u -d "$fake_ymd 12:00 UTC" +%s)
    cat > "$BIN/fakedate" <<EOF
#!/bin/sh
case "\$1" in
    '+%s') printf '%s\n' "$fake_epoch" ;;
    '+%Y-%m-%d %H:%M:%S') printf '%s 12:00:00\n' "$fake_ymd" ;;
    '+%Y-%m-%d') printf '%s\n' "$fake_ymd" ;;
    *) exec date "\$@" ;;
esac
EOF
    chmod 0755 "$BIN/fakedate"
    export SCGKEG_DATE="$BIN/fakedate"
}

MAC_A=aa:bb:cc:dd:ee:01
MAC_B=bb:bb:cc:dd:ee:02

# No devices file yet: the weekly view prints nothing and still succeeds.
set_fake_today 2026-12-04
assert_eq "$(run_script analytics.sh history devices-weekly)" "" "weekly history is empty without a devices file"
run_script analytics.sh history devices-weekly >/dev/null 2>&1 \
    && pass "weekly history succeeds without a devices file" \
    || fail "weekly history failed without a devices file"

cat > "$STATE/data/analytics.devices" <<EOF
2026-10-02|$MAC_A|999999|99999|99
2026-10-03|$MAC_A|222|22|2
2026-11-04|$MAC_A|111|11|1
2026-11-23|$MAC_A|1000|100|1
2026-11-25|$MAC_A|2000|200|2
2026-11-29|$MAC_A|4000|400|4
2026-11-30|$MAC_A|10000|1000|10
2026-12-01|$MAC_A|2000|200|2
2026-12-04|$MAC_A|5000|500|5
2026-11-24|$MAC_B|300|30|0
this is not a row
2026-02-30|$MAC_A|777|77|7
2026-11-26|$MAC_A|notanumber|5|0
EOF

expected_weekly=$(printf '%s\n' \
    "2026-09-28|$MAC_A|222|22|2|1" \
    "2026-11-02|$MAC_A|111|11|1|1" \
    "2026-11-23|$MAC_A|7000|700|7|3" \
    "2026-11-23|$MAC_B|300|30|0|1" \
    "2026-11-30|$MAC_A|17000|1700|17|3")
assert_eq "$(run_script analytics.sh history devices-weekly)" "$expected_weekly" \
    "weekly history aggregates days into Monday-start weeks"

weekly=$(run_script analytics.sh history devices-weekly)
# The Sunday row (2026-11-29) stays in the week starting 2026-11-23, while
# the Monday row (2026-11-30) opens a new week.
assert_contains "$weekly" "2026-11-23|$MAC_A|7000|700|7|3" "Sunday row stays in the previous week"
assert_contains "$weekly" "2026-11-30|$MAC_A|17000|1700|17|3" "Monday row opens a new week"
# The week starting 2026-11-30 spans the November/December boundary.
assert_contains "$weekly" "2026-11-30|$MAC_A|17000|1700|17|3" "week rolls over the month boundary"
# Partial weeks show how many daily rows they hold: 3 of 7 days for MAC_A,
# a single day for MAC_B, and MAC_B has no row at all in the later week.
assert_contains "$weekly" "2026-11-23|$MAC_B|300|30|0|1" "device with one day shows a one-day partial week"
assert_eq "$(printf '%s\n' "$weekly" | awk -F'|' -v m="$MAC_B" '$1 == "2026-11-30" && $2 == m' | wc -l | tr -d ' ')" "0" "device absent from a week has no row for it"
# Retention boundary: the 2026-10-02 row (one day before the cutoff) is
# excluded, the 2026-10-03 row (exactly at the cutoff) is included.
assert_not_contains "$weekly" "999999" "row older than the retention window is excluded"
assert_contains "$weekly" "2026-09-28|$MAC_A|222|22|2|1" "row exactly at the retention cutoff is included"
# Malformed rows never leak into the totals.
assert_not_contains "$weekly" "777" "impossible calendar day is skipped"
assert_not_contains "$weekly" "notanumber" "non-numeric byte count is skipped"

# Optional MAC filter, case-insensitive; an unknown MAC prints nothing.
expected_a=$(printf '%s\n' \
    "2026-09-28|$MAC_A|222|22|2|1" \
    "2026-11-02|$MAC_A|111|11|1|1" \
    "2026-11-23|$MAC_A|7000|700|7|3" \
    "2026-11-30|$MAC_A|17000|1700|17|3")
assert_eq "$(run_script analytics.sh history devices-weekly "$MAC_A")" "$expected_a" \
    "weekly history filters to one MAC"
assert_eq "$(run_script analytics.sh history devices-weekly "AA:BB:CC:DD:EE:01")" "$expected_a" \
    "weekly history MAC filter is case-insensitive"
assert_eq "$(run_script analytics.sh history devices-weekly "cc:cc:cc:cc:cc:cc")" "" \
    "weekly history prints nothing for an unknown MAC"

# Week rollover across the year boundary: with today moved to 2027-01-04
# (Monday), the week starting Monday 2026-12-28 runs to Sunday 2027-01-03.
set_fake_today 2027-01-04
cat > "$STATE/data/analytics.devices" <<EOF
2026-12-28|$MAC_A|100|10|1
2027-01-01|$MAC_A|200|20|2
2027-01-03|$MAC_A|300|30|3
2027-01-04|$MAC_A|400|40|4
EOF
expected_year=$(printf '%s\n' \
    "2026-12-28|$MAC_A|600|60|6|3" \
    "2027-01-04|$MAC_A|400|40|4|1")
assert_eq "$(run_script analytics.sh history devices-weekly)" "$expected_year" \
    "week rolls over the year boundary"

run_script analytics.sh history devices-week >/dev/null 2>&1 \
    && fail "unknown history kind succeeded" \
    || pass "unknown history kind is rejected"
# Leave the V2-A tests a fresh analytics.devices and the real date.
rm -f "$STATE/data/analytics.devices"
unset SCGKEG_DATE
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
printf '10 80000 80 5\n999 999999 0\n' > "$TC_STATE/ingressstats.wlan1"

# Baseline: the first sample records the counters but folds no usage.
run_script analytics.sh sample >/dev/null 2>&1 && pass "baseline sample with device counters" || fail "baseline sample failed"
if [ -f "$STATE/data/analytics.devices" ] && [ -s "$STATE/data/analytics.devices" ]; then
    fail "baseline sample created a device row"
else
    pass "baseline sample creates no device row"
fi
assert_contains "$(cat "$STATE/run/analytics.devices.last")" "$MAC_A|1:100|100000|10|75000|5" "baseline sample records the last counters"

# Deltas fold into one daily row per MAC; the catch-all slot adds nothing.
printf '1:100 250000\n' > "$TC_STATE/stats.wlan1"
printf '10 130000 130 9\n999 1999999 0\n' > "$TC_STATE/ingressstats.wlan1"
run_script analytics.sh sample >/dev/null 2>&1
assert_eq "$(awk -F'|' -v m="$MAC_A" '$2 == m { print $3 "|" $4 "|" $5 }' "$STATE/data/analytics.devices")" "150000|46000|4" "device deltas fold into the daily row"
assert_eq "$(wc -l < "$STATE/data/analytics.devices" | tr -d ' ')" "1" "catch-all slot creates no device row"

# A counter that went backwards (qdisc rebuild zeroes the counters) must
# not count as negative usage or a huge jump; sampling resumes from the
# new baseline.
printf '1:100 5000\n' > "$TC_STATE/stats.wlan1"
printf '10 1000 1 1\n999 2999999 0\n' > "$TC_STATE/ingressstats.wlan1"
run_script analytics.sh sample >/dev/null 2>&1
assert_eq "$(awk -F'|' -v m="$MAC_A" '$2 == m { print $3 "|" $4 "|" $5 }' "$STATE/data/analytics.devices")" "150000|46000|4" "counter reset does not jump the daily row"
printf '1:100 15000\n' > "$TC_STATE/stats.wlan1"
printf '10 6000 6 2\n999 3999999 0\n' > "$TC_STATE/ingressstats.wlan1"
run_script analytics.sh sample >/dev/null 2>&1
assert_eq "$(awk -F'|' -v m="$MAC_A" '$2 == m { print $3 "|" $4 "|" $5 }' "$STATE/data/analytics.devices")" "160000|50000|5" "sampling resumes from the reset baseline"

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
printf '10 9000 9 3\n999 4999999 0\n' > "$TC_STATE/ingressstats.wlan1"
run_script analytics.sh sample >/dev/null 2>&1
assert_eq "$(awk -F'|' -v m="$MAC_A" '$2 == m { print $3 "|" $4 "|" $5 }' "$STATE/data/analytics.devices")" "165000|52000|6" "history follows the MAC across an address change"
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
printf '10 100000 100 10\n999 5999999 0\n' > "$TC_STATE/ingressstats.wlan1"
run_script analytics.sh sample >/dev/null 2>&1
assert_eq "$(awk -F'|' -v m="$MAC_B" '$2 == m' "$STATE/data/analytics.devices" | wc -l | tr -d ' ')" "0" "a new MAC on a reused class starts at zero, not at the old MAC's bytes"
assert_eq "$(awk -F'|' -v m="$MAC_A" '$2 == m { print $3 "|" $4 "|" $5 }' "$STATE/data/analytics.devices")" "165000|52000|6" "the old MAC's history is untouched by class reuse"
assert_contains "$(cat "$STATE/run/analytics.devices.last")" "$MAC_B|1:100|700000|10|90000|10" "reused class baselines the new MAC"
assert_not_contains "$(cat "$STATE/run/analytics.devices.last")" "$MAC_A" "removed device drops out of the last file"

# An unrecorded class (no qos.devices row, no bind) is skipped, not
# attributed to anyone; device-counters still exits 0.
printf 'class htb 1:100 parent 1:1 rate 500Kbit ceil 500Kbit\nclass htb 1:101 parent 1:1 rate 256Kbit ceil 256Kbit\n' > "$TC_STATE/classes.wlan1"
printf '1:100 710000\n1:101 12345\n' > "$TC_STATE/stats.wlan1"
run_script qos_engine.sh device-counters wlan1 >/dev/null 2>&1 \
    && pass "device-counters exits 0 with an unresolvable class" \
    || fail "device-counters failed with an unresolvable class"
out=$(run_script qos_engine.sh device-counters wlan1 2>/dev/null)
assert_contains "$out" "$MAC_B|1:100|710000|10|90000|10" "device-counters reports the resolvable device"
assert_not_contains "$out" "1:101" "device-counters skips an unrecorded class"
run_script analytics.sh sample >/dev/null 2>&1
assert_eq "$(awk -F'|' -v m="$MAC_B" '$2 == m { print $3 "|" $4 "|" $5 }' "$STATE/data/analytics.devices")" "10000|0|0" "the reused class accrues to the new MAC only"
assert_eq "$(wc -l < "$STATE/data/analytics.devices" | tr -d ' ')" "2" "unresolvable class adds no row"

# Prune: per-device rows share the daily retention.
printf '2025-01-01|%s|1|1|0\n' "$MAC_A" >> "$STATE/data/analytics.devices"
run_script analytics.sh prune >/dev/null 2>&1 && pass "prune ran with device rows" || fail "prune failed with device rows"
assert_not_contains "$(cat "$STATE/data/analytics.devices")" "2025-01-01" "prune drops per-device rows older than the retention window"
assert_contains "$(cat "$STATE/data/analytics.devices")" "$MAC_A" "prune keeps today's per-device rows"

# Engine-side data surface: devices, history devices, status.
devices=$(run_script analytics.sh devices)
assert_contains "$devices" "$MAC_A|165000|52000|6" "devices prints today's per-device rows"
assert_contains "$devices" "$MAC_B|10000|0|0" "devices prints the second MAC's row"
hist=$(run_script analytics.sh history devices)
assert_contains "$hist" "$MAC_A" "history devices prints the per-device rows"
status=$(run_script analytics.sh status)
assert_contains "$status" "Per-device today:" "status shows the per-device section"
assert_contains "$status" "$MAC_A" "status lists the per-device MAC"
assert_contains "$status" "Per-device rows: 2" "status counts per-device rows"

# The interface daily row is unaffected by device sampling.
assert_eq "$(awk -F'|' '{ print $3 }' "$STATE/data/analytics.daily")" "8000" "interface daily row is unaffected by device sampling"
# Computed up_bytes guard (PR #33 review): the let-through estimate is
# not monotonic, so a NONZERO dip in up_bytes at the same prio is
# estimator noise, not a rebuild — delta 0 and the old baseline is kept.
# Only a prio change or a reset of up_bytes to zero re-baselines.
# State here: MAC_B baselined at dl 710000, up 90000, drops 10; its
# daily row is 10000|0|0.
# Dip: Sent 95000, 95 pkts, 20 drops -> delivered 75000, below 90000.
printf '1:100 710000\n1:101 12345\n' > "$TC_STATE/stats.wlan1"
printf '10 95000 95 20\n999 6999999 0\n' > "$TC_STATE/ingressstats.wlan1"
run_script analytics.sh sample >/dev/null 2>&1
assert_eq "$(awk -F'|' -v m="$MAC_B" '$2 == m { print $3 "|" $4 "|" $5 }' "$STATE/data/analytics.devices")" "10000|0|0" "up dip: daily row unchanged"
assert_contains "$(cat "$STATE/run/analytics.devices.last")" "$MAC_B|1:100|710000|10|90000|10" "up dip: baseline keeps the pre-dip value"
# Still below the old baseline: Sent 98000, 98 pkts, 25 drops ->
# delivered 73000. Still delta 0, baseline still 90000/10.
printf '10 98000 98 25\n999 6999999 0\n' > "$TC_STATE/ingressstats.wlan1"
run_script analytics.sh sample >/dev/null 2>&1
assert_eq "$(awk -F'|' -v m="$MAC_B" '$2 == m { print $3 "|" $4 "|" $5 }' "$STATE/data/analytics.devices")" "10000|0|0" "up still below baseline: daily row unchanged"
assert_contains "$(cat "$STATE/run/analytics.devices.last")" "$MAC_B|1:100|710000|10|90000|10" "up still below baseline: baseline unchanged"
# Recovery above the old baseline: Sent 130000, 130 pkts, 25 drops ->
# delivered 105000. Only the growth above 90000 counts (15000), and
# the drops that arrived with the dip count now (25-10=15).
printf '10 130000 130 25\n999 6999999 0\n' > "$TC_STATE/ingressstats.wlan1"
run_script analytics.sh sample >/dev/null 2>&1
assert_eq "$(awk -F'|' -v m="$MAC_B" '$2 == m { print $3 "|" $4 "|" $5 }' "$STATE/data/analytics.devices")" "10000|15000|15" "up recovery: only growth above the old baseline counts"
assert_contains "$(cat "$STATE/run/analytics.devices.last")" "$MAC_B|1:100|710000|10|105000|25" "up recovery: baseline adopts the recovered value"
# Reset to zero re-baselines: Sent 1000, 1 pkt, 1 drop -> delivered 0.
printf '10 1000 1 1\n999 6999999 0\n' > "$TC_STATE/ingressstats.wlan1"
run_script analytics.sh sample >/dev/null 2>&1
assert_eq "$(awk -F'|' -v m="$MAC_B" '$2 == m { print $3 "|" $4 "|" $5 }' "$STATE/data/analytics.devices")" "10000|15000|15" "up reset to zero: daily row unchanged"
assert_contains "$(cat "$STATE/run/analytics.devices.last")" "$MAC_B|1:100|710000|10|0|1" "up reset to zero: baseline adopts zero"
# Sampling resumes from the zero baseline: Sent 6000, 6 pkts, 2 drops
# -> delivered 4000, all of it new.
printf '10 6000 6 2\n999 6999999 0\n' > "$TC_STATE/ingressstats.wlan1"
run_script analytics.sh sample >/dev/null 2>&1
assert_eq "$(awk -F'|' -v m="$MAC_B" '$2 == m { print $3 "|" $4 "|" $5 }' "$STATE/data/analytics.devices")" "10000|19000|16" "up resumes from the zero baseline"

# --- Retention has to outlive the longest quota window ---------------------
# quotas.sh sums the per-device daily rows over the quota's window, and the
# longest window is a monthly one: cycle day 1 through the 31st is 31 days.
# At 30 days the oldest day of that window was already pruned, so a monthly
# usage total could read low with nothing to show for it.
retention_daily=$(sed -n 's/^RETENTION_DAILY=\([0-9][0-9]*\).*/\1/p' "$PROJECT_ROOT/scripts/analytics.sh")
if [ -n "$retention_daily" ] && [ "$retention_daily" -ge $((32 * 86400)) ]; then
    pass "daily retention outlives the longest monthly quota window"
else
    fail "daily retention outlives the longest monthly quota window (got ${retention_daily:-<none>})"
fi
set_fake_today 2026-12-31
printf '2026-12-01|%s|500|50|0\n' "$MAC_A" > "$STATE/data/analytics.devices"
run_script analytics.sh prune >/dev/null 2>&1
assert_contains "$(cat "$STATE/data/analytics.devices")" "2026-12-01" "a row 31 days old survives prune, so a monthly total is exact"
printf '2026-09-01|%s|1|1|0\n' "$MAC_A" >> "$STATE/data/analytics.devices"
run_script analytics.sh prune >/dev/null 2>&1
assert_not_contains "$(cat "$STATE/data/analytics.devices")" "2026-09-01" "prune still drops rows past the window"
unset SCGKEG_DATE

finish
