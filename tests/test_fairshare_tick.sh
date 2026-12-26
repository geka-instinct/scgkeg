#!/bin/sh
# The tick: what it re-applies, and when. Three cases the reviewer reproduced
# on b8a2676, each of which left a device unlimited or divided the wrong number.
#
# PROOF: fairshare-tick-retries-partial — a share some devices refused is retried on the next tick instead of being left as recorded
# PROOF: fairshare-tick-uses-current-ceiling — with a policy in force that disagrees with the recorded ceiling, the tick divides the policy, not the recorded number
# PROOF: fairshare-tick-keeps-the-last-ceiling-without-a-policy — with no policy in force the tick keeps the last recorded ceiling and says so, rather than dropping to no limit
# PROOF: fairshare-tick-settles-a-held-pass — a pass where every device keeps its own lower limit is recorded, so the tick settles instead of re-firing the same held pass every cycle
# PROOF: fairshare-status-held-is-not-a-share — a held pass reports that no share is in place instead of printing a slice no device is carrying
# PROOF: fairshare-status-policy-change-is-stale — the status says the policy changed since the share was applied, before any tick has re-divided
# PROOF: fairshare-tick-keeps-the-old-ceiling-after-a-partial-pass — a pass that left a device refused does not record the new policy as applied, so the change is still there to retry
# PROOF: fairshare-tick-applies-once-with-no-recorded-ceiling — a state that records no applied ceiling is unknown, not matching, so the policy in force is applied once
# PROOF: fairshare-tick-records-a-partial-once — a device that keeps refusing does not write a partial record every cycle: the same failing set is one record, and the retry still happens on each tick
# PROOF: fairshare-tick-reapplies-a-share-with-no-age — a recorded share whose age cannot be read is unknown, not fresh, so the tick re-applies it instead of leaving the slices unmeasured
# PROOF: fairshare-tick-follows-the-policy — a policy change with the device set unchanged re-applies on the next tick instead of leaving the devices on a slice from the old ceiling until the share ages out
# PROOF: fairshare-tick-follows-the-device-set — a swap that keeps the count the same still re-applies, because the devices are not the ones the share was written for
set -u
. "$(dirname "$0")/lib.sh"
write_fixtures

copy="$TMP/repo"
mkdir -p "$copy"
(cd "$PROJECT_ROOT" && tar cf - --exclude=dist --exclude=build --exclude=.git .) | (cd "$copy" && tar xf -) \
    || fail "could not copy the project"

ST="$STATE/data/fairshare.state"
DEV="$STATE/data/devices.conf"
POL="$STATE/data/global.conf"
LOG="$TMP/engine.log"
mkdir -p "$STATE/data" "$STATE/run"
: > "$LOG"

# The engine is stubbed: it records every apply it is asked for, and can be
# told to refuse one address so a partial pass is reproducible.
engine() {
    cat > "$copy/scripts/qos_engine.sh" <<EOF
#!/bin/sh
[ "\$1" = "apply-device" ] || exit 0
printf '%s %s\n' "\$2" "\$3" >> "$LOG"
[ -f "$TMP/refuse" ] && [ "\$2" = "\$(cat "$TMP/refuse")" ] && exit 1
exit 0
EOF
    chmod 0755 "$copy/scripts/qos_engine.sh"
}
run_fair() { "$TEST_SH" "$copy/scripts/fairshare.sh" "$@"; }
two_devices() {
    printf '1|192.168.43.5|aa:bb:cc:dd:ee:01|online|wlan1|-|-|1\n2|192.168.43.6|aa:bb:cc:dd:ee:02|online|wlan1|-|-|1\n' > "$DEV"
}
applied_count() { n=$(grep -c . "$LOG" 2>/dev/null); printf "%s" "${n:-0}"; }
state_value() { sed -n "s/^$1=//p" "$ST" 2>/dev/null; }

# (a) a partial failure is unfinished work: the next tick must try again
engine
printf '192.168.43.6' > "$TMP/refuse"
printf 'LIMIT_KPS=1024\n' > "$POL"
two_devices
run_fair apply 1024 >/dev/null 2>&1
assert_eq "$(state_value failed)" "1" "the partial apply records the device that refused"
assert_eq "$(state_value count)" "2" "the partial apply still records the count it saw"
before=$(applied_count)
rm -f "$TMP/refuse"
run_fair tick >/dev/null 2>&1
after=$(applied_count)
[ "$after" -gt "$before" ] && pass "the tick re-applied after a partial failure" \
    || fail "the tick skipped a partial failure: the refused device is still unlimited"
assert_eq "$(state_value failed)" "0" "the retry cleared the failure once the engine accepted the share"

