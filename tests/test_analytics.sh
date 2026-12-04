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

finish
