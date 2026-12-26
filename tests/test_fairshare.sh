#!/bin/sh
# Fair sharing, as a plan: the slice each active device would get.
#
# Nothing here applies anything, and the tests are written to keep it that way:
# the arithmetic is checked against numbers a person can verify, the remainder
# is reported rather than handed out, an offline device is not counted, and the
# file never calls the engine.
set -u
. "$(dirname "$0")/lib.sh"
mkdir -p "$STATE/data"

DEV="$STATE/data/devices.conf"
POL="$STATE/data/global.conf"

# (a) no active devices: a sentence, not a division by zero
out=$(run_script fairshare.sh plan 1024 2>&1)
assert_contains "$out" "active devices: 0" "no active devices is reported as zero"
assert_contains "$out" "no active device" "the plan says there is nothing to share"

# (b) three active devices share the ceiling
{
    printf 'id1|192.168.43.5|aa:bb:cc:dd:ee:01|online|wlan1|-|-|1\n'
    printf 'id2|192.168.43.6|aa:bb:cc:dd:ee:02|online|wlan1|-|-|1\n'
    printf 'id3|192.168.43.7|aa:bb:cc:dd:ee:03|online|wlan1|-|-|1\n'
    printf 'id4|192.168.43.8|aa:bb:cc:dd:ee:04|offline|wlan1|-|-|1\n'
} > "$DEV"
out=$(run_script fairshare.sh plan 1024 2>&1)
assert_contains "$out" "ceiling: 1024 kbit/s" "the ceiling is reported"
assert_contains "$out" "active devices: 3" "an offline device is not counted"
assert_contains "$out" "slice: 341 kbit/s each" "the slice is the ceiling divided by the active count"
assert_contains "$out" "remainder: 1 kbit/s" "the remainder is reported"
assert_not_contains "$out" "aa:bb:cc:dd:ee:04" "an offline device gets no slice"

# (c) the remainder is never handed to the first device in file order
out=$(run_script fairshare.sh plan 1000 2>&1)
assert_contains "$out" "slice: 333 kbit/s each" "a clean division rounds down"
assert_contains "$out" "remainder: 1 kbit/s" "the leftover is stated, not distributed"

# (d) without a rate the recorded global limit is used
printf 'LIMIT_KPS=900\n' > "$POL"
out=$(run_script fairshare.sh show 2>&1)
assert_contains "$out" "ceiling: 900 kbit/s" "the recorded limit is the default ceiling"
assert_contains "$out" "slice: 300 kbit/s each" "the default ceiling is divided the same way"

# (e) no rate anywhere is an error with a reason
rm -f "$POL"
run_script fairshare.sh plan >/dev/null 2>&1 && fail "a plan with no ceiling succeeded" || pass "a plan with no ceiling is refused"

# (f) an invalid rate is refused
run_script fairshare.sh plan nonsense >/dev/null 2>&1 && fail "an invalid rate is accepted" || pass "an invalid rate is refused"

# (g) apply: every online device gets the same per-device limit
write_fixtures
{
    printf 'id1|192.168.43.5|aa:bb:cc:dd:ee:01|online|wlan1|-|-|1\n'
    printf 'id2|192.168.43.6|aa:bb:cc:dd:ee:02|online|wlan1|-|-|1\n'
    printf 'id3|192.168.43.7|aa:bb:cc:dd:ee:03|offline|wlan1|-|-|1\n'
} > "$DEV"
out=$(run_script fairshare.sh apply 1024 2>&1) && pass "apply runs" || fail "apply failed: $out"
assert_contains "$out" "512 kbit/s each" "the share is applied per device"
assert_contains "$(cat "$STATE/data/qos.devices" 2>/dev/null)" "192.168.43.5|512" "the first device carries the share"
assert_contains "$(cat "$STATE/data/qos.devices" 2>/dev/null)" "192.168.43.6|512" "the second device carries the share"
assert_not_contains "$(cat "$STATE/data/qos.devices" 2>/dev/null)" "192.168.43.7|" "an offline device is not given a limit"
assert_eq "$(sed -n 's/^share=//p' "$STATE/data/fairshare.state" 2>/dev/null)" "512" "the state records the share"

# (h) the apply is in the audit trail
run_script audit.sh history 20 2>/dev/null | grep -q 'fairshare.apply' \
    && pass "the apply is recorded in the audit trail" || fail "the apply is not recorded"

