#!/bin/sh
# PROOF: quota-warn-thresholds — 80/90/100% warnings are recorded once each
# PROOF: quota-grant — an extra quota can be granted and is counted
# Daily quotas per device (V2-B): thresholds, actions, restore, grants,
# rollover, timer precedence, counting classes. Quotas consume only the
# folded rows of data/analytics.devices (the V2-A contract:
# day|mac|down|up|drops) via fixtures, never live tc output — the quota
# path never reads counters, so a reset counter cannot trigger a quota.
set -u
. "$(dirname "$0")/lib.sh"
write_fixtures

D="$STATE/data"
LOG="$STATE/log/scgkeg.log"
mkdir -p "$D"
TODAY=$(date -u +%Y-%m-%d)   # the module files the quota day in UTC
MAC1=aa:bb:cc:dd:ee:01
MAC2=aa:bb:cc:dd:ee:02
IP1=192.168.43.5
IP2=192.168.43.6

snap() { printf '%s\n' "$@" > "$D/clients.snapshot"; }
snap "$IP1|$MAC1|REACHABLE|wlan1|ipv4" "$IP2|$MAC2|REACHABLE|wlan1|ipv4"
classes() { cat "$TC_STATE/classes.wlan1" 2>/dev/null; }
filters() { cat "$TC_STATE/filters.wlan1" 2>/dev/null; }
ingress_filters() { cat "$TC_STATE/ingressfilters.wlan1" 2>/dev/null; }
qlog() { grep -i quota "$LOG" 2>/dev/null; }
reset_state() {
    rm -f "$D"/qos.devices "$D"/qos.devices.up "$D"/quotas.conf "$D"/quotas.state \
        "$D"/analytics.devices "$D"/timers.conf "$D"/settings.conf \
        "$D"/run/analytics.devices.last "$TC_STATE"/classes.wlan1 "$TC_STATE"/filters.wlan1 \
        "$TC_STATE"/ingressfilters.wlan1 "$TC_STATE"/qdisc.wlan1 "$TC_STATE"/ingress.wlan1 \
        "$TC_STATE"/stats.wlan1 "$LOG"
    mkdir -p "$D/run"
    snap "$IP1|$MAC1|REACHABLE|wlan1|ipv4" "$IP2|$MAC2|REACHABLE|wlan1|ipv4"
}
# A calendar date OFFSET days from DATE (YYYY-MM-DD), by civil day
# arithmetic — no GNU date. Pinned to known dates below so it is a
# trustworthy fixture generator.
ymd_offset() {
    awk -v d="$1" -v off="$2" '
        function days_from_civil(y, m, day,    era, yoe, mp, doy, doe) {
            if (m <= 2) y--
            era = int((y >= 0 ? y : y - 399) / 400)
            yoe = y - era * 400
            mp = (m > 2) ? m - 3 : m + 9
            doy = int((153 * mp + 2) / 5) + day - 1
            doe = yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy
            return era * 146097 + doe - 719468
        }
        function civil_from_days(z,    era, doe, yoe, y, doy, mp, day, m) {
            z += 719468
            era = int((z >= 0 ? z : z - 146096) / 146097)
            doe = z - era * 146097
            yoe = int((doe - int(doe / 1460) + int(doe / 36524) - int(doe / 146096)) / 365)
            y = yoe + era * 400
            doy = doe - (365 * yoe + int(yoe / 4) - int(yoe / 100))
            mp = int((5 * doy + 2) / 153)
            day = doy - int((153 * mp + 2) / 5) + 1
            m = mp < 10 ? mp + 3 : mp - 9
            if (m <= 2) y++
            return sprintf("%04d-%02d-%02d", y, m, day)
        }
        BEGIN {
            n = split(d, p, "-")
            print civil_from_days(days_from_civil(p[1], p[2], p[3]) + off)
        }'
}

# The ISO weekday of DATE (1 = Monday .. 7 = Sunday), by the same civil
# arithmetic. The fixtures and the script have to read the same clock:
# quotas.sh derives the weekly period from the UTC day, so a bare `date +%u`
# (local) disagrees with it for the hours after midnight east of UTC, and the
# seeded rows then land in a different week than the one being measured.
ymd_weekday() {
    awk -v d="$1" '
        function days_from_civil(y, m, day,    era, yoe, mp, doy, doe) {
            if (m <= 2) y--
            era = int((y >= 0 ? y : y - 399) / 400)
            yoe = y - era * 400
            mp = (m > 2) ? m - 3 : m + 9
            doy = int((153 * mp + 2) / 5) + day - 1
            doe = yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy
            return era * 146097 + doe - 719468
        }
        BEGIN {
            n = split(d, p, "-")
            print ((days_from_civil(p[1], p[2], p[3]) + 3) % 7 + 1)
        }'
}

