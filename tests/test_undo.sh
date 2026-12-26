#!/bin/sh
# Undo: taking back the last policy change, by request.
#
# The engine already restores the previous policy when an apply fails. This is
# the other case: the apply succeeded and the user wants it back the way it
# was. What is tested here is the shape of the promise: only a successful
# change becomes an undo point, the point is one level and expires, undo is
# itself recorded, and a partial restore never leaves the kernel and the files
# disagreeing.
set -u
. "$(dirname "$0")/lib.sh"
write_fixtures

GLOBAL_RATE() { sed -n 's/^LIMIT_KPS=//p' "$STATE/data/global.conf" 2>/dev/null; }

# (a) nothing to undo on a fresh install
out=$(run_script qos_engine.sh undo 2>&1) && fail "undo succeeded with no record" || pass "undo refuses with no record"
assert_contains "$out" "nothing to undo" "the refusal says why"
assert_contains "$(run_script qos_engine.sh undo-info 2>&1)" "nothing to undo" "undo-info agrees there is nothing"

# (b) a successful change becomes the point, and undo takes it back
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1 || fail "setup apply failed"
assert_eq "$(GLOBAL_RATE)" "512" "the first policy is saved"
run_script qos_engine.sh apply-global 1024 wlan1 >/dev/null 2>&1 || fail "second apply failed"
assert_eq "$(GLOBAL_RATE)" "1024" "the second policy is saved"

info=$(run_script qos_engine.sh undo-info 2>&1)
assert_contains "$info" "qos.apply-global" "undo-info names the change it would take back"
assert_contains "$info" "usable for another" "undo-info says how long the point lasts"

run_script qos_engine.sh undo >/dev/null 2>&1 && pass "undo succeeded" || fail "undo failed"
assert_eq "$(GLOBAL_RATE)" "512" "undo restored the previous policy"
assert_contains "$(cat "$TC_STATE/classes.wlan1" 2>/dev/null)" "512Kbit" "the kernel was reconciled to the restored policy"

# (c) one level: the point is consumed, so undo cannot ping-pong
run_script qos_engine.sh undo >/dev/null 2>&1 && fail "a second undo succeeded" || pass "a second undo is refused"
assert_eq "$(GLOBAL_RATE)" "512" "the refused undo changed nothing"

# (d) undo is a state change, so it is in the audit trail
run_script audit.sh history 20 2>/dev/null | grep -q 'qos.undo' \
    && pass "undo is recorded in the audit trail" || fail "undo is not in the audit trail"

# (e) a failed change never becomes an undo point
run_script qos_engine.sh apply-global 2048 wlan1 >/dev/null 2>&1 || fail "setup apply failed"
printf '4096\n' > "$TC_STATE/fail-rate"   # class installs at 4096 now fail, like a kernel rejection
run_script qos_engine.sh apply-global 4096 wlan1 >/dev/null 2>&1 && fail "the doomed apply succeeded" || pass "the doomed apply failed"
rm -f "$TC_STATE/fail-rate"
assert_eq "$(GLOBAL_RATE)" "2048" "the failed apply left the policy alone"
run_script qos_engine.sh undo >/dev/null 2>&1 || fail "undo failed after the failed apply"
assert_eq "$(GLOBAL_RATE)" "512" "undo still takes back the last successful change, not the failed one"

# (f) a point that is too old is refused, not applied
run_script qos_engine.sh apply-global 3072 wlan1 >/dev/null 2>&1 || fail "setup apply failed"
# Age the point rather than the clock: an epoch far in the past is exactly
# what a point left over from days ago looks like.
sed -i 's/^epoch=.*/epoch=1/' "$STATE/data/undo/last/meta"
out=$(run_script qos_engine.sh undo 2>&1) && fail "an expired point was applied" || pass "an expired point is refused"
assert_eq "$(GLOBAL_RATE)" "3072" "the refused undo changed nothing"
assert_contains "$out" "refused" "the refusal says it expired"
assert_contains "$(run_script qos_engine.sh undo-info 2>&1)" "expired" "undo-info reports the point as expired"

# (g) a partial restore keeps the point and exits non-zero
run_script qos_engine.sh apply-global 4096 wlan1 >/dev/null 2>&1 || fail "setup apply failed"
# Make the restore itself fail by taking cp away: every file fails to come
# back, which is the partial case in its worst form. The suite may run as
# root, so permissions cannot be used to force this.
out=$(SCGKEG_CP=/bin/false run_script qos_engine.sh undo 2>&1) && fail "a partial restore reported success" || pass "a partial restore exits non-zero"
assert_contains "$out" "partial" "the report says the restore was partial"
assert_contains "$out" "global.conf" "the report names the file that did not come back"
[ -d "$STATE/data/undo/last" ] && pass "the point is kept for a retry" || fail "the point was dropped on a partial restore"
# And once the cause is gone, the retry works: the point is still usable.
run_script qos_engine.sh undo >/dev/null 2>&1 && pass "the kept point can be retried" || fail "the retry failed"
assert_eq "$(GLOBAL_RATE)" "3072" "the retry restored the policy"

# (h) the files a restore writes stay private
[ -d "$STATE/data/undo" ] && [ "$(ls -ld "$STATE/data/undo" | cut -c1-10)" = "drwx------" ] \
    && pass "the undo directory is 0700" || fail "the undo directory is not 0700"

finish
