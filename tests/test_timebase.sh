#!/bin/sh
# Time-base unification (C-C12): the log timestamp, the epoch day and the
# analytics day must all agree on the same UTC day, even at 00:30 local
# (UTC+2) — which is 22:30 UTC the previous day.
set -u
. "$(dirname "$0")/lib.sh"
write_fixtures

# Fake `date`: "now" is 2026-01-15 22:30:00 UTC, i.e. 2026-01-16 00:30:00
# local at UTC+2. Every `+%s` call ticks one second forward so two
# consecutive samples still order correctly (sample folds a delta only
# when the new timestamp is strictly after the last one).
export FAKE_DATE_STATE="$TMP/fake-date-state"
cat > "$BIN/date" <<'EOF'
#!/bin/sh
STATE="${FAKE_DATE_STATE:-/tmp/fake-date-state}"
n=0
[ -f "$STATE" ] && n=$(cat "$STATE" 2>/dev/null || printf '0')
case "$n" in ''|*[!0-9]*) n=0 ;; esac
n=$((n + 1))
printf '%s\n' "$n" > "$STATE" 2>/dev/null || true
epoch=$((1768516200 + n - 1))
case "$*" in
    '-u +%Y-%m-%d %H:%M:%S') printf '%s\n' '2026-01-15 22:30:00' ;;
    '-u +%Y-%m-%d') printf '%s\n' '2026-01-15' ;;
    '+%s') printf '%s\n' "$epoch" ;;
    '+%Y-%m-%d %H:%M:%S') printf '%s\n' '2026-01-16 00:30:00' ;;
    '+%Y-%m-%d') printf '%s\n' '2026-01-16' ;;
    *) printf 'fake-date: unexpected args: %s\n' "$*" >&2; exit 1 ;;
esac
EOF
chmod 0755 "$BIN/date"
export SCGKEG_DATE="$BIN/date"

# The fake clock itself disagrees the way the old code did: local says the
# 16th, UTC says the 15th. If the module still used local time anywhere,
# the assertions below would catch it.
assert_eq "$("$BIN/date" '+%Y-%m-%d')" "2026-01-16" "fixture: local date is the 16th"
assert_eq "$("$BIN/date" -u '+%Y-%m-%d')" "2026-01-15" "fixture: UTC date is the 15th"

# 1. A log line written "now" carries the UTC stamp, not the local one,
#    and the epoch day agrees with it.
cat > "$TMP/drive_log.sh" <<'EOF'
#!/bin/sh
. "$PROJECT_ROOT/scripts/common.sh"
scgkeg_log "midnight probe"
printf 'epoch-day: %s\n' "$(scgkeg_epoch_ymd "$(scgkeg_now)")"
EOF
drive_out=$("$TEST_SH" "$TMP/drive_log.sh" 2>&1)
assert_contains "$drive_out" "epoch-day: 2026-01-15" "epoch day is the UTC day"
log_lines=$(cat "$SCGKEG_LOG_FILE" 2>/dev/null)
assert_contains "$log_lines" "[2026-01-15 22:30:00] midnight probe" "log line carries the UTC timestamp"
assert_not_contains "$log_lines" "2026-01-16" "log line does not carry the local date"

# 2. Analytics folds the sample into the UTC day, not the local day.
mkdir -p "$NET/wlan1/statistics"
printf '1000\n' > "$NET/wlan1/statistics/rx_bytes"
printf '2000\n' > "$NET/wlan1/statistics/tx_bytes"
run_script analytics.sh sample >/dev/null 2>&1 && pass "first sample recorded" || fail "first sample failed"
printf '5000\n' > "$NET/wlan1/statistics/rx_bytes"
printf '3000\n' > "$NET/wlan1/statistics/tx_bytes"
run_script analytics.sh sample >/dev/null 2>&1 && pass "second sample recorded" || fail "second sample failed"
daily=$(cat "$STATE/data/analytics.daily" 2>/dev/null)
assert_eq "$(printf '%s\n' "$daily" | cut -d'|' -f1)" "2026-01-15" "daily row is filed under the UTC day"
assert_not_contains "$daily" "2026-01-16" "daily row is not filed under the local day"

# 3. Doctor's log-error check counts only the UTC-stamped error: the
#    local-stamped line is the same instant with the wrong (old) label,
#    and the old code missed it because "today" was UTC while logs were local.
printf '[%s] %s\n' "2026-01-15 22:30:00" "ERROR midnight probe (UTC)" >> "$SCGKEG_LOG_FILE"
printf '[%s] %s\n' "2026-01-16 00:30:00" "ERROR midnight probe (local label)" >> "$SCGKEG_LOG_FILE"
doctor_out=$(run_script doctor.sh 2>&1 || true)
log_errors=$(printf '%s\n' "$doctor_out" | grep 'log-errors' || true)
assert_contains "$log_errors" "1 error line(s)" "doctor counts exactly one of today's errors"
assert_contains "$log_errors" "2026-01-15 22:30:00" "doctor reports the UTC-stamped error"
assert_not_contains "$log_errors" "2026-01-16" "doctor does not count the local-labelled line as today"

# 4. The quota window is the UTC day too. At 00:30 local it is still the 15th
#    in UTC, so a row filed under the 15th (what analytics writes) must count
#    toward a daily quota. With a local day the window would be the 16th and
#    the row would fall out of it.
MAC_Q=aa:bb:cc:dd:ee:07
mkdir -p "$STATE/data"
run_script quotas.sh set "$MAC_Q" daily 1000000 0 throttle 128 1 >/dev/null 2>&1
printf '%s|%s|900000|0|0\n' "2026-01-15" "$MAC_Q" > "$STATE/data/analytics.devices"
q_usage=$(run_script quotas.sh usage "$MAC_Q" 2>&1)
assert_contains "$q_usage" "$MAC_Q|daily|900000|1000000|90|" "quota counts the row filed under the UTC day at 00:30 local"
printf '%s|%s|900000|0|0\n' "2026-01-16" "$MAC_Q" > "$STATE/data/analytics.devices"
q_usage=$(run_script quotas.sh usage "$MAC_Q" 2>&1)
assert_contains "$q_usage" "$MAC_Q|daily|0|1000000|0|" "a row under the local date does not count: the quota day is UTC"

finish