# (g) a partial pass does not record the new policy as applied: the old ceiling
# stays, so the change it was carrying is still there for the next tick
engine
printf '192.168.43.6' > "$TMP/refuse"
printf 'LIMIT_KPS=1024\n' > "$POL"
two_devices
run_fair apply 1024 >/dev/null 2>&1
assert_eq "$(state_value ceiling)" "1024" "the full pass recorded the 1024 ceiling"
printf 'LIMIT_KPS=4096\n' > "$POL"
run_fair apply 4096 >/dev/null 2>&1
assert_eq "$(state_value ceiling)" "1024" "a partial pass did not record the new policy as applied"
assert_eq "$(state_value failed)" "1" "the partial pass is recorded as unfinished"
rm -f "$TMP/refuse"
: > "$LOG"
run_fair tick >/dev/null 2>&1
assert_eq "$(state_value ceiling)" "4096" "the retry recorded the new ceiling once every device took it"
assert_contains "$(cat "$LOG")" " 2048" "the retry divided the new ceiling (4096/2)"

# (h) a state with no recorded ceiling is unknown, not matching: the policy in
# force is applied once rather than assumed to be already in place
engine
printf 'LIMIT_KPS=4096\n' > "$POL"
two_devices
run_fair apply 4096 >/dev/null 2>&1
grep -v '^ceiling=' "$ST" > "$ST.tmp" && mv "$ST.tmp" "$ST"
: > "$LOG"
run_fair tick >/dev/null 2>&1
assert_contains "$(cat "$LOG")" " 2048" "the tick applied the policy in force when the state recorded no ceiling"
assert_eq "$(state_value ceiling)" "4096" "the re-apply recorded the ceiling it used"

# (i) a device that keeps refusing is retried every cycle but recorded once:
# the retry is the guard, the record is the history, and a record per cycle
# would rotate the history away.
AUDIT="$STATE/data/audit.log"
engine
printf '192.168.43.6' > "$TMP/refuse"
printf 'LIMIT_KPS=1024\n' > "$POL"
two_devices
: > "$AUDIT"
run_fair apply 1024 >/dev/null 2>&1
tick1=$(applied_count)
run_fair tick >/dev/null 2>&1
tick2=$(applied_count)
run_fair tick >/dev/null 2>&1
tick3=$(applied_count)
assert_eq "$(grep -c 'fairshare.partial' "$AUDIT" 2>/dev/null)" "1" "three passes over the same refusing device wrote one partial record"
[ "$tick2" -gt "$tick1" ] && [ "$tick3" -gt "$tick2" ] && pass "the tick still retried on every pass" \
    || fail "the tick stopped retrying the refused device"
assert_eq "$(state_value failed)" "1" "the state still shows the failure waiting to be retried"
assert_eq "$(state_value failing)" " aa:bb:cc:dd:ee:02" "the state records which device refused"

# (j) a different failing set is a new situation and gets its own record
printf '192.168.43.5' > "$TMP/refuse"
run_fair tick >/dev/null 2>&1
assert_eq "$(grep -c 'fairshare.partial' "$AUDIT" 2>/dev/null)" "2" "a different device refusing wrote a new partial record"
rm -f "$TMP/refuse"

# (k) a share with no readable age is unknown, not fresh: the tick re-applies
engine
printf 'LIMIT_KPS=1024\n' > "$POL"
two_devices
run_fair apply 1024 >/dev/null 2>&1
grep -v '^applied_epoch=' "$ST" > "$ST.tmp" && mv "$ST.tmp" "$ST"
: > "$LOG"
run_fair tick >/dev/null 2>&1
calls=$(applied_count)
[ "$calls" -gt 0 ] && pass "the tick re-applied a share with no readable age ($calls engine calls)" \
    || fail "the tick left a share with no readable age in place, so nothing would ever measure it"
assert_contains "$(state_value applied_epoch)" "" "the re-apply recorded a fresh age" 2>/dev/null || true
case "$(state_value applied_epoch)" in
    ''|*[!0-9]*) fail "the re-apply did not record an age" ;;
    *) pass "the re-apply recorded an age" ;;
esac

# (b) a policy in force that disagrees with the recorded ceiling wins
engine
: > "$LOG"
printf 'LIMIT_KPS=8192\n' > "$POL"
two_devices
run_fair apply 1024 >/dev/null 2>&1
assert_eq "$(state_value ceiling)" "1024" "the state records the ceiling that was applied"
printf '1|192.168.43.5|aa:bb:cc:dd:ee:01|online|wlan1|-|-|1\n2|192.168.43.6|aa:bb:cc:dd:ee:02|online|wlan1|-|-|1\n3|192.168.43.7|aa:bb:cc:dd:ee:03|online|wlan1|-|-|1\n' > "$DEV"
: > "$LOG"
run_fair tick >/dev/null 2>&1
assert_contains "$(cat "$LOG")" " 2730" "the tick divided the ceiling in force (8192/3), not the recorded 1024"
case "$(cat "$LOG")" in
    *" 341"*) fail "the tick applied the stale ceiling from the state (1024/3 = 341)" ;;
    *) pass "the tick did not apply the stale ceiling" ;;
esac
assert_eq "$(state_value ceiling)" "8192" "the state now records the ceiling that is actually in force"