# --- fixture generator pinned to known dates ------------------------------
assert_eq "$(ymd_offset 2026-12-04 -1)" "2026-12-03" "ymd_offset crosses a day"
assert_eq "$(ymd_offset 2026-03-01 -1)" "2026-02-28" "ymd_offset handles a short month"
assert_eq "$(ymd_offset 2024-03-01 -1)" "2024-02-29" "ymd_offset handles a leap year"
assert_eq "$(ymd_offset 2026-01-01 -1)" "2025-12-31" "ymd_offset crosses a year"
assert_eq "$(ymd_offset 2026-12-04 7)" "2026-12-11" "ymd_offset moves forward"
assert_eq "$(ymd_weekday 2026-12-07)" "1" "ymd_weekday knows a Monday"
assert_eq "$(ymd_weekday 2026-12-06)" "7" "ymd_weekday knows a Sunday"
assert_eq "$(ymd_weekday 2026-12-10)" "4" "ymd_weekday knows a Thursday"

YESTERDAY=$(ymd_offset "$TODAY" -1)
TWO_DAYS_AGO=$(ymd_offset "$TODAY" -2)

# --- validation -----------------------------------------------------------
run_script quotas.sh set bad-mac daily 100 0 throttle 128 1 >/dev/null 2>&1 && fail "set rejects a bad MAC" || pass "set rejects a bad MAC"
run_script quotas.sh set "$MAC1" yearly 100 0 throttle 128 1 >/dev/null 2>&1 && fail "set rejects an unknown period" || pass "set rejects an unknown period"
run_script quotas.sh set "$MAC1" daily 100 0 block 0 1 >/dev/null 2>&1 && fail "set refuses block (no drop primitive exists)" || pass "set refuses block (no drop primitive exists)"
run_script quotas.sh set "$MAC1" daily 100 0 throttle >/dev/null 2>&1 && fail "set refuses throttle without a rate" || pass "set refuses throttle without a rate"
run_script quotas.sh set "$MAC1" daily 100 0 soft-block 0 32 >/dev/null 2>&1 && fail "set refuses a cycle start day over 31" || pass "set refuses a cycle start day over 31"
run_script quotas.sh grant "$MAC1" 100 0 >/dev/null 2>&1 && fail "grant refuses an unknown MAC" || pass "grant refuses an unknown MAC"
run_script quotas.sh clear "$MAC1" >/dev/null 2>&1 && fail "clear refuses an unknown MAC" || pass "clear refuses an unknown MAC"
run_script quotas.sh get "$MAC1" >/dev/null 2>&1 && fail "get refuses an unknown MAC" || pass "get refuses an unknown MAC"
run_script quotas.sh usage "$MAC1" >/dev/null 2>&1 && fail "usage refuses an unknown MAC" || pass "usage refuses an unknown MAC"

# --- threshold warnings, fire, restore, grant -----------------------------
reset_state
out=$(run_script quotas.sh set "$MAC1" daily 1000000 0 throttle 128 1); rc=$?
assert_eq "$rc" "0" "set succeeds"
assert_contains "$out" "Quota set for $MAC1" "set prints a confirmation"
assert_contains "$(cat "$D/quotas.conf")" "$MAC1|daily|1000000|0|throttle|128|1" "set writes the conf row"
# Counting class at the unlimited ceiling (no limit existed).
assert_contains "$(classes)" "1:100" "set installs a counting class"
assert_contains "$(classes)" "100Mbit" "counting class runs at the unlimited ceiling"
assert_contains "$(cat "$D/qos.devices")" "$IP1|100000|1:100|wlan1" "counting class is recorded in qos.devices"

printf '%s|%s|800000|0|0\n' "$TODAY" "$MAC1" > "$D/analytics.devices"
run_script quotas.sh tick
assert_contains "$(qlog)" "quota warning: mac=$MAC1 down 80%" "80% warning fires"
assert_eq "$(grep -c "quota warning: mac=$MAC1 down 80%" "$LOG")" "1" "80% warning fires once"
run_script quotas.sh tick
assert_eq "$(grep -c "quota warning: mac=$MAC1 down 80%" "$LOG")" "1" "steady 85% does not repeat the 80% warning"

