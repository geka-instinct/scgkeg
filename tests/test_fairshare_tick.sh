#!/bin/sh
# The tick: what it re-applies, and when. Three cases the reviewer reproduced
# on b8a2676, each of which left a device unlimited or divided the wrong number.
#
# PROOF: fairshare-tick-retries-partial — a share some devices refused is retried on the next tick instead of being left as recorded
# PROOF: fairshare-tick-uses-current-ceiling — with a policy in force that disagrees with the recorded ceiling, the tick divides the policy, not the recorded number
# PROOF: fairshare-tick-keeps-the-last-ceiling-without-a-policy — with no policy in force the tick keeps the last recorded ceiling and says so, rather than dropping to no limit
# PROOF: fairshare-tick-settles-a-held-pass — a pass where every device keeps its own lower limit is recorded, so the tick settles instead of re-firing the same held pass every cycle
# PROOF: fairshare-status-held-is-not-a-share — a held pass reports that no share is in place instead of printing a slice no device is carrying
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
