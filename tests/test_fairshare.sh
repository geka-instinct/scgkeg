#!/bin/sh
# Fair sharing, as a plan: the slice each active device would get.
#
# PROOF: fairshare-keeps-an-explicit-limit-above-the-share — a device whose own limit is above the share keeps it, is not overwritten with the share, and is not recorded as fair sharing's own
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

# (i) an explicit limit ABOVE the share is kept, not overwritten. The earlier
# form only preserved limits under the share, so a device set to 4096 was
# silently given the 512 share and then recorded as fair sharing's own; the
# person's number was gone and the tick never brought it back.
write_fixtures
{
    printf 'id1|192.168.43.5|aa:bb:cc:dd:ee:01|online|wlan1|-|-|1\n'
    printf 'id2|192.168.43.6|aa:bb:cc:dd:ee:02|online|wlan1|-|-|1\n'
} > "$DEV"
printf 'LIMIT_KPS=1024\n' > "$POL"
mkdir -p "$STATE/data"
{
    printf '192.168.43.5|4096\n'
    printf '192.168.43.6|100\n'
} > "$STATE/data/qos.devices"
out=$(run_script fairshare.sh apply 1024 2>&1)
assert_contains "$out" "kept: aa:bb:cc:dd:ee:01 at its own 4096 kbit/s, above the 512 share" "a limit above the share is kept and named as above it"
assert_contains "$out" "kept: aa:bb:cc:dd:ee:02 at its own 100 kbit/s, under the 512 share" "a limit under the share is kept as before"
assert_contains "$(cat "$STATE/data/qos.devices" 2>/dev/null)" "192.168.43.5|4096" "the device above the share still carries its own limit"
assert_contains "$(cat "$STATE/data/qos.devices" 2>/dev/null)" "192.168.43.6|100" "the device under the share still carries its own limit"
assert_not_contains "$(cat "$STATE/data/qos.devices" 2>/dev/null)" "192.168.43.5|512" "the device above the share was not overwritten with the share"
assert_contains "$(cat "$STATE/data/fairshare.state" 2>/dev/null)" "owned=" "the state records no device as fair sharing's own"
assert_not_contains "$(sed -n 's/^owned=//p' "$STATE/data/fairshare.state" 2>/dev/null)" "aa:bb:cc:dd:ee:01" "the overwritten device is not recorded as ours"
status=$(run_script fairshare.sh status 2>&1)
assert_contains "$status" "carrying: 0 of 2" "the status says how many devices actually carry the share, not how many were addressed"
assert_contains "$status" "above: 1 device(s)" "the status names the device held above the share"
# Case 1 of the table: a policy is in force and the recorded ceiling is the one
# it carries, so that ceiling is what the default class holds.
assert_contains "$status" "ceiling applies: traffic without its own device limit" "with a policy in force the status says what the ceiling applies to"
assert_contains "$status" "note: a device with its own limit can exceed the ceiling" "with a policy in force the note says a device can exceed the ceiling"
assert_not_contains "$status" "enforced globally" "the status does not claim the ceiling is enforced over the devices"
assert_not_contains "$status" "ceiling recorded:" "with the policy and the recorded ceiling equal, nothing is reported as unapplied"

# The sentence does not depend on where the ceiling came from: with no policy
# the status says the same thing about what the ceiling applies to, because the
# tree behaves the same way either way.
rm -f "$POL"
status_no=$(run_script fairshare.sh status 2>&1)
# Case 3 of the table: no policy, so nothing applies the recorded ceiling and
# the status has to say that rather than borrow the sentence that describes an
# applied one.
assert_contains "$status_no" "ceiling applies: nothing; no policy is in force" "with no policy the status says nothing applies the ceiling"
assert_contains "$status_no" "the ceiling is only a division target here" "with no policy the note says the ceiling is only a division target"
assert_not_contains "$status_no" "ceiling applies: traffic without its own device limit" "with no policy the status does not claim the ceiling is applied"
case "$status_no" in
    *"enforced globally"*) fail "the status claimed a global enforcement with no policy" ;;
    *) pass "the status does not claim a global enforcement that is not there" ;;
esac

# Case 2 of the table: a policy is in force but the state recorded a different
# ceiling, so the policy's rate is what applies and the recorded one is named as
# not applied. The claim must not be attached to the wrong number.
printf 'LIMIT_KPS=6000\n' > "$POL"
sed -i 's/^ceiling=.*/ceiling=12000/' "$STATE/data/fairshare.state"
status_mismatch=$(run_script fairshare.sh status 2>&1)
assert_contains "$status_mismatch" "ceiling applied: 6000 kbit/s, from the policy in force" "a policy rate that differs from the recorded ceiling is named as what applies"
assert_contains "$status_mismatch" "ceiling recorded: 12000 kbit/s, from an earlier pass, not applied" "the recorded ceiling is named as not applied"
assert_not_contains "$status_mismatch" "ceiling applies: traffic without its own device limit" "the applied sentence is not used for a ceiling that is not the recorded one"

# (n) the ceiling is raised underneath an explicit limit. The limit survives the
# raise, the slices recompute from the new ceiling, and the device is still
# named as above the share because it still is. This is the case that catches a
# raise being treated as a reason to overwrite a person's own number.
write_fixtures
{
    printf 'id1|192.168.43.5|aa:bb:cc:dd:ee:01|online|wlan1|-|-|1\n'
    printf 'id2|192.168.43.6|aa:bb:cc:dd:ee:02|online|wlan1|-|-|1\n'
} > "$DEV"
printf 'LIMIT_KPS=1024\n' > "$POL"
{
    printf '192.168.43.5|8192\n'
    printf '192.168.43.6|0\n'
} > "$STATE/data/qos.devices"
run_script fairshare.sh apply 1024 >/dev/null 2>&1
assert_contains "$(sed -n 's/^share=//p' "$STATE/data/fairshare.state")" "512" "at the old ceiling the share is 512"
assert_contains "$(cat "$STATE/data/qos.devices")" "192.168.43.5|8192" "the explicit limit is kept at the old ceiling"

printf 'LIMIT_KPS=8192\n' > "$POL"
run_script fairshare.sh tick >/dev/null 2>&1
assert_eq "$(sed -n 's/^share=//p' "$STATE/data/fairshare.state")" "4096" "the slices recompute from the raised ceiling"
assert_eq "$(sed -n 's/^ceiling=//p' "$STATE/data/fairshare.state")" "8192" "the state records the raised ceiling"
assert_contains "$(cat "$STATE/data/qos.devices")" "192.168.43.5|8192" "the explicit limit survives the raise"
assert_not_contains "$(sed -n 's/^owned=//p' "$STATE/data/fairshare.state")" "aa:bb:cc:dd:ee:01" "the kept limit is not recorded as fair sharing's own"
status_raise=$(run_script fairshare.sh status 2>&1)
assert_contains "$status_raise" "ceiling: 8192 kbit/s" "the status reports the raised ceiling"
assert_contains "$status_raise" "above: 1 device(s)" "the device is still named as above the share"
assert_contains "$status_raise" "ceiling applies: traffic without its own device limit" "the raised ceiling is described by what it applies to"

finish