printf '%s|%s|900000|0|0\n' "$TODAY" "$MAC1" > "$D/analytics.devices"
run_script quotas.sh tick
assert_contains "$(qlog)" "quota warning: mac=$MAC1 down 90%" "90% warning fires"
assert_contains "$(classes)" "100Mbit" "warnings alone do not throttle"

printf '%s|%s|1000000|0|0\n' "$TODAY" "$MAC1" > "$D/analytics.devices"
run_script quotas.sh tick
assert_contains "$(qlog)" "quota exceeded: mac=$MAC1 ip=$IP1 down action=throttle rate=128kbit/s previous=100000kbit/s" "100% fires the throttle"
assert_contains "$(classes)" "128Kbit" "action class runs at the throttle rate"
assert_contains "$(cat "$D/qos.devices")" "$IP1|128|1:100|wlan1" "action rate is recorded in qos.devices (reconcile must not undo it)"
assert_contains "$(cat "$D/quotas.state")" "$MAC1|1|0|100000|100000|1|1|0|0|0|0|0|1|0|$TODAY" "state records active action, previous, base, markers"
run_script quotas.sh tick
assert_eq "$(grep -c "quota exceeded: mac=$MAC1" "$LOG")" "1" "the action fires once while usage stays at 100%"

# reconcile must not undo a quota action (and repairs a deleted class).
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_contains "$(classes)" "128Kbit" "reconcile leaves the quota action alone"
sed -i '/class htb 1:100 /d' "$TC_STATE/classes.wlan1"
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_contains "$(classes)" "128Kbit" "reconcile repairs a deleted class at the action rate"
sed -i '/pref 100 /d' "$TC_STATE/filters.wlan1"
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_eq "$(grep -c "pref 100 " "$TC_STATE/filters.wlan1")" "1" "reconcile repairs a deleted egress filter"

# active-rate / base-rate helpers (read by timers.sh).
assert_eq "$(run_script quotas.sh active-rate "$MAC1" down)" "128" "active-rate reports the action rate"
assert_eq "$(run_script quotas.sh base-rate "$MAC1" down)" "100000" "base-rate reports the pre-action rate"

# Grant lifts the action immediately, in the same invocation.
out=$(run_script quotas.sh grant "$MAC1" 500000 0); rc=$?
assert_eq "$rc" "0" "grant succeeds"
assert_contains "$out" "Granted 500000 down bytes" "grant prints a confirmation"
assert_contains "$(classes)" "100Mbit" "grant restores the base rate at once"
assert_contains "$(cat "$D/qos.devices")" "$IP1|100000|1:100|wlan1" "grant restores the recorded rate"
assert_contains "$(cat "$D/quotas.state")" "$MAC1|0|0|none|none|0|0|0|0|0|500000|0|1|0|$TODAY" "grant is recorded, markers cleared"
assert_contains "$(run_script quotas.sh usage "$MAC1")" "$MAC1|daily|1000000|1500000|66|0|0|0|0|throttle" "usage reports the effective allowance after a grant"

# --- rollover restores, clears markers and grants -------------------------
# Re-fire, then move the period back a day: the tick must restore.
# (Zero the grant first: it is still live, so 1000000 bytes is only 66%
# of the effective allowance and would not re-fire.)
awk -F'|' -v OFS='|' '{$11=0; $12=0; print}' "$D/quotas.state" > "$D/quotas.state.new" && mv "$D/quotas.state.new" "$D/quotas.state"
printf '%s|%s|1000000|0|0\n' "$TODAY" "$MAC1" > "$D/analytics.devices"
run_script quotas.sh tick
assert_contains "$(classes)" "128Kbit" "action re-fires before rollover"
awk -F'|' -v OFS='|' -v y="$YESTERDAY" '{$15=y; print}' "$D/quotas.state" > "$D/quotas.state.new" && mv "$D/quotas.state.new" "$D/quotas.state"
printf '%s|%s|1000000|0|0\n' "$YESTERDAY" "$MAC1" > "$D/analytics.devices"
run_script quotas.sh tick
assert_contains "$(classes)" "100Mbit" "rollover restores the base rate"
assert_contains "$(cat "$D/qos.devices")" "$IP1|100000|1:100|wlan1" "rollover restores the recorded rate"
assert_contains "$(cat "$D/quotas.state")" "$MAC1|0|0|none|none|0|0|0|0|0|0|0|1|0|$TODAY" "rollover clears markers and grants"
assert_contains "$(qlog)" "quota reset: mac=$MAC1 period=daily (catch-up" "rollover logs a catch-up reset"
[ -f "$D/timers.conf" ] && fail "rollover creates no timer record" || pass "rollover creates no timer record"
assert_eq "$(wc -l < "$D/quotas.conf")" "1" "rollover creates no new quota record"

