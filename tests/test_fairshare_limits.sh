#!/bin/sh
# Fair sharing must never raise a device above the limit a person set for it,
# and a share that has stood for hours must not look fresh. Both were true of
# the old code: every online device was written the share, and "stale" meant
# only "the number of devices changed".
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
QDEV="$STATE/data/qos.devices"
ENGINE_LOG="$TMP/engine.calls"
mkdir -p "$STATE/data" "$STATE/run"
printf '1|192.168.43.5|aa:bb:cc:dd:ee:01|online|wlan1|-|-|-|-|-|\n2|192.168.43.6|aa:bb:cc:dd:ee:02|online|wlan1|-|-|-|-|-|\n' > "$DEV"

# The engine is stubbed: what matters here is which rate each device is asked
# for, so every call is logged instead of shaped.
cat > "$copy/scripts/qos_engine.sh" <<'ENG'
#!/bin/sh
printf '%s\n' "$*" >> "$ENGINE_LOG"
exit 0
ENG
chmod 0755 "$copy/scripts/qos_engine.sh"
export ENGINE_LOG
export SCGKEG_QOS_DEVICES_FILE="$QDEV"
run_fair() { "$TEST_SH" "$copy/scripts/fairshare.sh" "$@"; }

# (a) a device with its own lower limit is kept there, not raised to the share
printf '192.168.43.5|2000|1:101|wlan1|0\n' > "$QDEV"
: > "$ENGINE_LOG"
out=$(run_fair apply 6000 2>&1) || fail "apply failed with one device under its own limit"
assert_contains "$out" "kept: aa:bb:cc:dd:ee:01 at its own 2000" "the device under its own limit is reported as kept"
assert_contains "$(cat "$ENGINE_LOG")" "apply-device 192.168.43.6 3000" "the device with no limit gets the share"
assert_not_contains "$(cat "$ENGINE_LOG")" "192.168.43.5 3000" "the device under its own limit is never raised to the share"
assert_eq "$(sed -n 's/^held=//p' "$ST")" "1" "the state records that one device was held"

# (b) a second pass does not creep up either
: > "$ENGINE_LOG"
run_fair apply 6000 >/dev/null 2>&1 || fail "the second apply failed"
assert_not_contains "$(cat "$ENGINE_LOG")" "192.168.43.5" "a second pass still leaves the device under its own limit alone"

# (c) a rate fair sharing wrote itself is not somebody's limit
printf '192.168.43.5|3000|1:101|wlan1|0\n192.168.43.6|3000|1:102|wlan1|0\n' > "$QDEV"
printf 'ceiling=6000\ncount=2\nshare=3000\napplied_at=2026-01-01 00:00:00\nfailed=0\nheld=0\nowned= aa:bb:cc:dd:ee:01 aa:bb:cc:dd:ee:02\n' > "$ST"
: > "$ENGINE_LOG"
out=$(run_fair apply 4000 2>&1) || fail "apply over its own earlier share failed"
assert_contains "$(cat "$ENGINE_LOG")" "apply-device 192.168.43.5 2000" "a rate fair sharing set itself moves down with the share"
assert_not_contains "$out" "kept" "no device is reported kept when every rate is fair sharing's own"

# (d) every device under its own limit: nothing is recorded as applied
printf '192.168.43.5|1000|1:101|wlan1|0\n192.168.43.6|1000|1:102|wlan1|0\n' > "$QDEV"
rm -f "$ST"
: > "$ENGINE_LOG"
out=$(run_fair apply 6000 2>&1) || fail "apply failed when every device keeps its own limit"
assert_contains "$out" "nothing to apply" "the result says nothing was applied"
# A held pass writes state now, so the tick can settle instead of re-firing the
# same pass every cycle - but it must not be recorded as a share in place.
if [ -f "$ST" ]; then
    assert_eq "$(sed -n 's/^mode=//p' "$ST")" "held" "a held pass is recorded as held, not as an applied share"
    assert_eq "$(sed -n 's/^share=//p' "$ST")" "3000" "the held record keeps the share it refused to apply"
else
    fail "a held pass recorded nothing at all, so the tick cannot settle it"
fi
assert_contains "$(cat "$AUDIT" 2>/dev/null)" "fairshare.held" "the audit trail records that the devices held their own limits"

# (e) a share older than the allowed age is stale even when the count matches
old=$(( $(date -u '+%s') - 7200 ))
printf 'ceiling=6000\ncount=2\nshare=3000\napplied_at=2026-01-01 00:00:00\nfailed=0\nheld=0\nowned= aa:bb:cc:dd:ee:01 aa:bb:cc:dd:ee:02\napplied_epoch=%s\n' "$old" > "$ST"
printf '192.168.43.5|3000|1:101|wlan1|0\n192.168.43.6|3000|1:102|wlan1|0\n' > "$QDEV"
status=$(run_fair status 2>&1)
# The age is measured with the wall clock, so the exact number moves: assert a
# range, or a second of delay under load turns this into a flapping test.
age=$(printf '%s\n' "$status" | sed -n 's/.*stale: applied \([0-9][0-9]*\) s ago.*/\1/p' | head -n 1)
case "${age:-}" in
    ''|*[!0-9]*) fail "status did not call an aged share stale on its own" ;;
    *)
        if [ "$age" -ge 7200 ] && [ "$age" -le 7300 ]; then
            pass "status calls an aged share stale on its own (${age} s)"
        else
            fail "status reported an unexpected age for an aged share: ${age}"
        fi
        ;;
esac
: > "$ENGINE_LOG"
run_fair tick >/dev/null 2>&1 || fail "tick failed on an aged share"
assert_contains "$(cat "$ENGINE_LOG")" "apply-device" "tick re-applies a share that has aged out"

# (f) a state from before the age was kept says so instead of looking fresh
printf 'ceiling=6000\ncount=2\nshare=3000\napplied_at=2026-01-01 00:00:00\nfailed=0\n' > "$ST"
status=$(run_fair status 2>&1)
assert_contains "$status" "how long ago that was is not recorded" "an old state without an age is not called fresh"

finish
