#!/bin/sh
# What fair sharing records when the engine refuses. A share that no device
# accepted must not be recorded as applied, and a share that only some devices
# accepted must say so.
set -u
. "$(dirname "$0")/lib.sh"
write_fixtures

copy="$TMP/repo"
mkdir -p "$copy"
(cd "$PROJECT_ROOT" && tar cf - --exclude=dist --exclude=build --exclude=.git .) | (cd "$copy" && tar xf -) \
    || fail "could not copy the project"

ST="$STATE/data/fairshare.state"
AUDIT="$STATE/data/audit.log"
DEV="$STATE/data/devices.conf"
mkdir -p "$STATE/data" "$STATE/run"
printf '1|192.168.43.5|aa:bb:cc:dd:ee:01|online|wlan1|-|-|-|-|-|\n2|192.168.43.6|aa:bb:cc:dd:ee:02|online|wlan1|-|-|-|-|-|\n' > "$DEV"

# The point is what fairshare records for each engine outcome, so the engine
# is stubbed rather than driven: a real one that cannot shape in a test
# directory would make every case look like a failure.
break_engine() { printf '#!/bin/sh\nexit 1\n' > "$copy/scripts/qos_engine.sh"; chmod 0755 "$copy/scripts/qos_engine.sh"; }
fix_engine() { printf '#!/bin/sh\nexit 0\n' > "$copy/scripts/qos_engine.sh"; chmod 0755 "$copy/scripts/qos_engine.sh"; }
half_engine() {
    # Accepts one device, refuses the other: the partial case.
    printf '#!/bin/sh\n[ "$1" = "apply-device" ] && [ "$2" = "192.168.43.6" ] && exit 1\nexit 0\n' > "$copy/scripts/qos_engine.sh"
    chmod 0755 "$copy/scripts/qos_engine.sh"
}
run_fair() { "$TEST_SH" "$copy/scripts/fairshare.sh" "$@"; }

# (a) nothing accepts the share
break_engine
if out=$(run_fair apply 1024 2>&1); then
    fail "apply reported success while no device accepted the share"
else
    pass "an apply no device accepted returns a failure"
fi
assert_contains "$out" "none of the 2 devices accepted" "the refusal names what happened"
[ -f "$ST" ] && fail "a share no device accepted was recorded as applied" || pass "nothing is recorded when nothing applied"
assert_contains "$(cat "$AUDIT" 2>/dev/null)" "fairshare.failed" "the audit trail records the failure"
grep -q 'fairshare.apply ' "$AUDIT" 2>/dev/null && fail "a failed apply was recorded as an apply" || pass "a failed apply is not recorded as an apply"

# (b) only some devices accept it
half_engine
if out=$(run_fair apply 1024 2>&1); then
    fail "a partly applied share reported success"
else
    pass "a partly applied share returns a failure"
fi
assert_contains "$out" "applied to 1 of 2 devices" "the result counts what was applied and what was not"
assert_contains "$out" "aa:bb:cc:dd:ee:02" "the result names the device that refused"
assert_eq "$(sed -n 's/^failed=//p' "$ST")" "1" "the state records how many devices refused"
status=$(run_fair status 2>&1)
assert_contains "$status" "partly applied" "status says the share is only partly applied"
assert_contains "$(cat "$AUDIT" 2>/dev/null)" "fairshare.partial" "the audit trail records a partial apply"

# (c) every device accepts it: the share is recorded cleanly
fix_engine
run_fair apply 1024 >/dev/null 2>&1 && pass "a clean apply succeeds" || fail "a clean apply failed"
assert_eq "$(sed -n 's/^failed=//p' "$ST")" "0" "a clean apply records no failures"
assert_eq "$(sed -n 's/^share=//p' "$ST")" "512" "the share is recorded once it is applied"
status=$(run_fair status 2>&1)
assert_not_contains "$status" "partly applied" "status does not mention failures after a clean apply"

finish