# (i) what is refused: no devices, and a share under 1 kbit/s
printf 'id1|192.168.43.5|aa:bb:cc:dd:ee:01|offline|wlan1|-|-|1\n' > "$DEV"
run_script fairshare.sh apply 1024 >/dev/null 2>&1 && fail "apply with no active device succeeded" || pass "apply with no active device is refused"
{
    printf 'id1|192.168.43.5|aa:bb:cc:dd:ee:01|online|wlan1|-|-|1\n'
    printf 'id2|192.168.43.6|aa:bb:cc:dd:ee:02|online|wlan1|-|-|1\n'
} > "$DEV"
run_script fairshare.sh apply 1 >/dev/null 2>&1 && fail "a share under 1 kbit/s was applied" || pass "a share under 1 kbit/s is refused"

# (j) status notices when the device count moved on. The policy is set to the
# ceiling being applied, so that "right after an apply" is a share in step with
# the policy: otherwise the policy-change line fires and this case would be
# asserting something else entirely.
printf 'LIMIT_KPS=1024\n' > "$POL"
run_script fairshare.sh apply 1024 >/dev/null 2>&1
assert_not_contains "$(run_script fairshare.sh status 2>&1)" "stale" "status is not stale right after an apply"
printf 'id1|192.168.43.5|aa:bb:cc:dd:ee:01|online|wlan1|-|-|1\n' > "$DEV"
assert_contains "$(run_script fairshare.sh status 2>&1)" "stale" "status says when the slices no longer match"

# (k) only the apply command moves the policy: the plan and the status are
# reads, and the apply goes through the engine's existing per-device path
grep -q 'qos_engine.sh" apply-device' "$PROJECT_ROOT/scripts/fairshare.sh" \
    && pass "apply goes through the engine's per-device path" \
    || fail "apply does not use the engine's per-device path"
printf 'id1|192.168.43.5|aa:bb:cc:dd:ee:01|online|wlan1|-|-|1\n' > "$DEV"
before=$(cat "$STATE/data/qos.devices" 2>/dev/null)
run_script fairshare.sh plan 1024 >/dev/null 2>&1
run_script fairshare.sh status >/dev/null 2>&1
assert_eq "$(cat "$STATE/data/qos.devices" 2>/dev/null)" "$before" "the plan and the status write no policy"

# (l) the tick follows the devices: a change re-applies, no change does nothing
write_fixtures
{
    printf 'id1|192.168.43.5|aa:bb:cc:dd:ee:01|online|wlan1|-|-|1\n'
    printf 'id2|192.168.43.6|aa:bb:cc:dd:ee:02|online|wlan1|-|-|1\n'
} > "$DEV"
# The policy has to agree with what is applied here, or "no change" is not a
# no-change case: a tick that found a different policy would rightly re-divide.
printf 'LIMIT_KPS=1024\n' > "$POL"
run_script fairshare.sh apply 1024 >/dev/null 2>&1
assert_eq "$(sed -n 's/^share=//p' "$STATE/data/fairshare.state")" "512" "the share is 512 with two devices"
run_script fairshare.sh tick >/dev/null 2>&1
assert_eq "$(sed -n 's/^share=//p' "$STATE/data/fairshare.state")" "512" "a tick with no change keeps the share"

printf 'id1|192.168.43.5|aa:bb:cc:dd:ee:01|online|wlan1|-|-|1\n' > "$DEV"
# The ceiling is the policy in force, not the 1024 this test applied by hand.
# The policy has to be there and has to disagree with the recorded ceiling, or
# this assertion cannot tell the two apart: with no global.conf the tick falls
# back to the recorded number either way and the check passes on the defect.
printf 'LIMIT_KPS=8192\n' > "$POL"
run_script fairshare.sh tick >/dev/null 2>&1 && pass "the tick ran after a device left" || fail "the tick failed"
assert_eq "$(sed -n 's/^share=//p' "$STATE/data/fairshare.state")" "8192" "one device gets the ceiling in force (8192), not the recorded 1024"
assert_eq "$(sed -n 's/^count=//p' "$STATE/data/fairshare.state")" "1" "the state records the new count"

# (m) the supervisor runs the tick, and tolerates a build without it
grep -q 'FAIRSHARE" tick' "$PROJECT_ROOT/service.sh" \
    && pass "the loop ticks fair sharing" || fail "the loop does not tick fair sharing"
grep -q 'if \[ -f "$FAIRSHARE" \]' "$PROJECT_ROOT/service.sh" \
    && pass "a build without the script skips it" || fail "the loop does not guard the tick"

finish