# --- counter reset does not trigger a quota -------------------------------
reset_state
run_script quotas.sh set "$MAC1" daily 1000000 0 throttle 128 1 >/dev/null
printf '%s|%s|990000|0|0\n' "$TODAY" "$MAC1" > "$D/analytics.devices"
# A last-sample file that would imply a huge jump if deltas were
# recomputed (backwards counter, changed class id) plus mock stats that
# show a huge current counter. The quota path must ignore both.
printf '%s|1:101|5000|-|0|0\n' "$MAC1" > "$D/run/analytics.devices.last"
printf '1:100 999999999\n' > "$TC_STATE/stats.wlan1"
run_script quotas.sh tick
assert_contains "$(classes)" "100Mbit" "a reset counter does not fire the quota"
assert_contains "$(run_script quotas.sh usage "$MAC1")" "$MAC1|daily|990000|1000000|99|0|0|0|0|throttle" "usage consumes only the folded daily row"
if grep -q "analytics.devices.last" scripts/quotas.sh; then
    printf 'FAIL: quotas.sh must never read analytics.devices.last\n' >&2
    FAILED=$((FAILED + 1))
fi

# --- midnight catch-up ----------------------------------------------------
reset_state
run_script quotas.sh set "$MAC1" daily 1000000 0 throttle 128 1 >/dev/null
printf '%s|%s|1000000|0|0\n' "$TODAY" "$MAC1" > "$D/analytics.devices"
run_script quotas.sh tick
assert_contains "$(classes)" "128Kbit" "action fires before the catch-up test"
awk -F'|' -v OFS='|' -v y="$TWO_DAYS_AGO" '{$15=y; print}' "$D/quotas.state" > "$D/quotas.state.new" && mv "$D/quotas.state.new" "$D/quotas.state"
printf '%s|%s|1000000|0|0\n' "$TWO_DAYS_AGO" "$MAC1" > "$D/analytics.devices"
run_script quotas.sh tick
assert_contains "$(classes)" "100Mbit" "catch-up restores the base rate"
reset_line=$(grep "quota reset: mac=$MAC1" "$LOG")
assert_contains "$reset_line" "catch-up" "a late reset says catch-up"
assert_contains "$reset_line" "s after midnight)" "a late daily reset names the elapsed seconds"
if printf '%s\n' "$reset_line" | grep -q "(on time)"; then
    printf 'FAIL: a late reset must not say on time\n' >&2
    FAILED=$((FAILED + 1))
fi

# --- grant expires at rollover --------------------------------------------
reset_state
run_script quotas.sh set "$MAC1" daily 1000000 0 throttle 128 1 >/dev/null
printf '%s|%s|1000000|0|0\n' "$TODAY" "$MAC1" > "$D/analytics.devices"
run_script quotas.sh tick
run_script quotas.sh grant "$MAC1" 500000 0 >/dev/null
assert_contains "$(cat "$D/quotas.state")" "|500000|" "grant recorded"
awk -F'|' -v OFS='|' -v y="$YESTERDAY" '{$15=y; print}' "$D/quotas.state" > "$D/quotas.state.new" && mv "$D/quotas.state.new" "$D/quotas.state"
printf '%s|%s|1000000|0|0\n' "$YESTERDAY" "$MAC1" > "$D/analytics.devices"
run_script quotas.sh tick
assert_contains "$(cat "$D/quotas.state")" "$MAC1|0|0|none|none|0|0|0|0|0|0|0|1|0|$TODAY" "grant expires at rollover"

# --- warnings fire once per cycle -----------------------------------------
reset_state
run_script quotas.sh set "$MAC1" daily 1000000 0 throttle 128 1 >/dev/null
printf '%s|%s|850000|0|0\n' "$TODAY" "$MAC1" > "$D/analytics.devices"
run_script quotas.sh tick; run_script quotas.sh tick; run_script quotas.sh tick; run_script quotas.sh tick; run_script quotas.sh tick
assert_eq "$(grep -c "quota warning: mac=$MAC1 down 80%" "$LOG")" "1" "steady 85% warns once over five ticks"
printf '%s|%s|950000|0|0\n' "$TODAY" "$MAC1" > "$D/analytics.devices"
run_script quotas.sh tick; run_script quotas.sh tick; run_script quotas.sh tick; run_script quotas.sh tick; run_script quotas.sh tick
assert_eq "$(grep -c "quota warning: mac=$MAC1 down 90%" "$LOG")" "1" "steady 95% warns once over five ticks"

