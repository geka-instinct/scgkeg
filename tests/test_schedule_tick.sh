#!/bin/sh
# Applying a schedule, and putting things back afterwards.
#
# The rule under test is the one the group voted on: a window applies its
# limits when it starts, a manual change inside the window wins and is not
# overwritten, and when the window ends the policy returns to what it was
# before the window - not to the schedule and not to the manual value.
set -u
. "$(dirname "$0")/lib.sh"
write_fixtures

POL="$STATE/data/global.conf"
POLUP="$STATE/data/global.up.conf"
ST="$STATE/data/schedule.state"

# (a) a window applies when it starts
run_script qos_engine.sh apply-global 2048 wlan1 >/dev/null 2>&1 || fail "setup apply failed"
run_script schedules.sh add school all 08:00 16:00 512 >/dev/null 2>&1 || fail "setup schedule failed"
run_script schedule_tick.sh run '2026-12-25 07:59:00' >/dev/null 2>&1
assert_eq "$(sed -n 's/^LIMIT_KPS=//p' "$POL")" "2048" "nothing is applied before the window starts"
run_script schedule_tick.sh run '2026-12-25 08:00:00' >/dev/null 2>&1 && pass "the tick ran" || fail "the tick failed"
assert_eq "$(sed -n 's/^LIMIT_KPS=//p' "$POL")" "512" "the window's limit is applied when it starts"
assert_eq "$(sed -n 's/^name=//p' "$ST")" "school" "the state names the applied window"
assert_eq "$(sed -n 's/^base_down=//p' "$ST")" "2048" "the state records what to go back to"

# (b) a second pass inside the window changes nothing and writes no line
before=$(wc -l < "$ST" | tr -d ' ')
run_script schedule_tick.sh run '2026-12-25 10:00:00' >/dev/null 2>&1
assert_eq "$(sed -n 's/^LIMIT_KPS=//p' "$POL")" "512" "a second pass inside the window leaves the policy alone"
assert_eq "$(wc -l < "$ST" | tr -d ' ')" "$before" "a second pass does not rewrite the state"

# (c) a manual change inside the window wins and is not overwritten
run_script qos_engine.sh apply-global 1024 wlan1 >/dev/null 2>&1
run_script schedule_tick.sh run '2026-12-25 12:00:00' >/dev/null 2>&1
assert_eq "$(sed -n 's/^LIMIT_KPS=//p' "$POL")" "1024" "a manual change inside the window is not overwritten"

# (d) when the window ends the policy returns to the base, not the manual value
run_script schedule_tick.sh run '2026-12-25 16:00:00' >/dev/null 2>&1 && pass "the ending tick ran" || fail "the ending tick failed"
assert_eq "$(sed -n 's/^LIMIT_KPS=//p' "$POL")" "2048" "the base policy is back after the window, not the manual value"
[ -f "$ST" ] && fail "the state survived the end of the window" || pass "the state is cleared when the window ends"

# (e) a window with an upload limit applies both directions
run_script schedules.sh add evening all 18:00 22:00 768 256 >/dev/null 2>&1
run_script schedule_tick.sh run '2026-12-25 18:30:00' >/dev/null 2>&1
assert_eq "$(sed -n 's/^LIMIT_KPS=//p' "$POL")" "768" "the download limit is applied"
assert_eq "$(sed -n 's/^LIMIT_KPS=//p' "$POLUP")" "256" "the upload limit is applied"

# (f) a disabled window never applies
run_script schedule_tick.sh run '2026-12-25 23:00:00' >/dev/null 2>&1
run_script schedules.sh disable evening >/dev/null 2>&1
run_script schedule_tick.sh run '2026-12-25 18:30:00' >/dev/null 2>&1
assert_eq "$(sed -n 's/^LIMIT_KPS=//p' "$POL")" "2048" "a disabled window does not apply"

# (g) the start and the end are in the audit trail
run_script audit.sh history 30 2>/dev/null | grep -q 'schedule.start' \
    && pass "starting a window is recorded" || fail "starting a window is not recorded"
run_script audit.sh history 30 2>/dev/null | grep -q 'schedule.end' \
    && pass "ending a window is recorded" || fail "ending a window is not recorded"

# (h) status answers without changing anything
out=$(run_script schedule_tick.sh status 2>&1)
assert_contains "$out" "no schedule applied" "status says when nothing is applied"

# (i) the supervisor loop runs the pass before the reconcile, and tolerates a
# build where the script is absent
SVC="$PROJECT_ROOT/service.sh"
tick_line=$(grep -n 'SCHEDULE_TICK" run' "$SVC" | head -1 | cut -d: -f1)
rec_line=$(grep -n '"$QOS" reconcile' "$SVC" | head -1 | cut -d: -f1)
if [ -n "$tick_line" ] && [ -n "$rec_line" ] && [ "$tick_line" -lt "$rec_line" ]; then
    pass "the loop settles schedules before the reconcile"
else
    fail "the loop does not run the schedule pass before the reconcile"
fi
grep -q 'if \[ -f "$SCHEDULE_TICK" \]' "$SVC" \
    && pass "a build without the script skips it instead of failing the cycle" \
    || fail "the loop does not guard the schedule pass"

finish