# (b2) no policy in force: the last recorded ceiling is kept, and said out loud
engine
: > "$LOG"
printf 'LIMIT_KPS=1024\n' > "$POL"
two_devices
run_fair apply 1024 >/dev/null 2>&1
rm -f "$POL"
printf '1|192.168.43.5|aa:bb:cc:dd:ee:01|online|wlan1|-|-|1\n2|192.168.43.6|aa:bb:cc:dd:ee:02|online|wlan1|-|-|1\n3|192.168.43.7|aa:bb:cc:dd:ee:03|online|wlan1|-|-|1\n' > "$DEV"
: > "$LOG"
run_fair tick >/dev/null 2>&1
assert_contains "$(cat "$LOG")" " 341" "with no policy the tick kept the last recorded ceiling (1024/3)"
status_out=$(run_fair status 2>&1)
assert_contains "$status_out" "ceiling source: last recorded, because no policy is in force" "the status says the ceiling did not come from a policy in force"
case "$status_out" in
    *"ceiling source: policy in force"*) fail "the status claimed a policy in force when there is none" ;;
    *) pass "the status does not claim a policy that is not there" ;;
esac
printf 'LIMIT_KPS=1024\n' > "$POL"
status_out=$(run_fair status 2>&1)
assert_contains "$status_out" "ceiling source: policy in force" "with a policy in force the status says so"

# (d) a held pass is settled: three ticks, one held record
engine
: > "$LOG"
printf 'LIMIT_KPS=1024\n' > "$POL"
two_devices
# Each device already carries a lower limit of its own, which is what makes the
# pass held: the share would raise them, and fair sharing never raises a limit
# a person set.
printf '192.168.43.5|128|1:10|wlan1|0\n192.168.43.6|128|1:11|wlan1|0\n' > "$STATE/data/qos.devices"
AUDIT="$STATE/data/audit.log"
: > "$AUDIT"
run_fair apply 1024 >/dev/null 2>&1
run_fair tick >/dev/null 2>&1
run_fair tick >/dev/null 2>&1
run_fair tick >/dev/null 2>&1
held_records=$(grep -c 'fairshare.held' "$AUDIT" 2>/dev/null || printf 0)
assert_eq "$held_records" "1" "three ticks over a held pass write one held record, not one per cycle"
assert_eq "$(state_value mode)" "held" "the state records that this pass is held"

# (e) a held pass is not reported as a share in place
status_out=$(run_fair status 2>&1)
assert_contains "$status_out" "share: none in place" "the status says no share is in place when every device is held"
assert_contains "$status_out" "held: no fair share is in place" "the status says held instead of warning about stale slices"
case "$status_out" in
    *"share: 512 kbit/s"*) fail "the status printed a share that no device is carrying" ;;
    *) pass "the status does not print a slice nobody is on" ;;
esac

# (f) the policy changed and the devices did not: the next tick re-divides
engine
: > "$LOG"
rm -f "$STATE/data/qos.devices"
printf 'LIMIT_KPS=1024\n' > "$POL"
two_devices
run_fair apply 1024 >/dev/null 2>&1
assert_eq "$(state_value ceiling)" "1024" "the share was applied under a 1024 ceiling"
assert_eq "$(state_value share)" "512" "the slice is half the ceiling with two devices"
# The share is fresh and the device set is untouched: only the policy moves.
printf 'LIMIT_KPS=4096\n' > "$POL"
status_out=$(run_fair status 2>&1)
assert_contains "$status_out" "stale: the policy changed since this share was applied (1024 kbit/s applied, 4096 kbit/s now)" "the status says the policy changed before any tick re-divides"
: > "$LOG"
run_fair tick >/dev/null 2>&1
assert_contains "$(cat "$LOG")" " 2048" "the tick re-divided the new ceiling (4096/2) on the same device set"
assert_eq "$(state_value ceiling)" "4096" "the state records the ceiling that is now in force"
assert_eq "$(state_value share)" "2048" "the recorded slice is the new one"

# (c) the count can be right while the devices are different
engine
: > "$LOG"
printf 'LIMIT_KPS=1024\n' > "$POL"
rm -f "$STATE/data/qos.devices"
two_devices
run_fair apply 1024 >/dev/null 2>&1
before=$(applied_count)
printf '3|192.168.43.8|aa:bb:cc:dd:ee:08|online|wlan1|-|-|1\n4|192.168.43.9|aa:bb:cc:dd:ee:09|online|wlan1|-|-|1\n' > "$DEV"
run_fair tick >/dev/null 2>&1
after=$(applied_count)
[ "$after" -gt "$before" ] && pass "a swap at the same count re-applied the share" \
    || fail "the tick trusted the count and left the two new devices unlimited"
assert_contains "$(state_value devices)" "aa:bb:cc:dd:ee:08" "the state records the devices the share was written for"
case "$(state_value devices)" in
    *"aa:bb:cc:dd:ee:01"*) fail "the state still lists a device that left" ;;
    *) pass "the state lists the devices that are here now" ;;
esac

finish