# --- unlimited device gets counting objects; clear removes them -----------
reset_state
run_script quotas.sh set "$MAC2" daily 500000 500000 throttle 64 1 >/dev/null
assert_contains "$(classes)" "1:100" "an unlimited device gets a counting class"
assert_contains "$(classes)" "100Mbit" "the counting class runs at the ceiling"
assert_contains "$(ingress_filters)" "pref 10 " "an unlimited device gets a counting upload filter"
assert_contains "$(ingress_filters)" "100Mbit" "the counting upload filter runs at the ceiling"
printf '%s|%s|100000|200000|3\n' "$TODAY" "$MAC2" > "$D/analytics.devices"
run_script quotas.sh tick
assert_contains "$(run_script quotas.sh usage "$MAC2")" "$MAC2|daily|100000|500000|20|200000|500000|40|0|throttle" "the tick counts fixture deltas for the unlimited device"
run_script quotas.sh clear "$MAC2"
[ -f "$D/quotas.conf" ] && fail "clear drops the conf" || pass "clear drops the conf"
[ -f "$D/quotas.state" ] && fail "clear drops the state" || pass "clear drops the state"
[ -f "$D/qos.devices" ] && fail "clear removes the counting class" || pass "clear removes the counting class"
[ -s "$TC_STATE/ingressfilters.wlan1" ] && fail "clear removes the counting upload filter" || pass "clear removes the counting upload filter"

# --- repeated apply: one filter node, latest rate wins ---------------------
reset_state
run_script quotas.sh set "$MAC1" daily 1000000 0 throttle 128 1 >/dev/null
printf '%s|%s|1000000|0|0\n' "$TODAY" "$MAC1" > "$D/analytics.devices"
i=1
while [ "$i" -le 10 ]; do
    # Reset the active flag between fires to model ten separate applies.
    awk -F'|' -v OFS='|' '{$2=0; $3="none"; $4="none"; $5="none"; print}' "$D/quotas.state" > "$D/quotas.state.new" && mv "$D/quotas.state.new" "$D/quotas.state"
    run_script quotas.sh tick
    i=$((i + 1))
done
assert_eq "$(grep -c "pref 100 " "$TC_STATE/filters.wlan1")" "1" "ten applies leave exactly one egress filter node"
assert_contains "$(classes)" "128Kbit" "ten applies keep the action rate"
# Change the action rate and re-fire: the latest rate wins, still one node.
awk -F'|' -v OFS='|' '{$2=0; $3="none"; $4="none"; $5="none"; print}' "$D/quotas.state" > "$D/quotas.state.new" && mv "$D/quotas.state.new" "$D/quotas.state"
run_script quotas.sh set "$MAC1" daily 1000000 0 throttle 256 1 >/dev/null
assert_eq "$(grep -c "pref 100 " "$TC_STATE/filters.wlan1")" "1" "a changed action rate still leaves one filter node"
assert_contains "$(classes)" "256Kbit" "the changed action rate wins"

# --- directions are separate ----------------------------------------------
reset_state
run_script quotas.sh set "$MAC1" daily 1000000 500000 throttle 128 1 >/dev/null
printf '%s|%s|1000000|50000|0\n' "$TODAY" "$MAC1" > "$D/analytics.devices"
run_script quotas.sh tick
assert_contains "$(classes)" "128Kbit" "download at 100% fires the download action"
assert_contains "$(ingress_filters)" "100Mbit" "upload at 10% keeps the counting filter at the ceiling"
if qlog | grep -q "up 80%\|up 90%\|up 100%"; then
    printf 'FAIL: upload at 10%% must not warn\n' >&2
    FAILED=$((FAILED + 1))
fi
reset_state
run_script quotas.sh set "$MAC1" daily 1000000 500000 throttle 128 1 >/dev/null
printf '%s|%s|100000|500000|0\n' "$TODAY" "$MAC1" > "$D/analytics.devices"
run_script quotas.sh tick
assert_contains "$(classes)" "100Mbit" "upload at 100% does not throttle download"
assert_contains "$(qlog)" "quota warning: mac=$MAC1 up 100% (used 500000 of 500000 bytes, policed traffic only — no action until the upload offload fix)" "upload at 100% warns, labelled policed traffic only"
assert_contains "$(ingress_filters)" "100Mbit" "upload at 100% takes no upload action"

