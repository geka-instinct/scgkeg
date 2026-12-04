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
# is faked so the 30-day retention window is deterministic no matter when
# the suite runs: today is 2026-12-04 (Friday), so the cutoff day is
# 2026-11-04. The fake date only answers the formats common.sh uses and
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
2026-11-03|$MAC_A|999999|99999|99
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
# Retention boundary: the 2026-11-03 row (one day before the 30-day cutoff)
# is excluded, the 2026-11-04 row (exactly at the cutoff) is included.
assert_not_contains "$weekly" "999999" "row older than the retention window is excluded"
assert_contains "$weekly" "2026-11-02|$MAC_A|111|11|1|1" "row exactly at the retention cutoff is included"
# Malformed rows never leak into the totals.
assert_not_contains "$weekly" "777" "impossible calendar day is skipped"
assert_not_contains "$weekly" "notanumber" "non-numeric byte count is skipped"

# Optional MAC filter, case-insensitive; an unknown MAC prints nothing.
expected_a=$(printf '%s\n' \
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

finish
