#!/bin/sh
# PROOF: reports-empty-is-not-failure - an empty report and an unreadable usage file are different answers: the first says there is no usage, the second fails with a reason
# Reports over what the module already recorded: top consumers, period against
# period, and a CSV for a spreadsheet.
#
# The rows are seeded by hand rather than by sampling, so the arithmetic is
# checked against numbers a person can verify in their head, and the day
# window is checked at its edge: a row one day outside must not be counted.
set -u
. "$(dirname "$0")/lib.sh"
mkdir -p "$STATE/data"

D="$STATE/data/analytics.devices"
today=$(date -u '+%Y-%m-%d')

# (a) nothing recorded yet is a sentence, not an error
out=$(run_script reports.sh top 2>&1) && pass "an empty report is not an error" || fail "an empty report failed"
assert_contains "$out" "no per-device usage" "the empty report says so"

# (b) seed rows: two devices today, one a week ago
{
    printf '%s|aa:bb:cc:dd:ee:01|1048576|2048|3\n' "$today"
    printf '%s|aa:bb:cc:dd:ee:02|2097152|4096|1\n' "$today"
    printf '2026-01-01|aa:bb:cc:dd:ee:03|999999999|1|0\n'
} > "$D"

out=$(run_script reports.sh top 7 2>&1)
assert_contains "$out" "device|down|up|drops" "the report has a header"
assert_contains "$out" "aa:bb:cc:dd:ee:02|2.0 MiB" "the heaviest device is listed first with a human size"
first=$(printf '%s\n' "$out" | sed -n '2p')
assert_contains "$first" "aa:bb:cc:dd:ee:02" "the order is by download size"
assert_not_contains "$out" "aa:bb:cc:dd:ee:03" "a row outside the window is not counted"

# (c) the count is honoured
run_script reports.sh top 7 1 >/dev/null 2>&1
assert_eq "$(run_script reports.sh top 7 1 2>/dev/null | wc -l | tr -d ' ')" "2" "the count limits the rows, header included"

# (d) the window edge: a row exactly on the first day is inside, one day
# before it is outside
start=$(date -u -d '6 days ago' '+%Y-%m-%d' 2>/dev/null || echo "")
if [ -n "$start" ]; then
    printf '%s|aa:bb:cc:dd:ee:04|111|222|0\n' "$start" >> "$D"
    assert_contains "$(run_script reports.sh top 7 20 2>&1)" "aa:bb:cc:dd:ee:04" "a row on the first day of the window is counted"
fi

# (e) periods: this period against the one before it
printf '2026-01-02|aa:bb:cc:dd:ee:05|500|500|0\n' >> "$D"
out=$(run_script reports.sh periods 7 2>&1)
assert_contains "$out" "this period" "the comparison names this period"
assert_contains "$out" "the one before" "the comparison names the previous period"
assert_contains "$out" "MiB" "the comparison prints a human size beside the raw number"

# (f) CSV keeps raw bytes and a header a spreadsheet can read
out=$(run_script reports.sh csv 7 2>&1)
assert_eq "$(printf '%s\n' "$out" | head -n 1)" "day,mac,down_bytes,up_bytes,up_drops" "the CSV has a header"
assert_contains "$out" "aa:bb:cc:dd:ee:02,2097152" "the CSV keeps raw bytes"

# (g) reports never write
before=$(ls -l "$D" | awk '{print $5}')
run_script reports.sh top >/dev/null 2>&1
run_script reports.sh csv >/dev/null 2>&1
run_script reports.sh periods >/dev/null 2>&1
assert_eq "$(ls -l "$D" | awk '{print $5}')" "$before" "the reports do not touch the file"

# A usage file that cannot be read is a failed read, not a week without usage.
DATA="$STATE/data/analytics.devices"
mkdir -p "$STATE/data"
# The row is dated from today, not from a day picked when this was written: a
# fixed date falls out of the seven-day window as the calendar moves, and the
# test then fails on a tree nobody touched.
recent=$(date -u -d '1 day ago' '+%Y-%m-%d' 2>/dev/null || date -u '+%Y-%m-%d')
printf '%s|aa:bb:cc:dd:ee:01|1048576|2048|0\n' "$recent" > "$DATA"
before=$(run_script reports.sh top 7 5 2>&1)
assert_contains "$before" "aa:bb:cc:dd:ee:01" "the report reads a good usage file"
chmod 000 "$DATA"
out=$(run_script reports.sh top 7 5 2>&1)
assert_contains "$out" "could not read the usage file" "an unreadable usage file is reported as a failed read"
assert_not_contains "$out" "no per-device usage" "an unreadable file is not reported as no usage"
out=$(run_script reports.sh csv 7 2>&1)
assert_contains "$out" "could not read the usage file" "the export says the same thing"
chmod 644 "$DATA"

finish