# --- get / list / status ---------------------------------------------------
reset_state
run_script quotas.sh set "$MAC1" daily 1000000 0 throttle 128 1 >/dev/null
run_script quotas.sh set "$MAC2" weekly 2000000 0 soft-block 0 1 >/dev/null
assert_contains "$(run_script quotas.sh list)" "$MAC1|daily|1000000|0|throttle|128|1" "list shows the daily quota"
assert_contains "$(run_script quotas.sh list)" "$MAC2|weekly|2000000|0|soft-block|0|1" "list shows the weekly quota"
assert_contains "$(run_script quotas.sh get "$MAC1")" "$MAC1|daily|1000000|0|throttle|128|1" "get prints the conf row"
assert_contains "$(run_script quotas.sh get "$MAC1")" "state|0|0|none|none|0|0|0|0|0|0|0|1|0|$TODAY" "get prints the state row"
assert_contains "$(run_script quotas.sh status "$MAC1")" "$MAC1 (daily): down 0/1000000 bytes (0%)" "status prints the usage line"
assert_contains "$(run_script quotas.sh status "$MAC1")" "policed traffic only" "status labels upload usage as policed traffic only"
assert_contains "$(run_script quotas.sh usage "$MAC1")" "$MAC1|daily|0|1000000|0|0|0|0|0|throttle" "usage prints the machine row"

# --- soft-block fires at 1 kbit/s -----------------------------------------
reset_state
run_script quotas.sh set "$MAC2" daily 100000 0 soft-block 0 1 >/dev/null
printf '%s|%s|100000|0|0\n' "$TODAY" "$MAC2" > "$D/analytics.devices"
run_script quotas.sh tick
assert_contains "$(classes)" "1Kbit" "soft-block throttles to 1 kbit/s"
assert_contains "$(cat "$D/qos.devices")" "$IP2|1|1:100|wlan1" "soft-block records 1 kbit/s in qos.devices"

# --- weekly and monthly windows -------------------------------------------
reset_state
WEEKDAY=$(ymd_weekday "$TODAY")
MONDAY=$(ymd_offset "$TODAY" $((1 - WEEKDAY)))
SUNDAY_BEFORE=$(ymd_offset "$MONDAY" -1)
# The guard: the day the fixtures treat as Monday has to be a Monday, or the
# two windows below measure different weeks and the failure looks like a
# quota bug rather than a date bug.
assert_eq "$(ymd_weekday "$MONDAY")" "1" "the weekly fixture week starts on a Monday"
assert_eq "$(ymd_offset "$MONDAY" 1)" "$(ymd_offset "$TODAY" $((2 - WEEKDAY)))" "the weekly fixture week advances one day at a time"
run_script quotas.sh set "$MAC1" weekly 1000000 0 throttle 128 1 >/dev/null
printf '%s|%s|700000|0|0\n%s|%s|200000|0|0\n%s|%s|100000|0|0\n' "$SUNDAY_BEFORE" "$MAC1" "$MONDAY" "$MAC1" "$TODAY" "$MAC1" > "$D/analytics.devices"
assert_contains "$(run_script quotas.sh usage "$MAC1")" "$MAC1|weekly|300000|1000000|30|0|0|0|0|throttle" "weekly usage counts Monday..today only"
# A weekly rollover from last week's Monday logs the period-start date.
LAST_MONDAY=$(ymd_offset "$MONDAY" -7)
awk -F'|' -v OFS='|' -v y="$LAST_MONDAY" '{$15=y; print}' "$D/quotas.state" > "$D/quotas.state.new" && mv "$D/quotas.state.new" "$D/quotas.state"
run_script quotas.sh tick
reset_line=$(grep "quota reset: mac=$MAC1" "$LOG")
assert_contains "$reset_line" "catch-up" "a late weekly reset says catch-up"
if [ "$WEEKDAY" = "1" ]; then
    # On a Monday the period start IS today, so the log names the elapsed
    # seconds after midnight instead of a date ("period started" is only
    # printed when the reset is a day or more late).
    assert_contains "$reset_line" "after midnight" "a late weekly reset on a Monday names today as the period start"
else
    assert_contains "$reset_line" "period started $MONDAY" "a late weekly reset names the current period start"
fi

reset_state
FIRST_OF_MONTH="${TODAY%-*}-01"
LAST_OF_LAST_MONTH=$(ymd_offset "$FIRST_OF_MONTH" -1)
run_script quotas.sh set "$MAC1" monthly 1000000 0 throttle 128 1 >/dev/null
printf '%s|%s|400000|0|0\n%s|%s|150000|0|0\n' "$LAST_OF_LAST_MONTH" "$MAC1" "$FIRST_OF_MONTH" "$MAC1" > "$D/analytics.devices"
assert_contains "$(run_script quotas.sh usage "$MAC1")" "$MAC1|monthly|150000|1000000|15|0|0|0|0|throttle" "monthly usage counts from the 1st of this month only"

