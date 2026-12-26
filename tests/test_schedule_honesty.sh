#!/bin/sh
# PROOF: schedule-failed-apply-reported - a window whose limit did not apply returns non-zero, names the half that failed, and is not recorded as applied
# PROOF: schedule-failed-half-retried - the next pass retries after a failed window and clears the failure mark only after the engine accepts it
# PROOF: schedule-failed-restore-kept - a window that ends without the policy coming back keeps its state for the next pass and is not recorded as ended
# What a schedule pass reports when the policy cannot move. A window whose
# limit did not apply must not be recorded as applied, and a window that ended
# without the policy coming back must not be recorded as ended.
set -u
. "$(dirname "$0")/lib.sh"
write_fixtures

copy="$TMP/repo"
mkdir -p "$copy"
(cd "$PROJECT_ROOT" && tar cf - --exclude=dist --exclude=build --exclude=.git .) | (cd "$copy" && tar xf -) \
    || fail "could not copy the project"
GOOD="$TMP/good_engine.sh"
cp "$copy/scripts/qos_engine.sh" "$GOOD"
break_engine() { printf '#!/bin/sh\nexit 1\n' > "$copy/scripts/qos_engine.sh"; chmod 0755 "$copy/scripts/qos_engine.sh"; }
fix_engine() { cp "$GOOD" "$copy/scripts/qos_engine.sh"; chmod 0755 "$copy/scripts/qos_engine.sh"; }

POL="$STATE/data/global.conf"
ST="$STATE/data/schedule.state"
AUDIT="$STATE/data/audit.log"
mkdir -p "$STATE/data"
printf 'LIMIT_KPS=2048\n' > "$POL"

run_tick() {
    # run_tick WHEN: the copy's tick, with the copy's engine
    "$TEST_SH" "$copy/scripts/schedule_tick.sh" run "$1" >/dev/null 2>&1
}

run_script schedules.sh add school all 08:00 16:00 512 >/dev/null 2>&1 || fail "setup schedule failed"

# (a) the apply fails: the pass must fail, and must not claim the window is on
break_engine
if run_tick '2026-12-25 08:00:00'; then
    fail "the pass reported success while the engine was failing"
else
    pass "a pass whose apply failed returns a failure"
fi
assert_eq "$(sed -n 's/^failed=//p' "$ST")" "down" "the state records which half did not apply"
status=$("$TEST_SH" "$copy/scripts/schedule_tick.sh" status 2>&1)
assert_contains "$status" "partly applied: down" "status says the window is only partly applied"
assert_not_contains "$status" "no schedule applied" "status does not pretend nothing happened"
assert_contains "$(cat "$AUDIT" 2>/dev/null)" "schedule.partial" "the audit trail records a partial apply"
grep -q 'schedule.start' "$AUDIT" 2>/dev/null && fail "a partial apply was recorded as a start" || pass "a partial apply is not recorded as a start"

# (b) the engine recovers: the next pass retries and clears the mark
fix_engine
run_tick '2026-12-25 09:00:00' && pass "the retry pass succeeds" || fail "the retry pass failed"
assert_eq "$(sed -n 's/^failed=//p' "$ST")" "" "the failure mark is cleared once the retry applies"
assert_eq "$(sed -n 's/^LIMIT_KPS=//p' "$POL")" "512" "the window's limit is in force after the retry"
assert_contains "$(cat "$AUDIT" 2>/dev/null)" "schedule.retry" "the audit trail records the retry"

# (c) the window ends but the policy cannot be restored: the state must stay
break_engine
if run_tick '2026-12-25 16:00:00'; then
    fail "the ending pass reported success while the restore failed"
else
    pass "an ending pass whose restore failed returns a failure"
fi
[ -f "$ST" ] && pass "the state is kept so the next pass can retry" || fail "the state was cleared although the policy was not restored"
assert_eq "$(sed -n 's/^name=//p' "$ST")" "school" "the state still names the window that is in force"
assert_contains "$(cat "$AUDIT" 2>/dev/null)" "schedule.end-failed" "the audit trail records the failed restore"
grep -q 'schedule.end ' "$AUDIT" 2>/dev/null && fail "a failed restore was recorded as an end" || pass "a failed restore is not recorded as an end"

# (d) once the engine works again the window ends properly
fix_engine
run_tick '2026-12-25 16:01:00' && pass "the next ending pass succeeds" || fail "the next ending pass failed"
[ -f "$ST" ] && fail "the state survived a successful end" || pass "the state is cleared once the policy is restored"
assert_contains "$(cat "$AUDIT" 2>/dev/null)" "schedule.end | school" "the audit trail records a real end"

finish