reset_state
# The day of the month the fixtures seed must come from the same date they
# seed, not from the local clock: east of UTC the two differ after midnight
# and the cycle start then lands a month early on the 1st and the 15th.
DOM=$(printf '%s' "${TODAY##*-}" | sed 's/^0//')
if [ "$DOM" -ge 15 ]; then
    CYCLE_START="${TODAY%-*}-15"
else
    PREV_MONTH="${LAST_OF_LAST_MONTH%-*}-15"
    CYCLE_START="$PREV_MONTH"
fi
DAY_BEFORE=$(ymd_offset "$CYCLE_START" -1)
run_script quotas.sh set "$MAC1" monthly 1000000 0 throttle 128 15 >/dev/null
printf '%s|%s|600000|0|0\n%s|%s|250000|0|0\n' "$DAY_BEFORE" "$MAC1" "$CYCLE_START" "$MAC1" > "$D/analytics.devices"
assert_contains "$(run_script quotas.sh usage "$MAC1")" "$MAC1|monthly|250000|1000000|25|0|0|0|0|throttle" "monthly usage counts from cycle_start_day only"

# --- timer precedence, both directions ------------------------------------
# (a) Timer running at 256, quota fires 128: live rate 128. Timer expires:
# live rate stays 128 (quota), not the timer previous. Rollover: base 512.
reset_state
run_script qos_engine.sh apply-device "$IP1" 512 >/dev/null 2>&1
run_script timers.sh device "$IP1" 256 30m >/dev/null 2>&1
assert_contains "$(classes)" "256Kbit" "timer applies 256"
run_script quotas.sh set "$MAC1" daily 1000000 0 throttle 128 1 >/dev/null
printf '%s|%s|1000000|0|0\n' "$TODAY" "$MAC1" > "$D/analytics.devices"
run_script quotas.sh tick
assert_contains "$(classes)" "128Kbit" "quota fires under a running timer"
assert_contains "$(cat "$D/quotas.state")" "$MAC1|1|0|256|512|" "quota previous is the timer rate, base is the timer previous"
sed -i 's/|restore|512|256$/|restore|512|256/' "$D/timers.conf" 2>/dev/null || true
# Expire the timer by moving its expiry into the past.
awk -F'|' -v OFS='|' -v past="$(($(date +%s) - 10))" '$1 == "device" { $3 = past } { print }' "$D/timers.conf" > "$D/timers.conf.new" && mv "$D/timers.conf.new" "$D/timers.conf"
run_script timers.sh tick >/dev/null 2>&1
assert_contains "$(classes)" "128Kbit" "timer expiry does not restore past an active quota"
# Rollover: the quota restores to the pre-timer base.
awk -F'|' -v OFS='|' -v y="$YESTERDAY" '{$15=y; print}' "$D/quotas.state" > "$D/quotas.state.new" && mv "$D/quotas.state.new" "$D/quotas.state"
printf '%s|%s|1000000|0|0\n' "$YESTERDAY" "$MAC1" > "$D/analytics.devices"
run_script quotas.sh tick
assert_contains "$(classes)" "512Kbit" "rollover restores the pre-timer base"

# (b) Quota action active at 128, timer set to 256: live rate stays 128.
# Rollover: live rate 256 (the timer rate, not the base). Timer expiry:
# live rate 512 (the timer previous, which was the quota base).
reset_state
run_script qos_engine.sh apply-device "$IP1" 512 >/dev/null 2>&1
run_script quotas.sh set "$MAC1" daily 1000000 0 throttle 128 1 >/dev/null
printf '%s|%s|1000000|0|0\n' "$TODAY" "$MAC1" > "$D/analytics.devices"
run_script quotas.sh tick
assert_contains "$(classes)" "128Kbit" "quota fires first in case (b)"
run_script timers.sh device "$IP1" 256 30m >/dev/null 2>&1
assert_contains "$(classes)" "128Kbit" "a less restrictive timer does not move the live rate"
assert_contains "$(cat "$D/timers.conf")" "|restore|512|256" "the timer is recorded with the quota base as previous and its own rate"
awk -F'|' -v OFS='|' -v y="$YESTERDAY" '{$15=y; print}' "$D/quotas.state" > "$D/quotas.state.new" && mv "$D/quotas.state.new" "$D/quotas.state"
printf '%s|%s|1000000|0|0\n' "$YESTERDAY" "$MAC1" > "$D/analytics.devices"
run_script quotas.sh tick
assert_contains "$(classes)" "256Kbit" "rollover restores to the running timer rate, not the quota base"
awk -F'|' -v OFS='|' -v past="$(($(date +%s) - 10))" '$1 == "device" { $3 = past } { print }' "$D/timers.conf" > "$D/timers.conf.new" && mv "$D/timers.conf.new" "$D/timers.conf"
run_script timers.sh tick >/dev/null 2>&1
assert_contains "$(classes)" "512Kbit" "timer expiry restores the timer previous after the quota is gone"

# (c) Quota action active at 128, timer set to 64: the timer wins.
# Expiry: live rate 128 (quota). Rollover: base 512.
reset_state
run_script qos_engine.sh apply-device "$IP1" 512 >/dev/null 2>&1
run_script quotas.sh set "$MAC1" daily 1000000 0 throttle 128 1 >/dev/null
printf '%s|%s|1000000|0|0\n' "$TODAY" "$MAC1" > "$D/analytics.devices"
run_script quotas.sh tick
run_script timers.sh device "$IP1" 64 30m >/dev/null 2>&1
assert_contains "$(classes)" "64Kbit" "a more restrictive timer wins over the quota action"
assert_contains "$(cat "$D/timers.conf")" "|restore|512|64" "the timer records the quota base as previous"
awk -F'|' -v OFS='|' -v past="$(($(date +%s) - 10))" '$1 == "device" { $3 = past } { print }' "$D/timers.conf" > "$D/timers.conf.new" && mv "$D/timers.conf.new" "$D/timers.conf"
run_script timers.sh tick >/dev/null 2>&1
assert_contains "$(classes)" "128Kbit" "timer expiry restores the quota action rate"
awk -F'|' -v OFS='|' -v y="$YESTERDAY" '{$15=y; print}' "$D/quotas.state" > "$D/quotas.state.new" && mv "$D/quotas.state.new" "$D/quotas.state"
printf '%s|%s|1000000|0|0\n' "$YESTERDAY" "$MAC1" > "$D/analytics.devices"
run_script quotas.sh tick
assert_contains "$(classes)" "512Kbit" "rollover restores the base after the timer is gone"

# --- doctor: quota checks -------------------------------------------------
reset_state
run_script quotas.sh set "$MAC1" daily 1000000 500000 throttle 128 1 >/dev/null
out=$(run_script doctor.sh)
assert_contains "$out" "upload allowance for $MAC1 counts policed traffic only" "doctor notes the upload allowance is policed-only"
# Remove the counting objects and the usage row: a connected device with a
# quota but no counters is a warning.
run_script qos_engine.sh remove-device "$IP1" >/dev/null 2>&1
run_script qos_engine.sh remove-device-up "$IP1" >/dev/null 2>&1
rm -f "$D/analytics.devices"
out=$(run_script doctor.sh)
assert_contains "$out" "quota-no-counters" "doctor warns when a quota has no counters"
# Fire the action, then move the live class off the action rate.
run_script qos_engine.sh apply-device "$IP1" 512 >/dev/null 2>&1
printf '%s|%s|1000000|0|0\n' "$TODAY" "$MAC1" > "$D/analytics.devices"
run_script quotas.sh tick >/dev/null 2>&1
assert_contains "$(classes)" "128Kbit" "action fires before the doctor live-rate test"
sed -i 's/128Kbit/256Kbit/' "$TC_STATE/classes.wlan1"
out=$(run_script doctor.sh)
assert_contains "$out" "quota-action-not-live" "doctor warns when the recorded action is not live"

# --- lock: mutating commands refuse when held ----------------------------
reset_state
mkdir -p "$STATE/run"
mkdir "$STATE/run/state.lock"
run_script quotas.sh set "$MAC1" daily 1000000 0 throttle 128 1 >/dev/null 2>&1 && fail "set refuses while the state lock is held" || pass "set refuses while the state lock is held"
out=$(run_script quotas.sh list); rc=$?
assert_eq "$rc" "0" "list still works while the lock is held"
rmdir "$STATE/run/state.lock"
run_script quotas.sh set "$MAC1" daily 1000000 0 throttle 128 1
assert_eq "$?" "0" "set works after the lock is released"
[ -d "$STATE/run/state.lock" ] && fail "set leaves no lock behind" || pass "set leaves no lock behind"

finish
