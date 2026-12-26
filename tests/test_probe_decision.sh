#!/bin/sh
# The supervisor's upload probe decision: when a new measurement is due.
#
# The probe itself needs tc and a device; the decision does not, so the decision
# is tested here against recorded verdicts. What matters is that a conclusive
# verdict ages: the policy signature only moves when the policy does, and the
# offload path can come back without the policy moving at all.
#
# PROOF: probe-decision-ages-a-conclusive-verdict — a conclusive verdict whose signature still matches is measured again once it is older than PROBE_MAX_AGE, and is left alone while it is fresh
# PROOF: probe-decision-follows-the-policy — a verdict recorded for another policy signature is due again, whatever its age
# PROOF: probe-decision-retries-an-inconclusive — an inconclusive verdict is retried after AUTO_RETRY_SECONDS and not before
set -u
. "$(dirname "$0")/lib.sh"
write_fixtures

PROBE="$SCGKEG_DATA_DIR/offload.probe"

# The signature the module computes for the fixture interface, taken from the
# module itself rather than copied into the test.
now_signature() {
    ( . "$PROJECT_ROOT/scripts/common.sh" >/dev/null 2>&1; scgkeg_probe_signature wlan1 10 )
}
record_probe() {
    # $1 verdict, $2 ts (default now), $3 signature (default current)
    _ts=${2:-$(date -u '+%s')}
    if [ "$#" -ge 3 ]; then _sig="$3"; else _sig=$(now_signature); fi
    mkdir -p "$SCGKEG_DATA_DIR"
    {
        printf 'verdict=%s\n' "$1"
        printf 'reason=\n'
        printf 'iface=wlan1\n'
        printf 'upstream=rmnet_data0\n'
        printf 'pref=10\n'
        printf 'window=30\n'
        printf 'signature=%s\n' "$_sig"
        printf 'ts=%s\n' "$_ts"
    } > "$PROBE"
}
# The decision through the module's own command, so the test exercises the
# same path the supervisor takes.
due_reason() {
    run_script datapath_probe.sh due wlan1 10 2>/dev/null
}
# The two intervals, read from the module source rather than copied into the
# test, so a change to either is picked up here instead of drifting.
module_value() {
    sed -n "s/^$1=//p" "$PROJECT_ROOT/scripts/datapath_probe.sh" | head -n 1
}
max_age=$(module_value PROBE_MAX_AGE)
retry=$(module_value AUTO_RETRY_SECONDS)
case "$max_age" in ''|*[!0-9]*) fail "PROBE_MAX_AGE is not a number: $max_age"; max_age=21600 ;; esac
case "$retry" in ''|*[!0-9]*) fail "AUTO_RETRY_SECONDS is not a number: $retry"; retry=300 ;; esac

now=$(date -u '+%s')

# (a) a fresh conclusive verdict is not due again
record_probe enforced "$now"
out=$(due_reason)
[ -z "$out" ] && pass "a fresh conclusive verdict is left alone" || fail "a fresh conclusive verdict was treated as due: $out"

# (b) the same verdict, older than the maximum age, is measured again
record_probe enforced "$((now - max_age - 60))"
out=$(due_reason)
case "$out" in
    *"s old"*) pass "an aged conclusive verdict is measured again ($out)" ;;
    *) fail "an aged conclusive verdict was trusted: '$out'" ;;
esac

# (c) one second inside the age is still trusted
record_probe enforced "$((now - max_age + 60))"
out=$(due_reason)
[ -z "$out" ] && pass "a verdict just inside the age is still trusted" || fail "a verdict just inside the age was treated as due: $out"

# (d) a verdict for another policy is due whatever its age
record_probe enforced "$now" "some-other-policy"
out=$(due_reason)
case "$out" in
    *"policy changed"*) pass "a verdict for another policy is due again" ;;
    *) fail "a verdict for another policy was trusted: '$out'" ;;
esac

# (e) an inconclusive verdict is retried after the retry interval, not before
record_probe inconclusive "$((now - retry + 30))"
out=$(due_reason)
[ -z "$out" ] && pass "a fresh inconclusive verdict waits for the retry interval" || fail "a fresh inconclusive verdict was retried early: $out"
record_probe inconclusive "$((now - retry - 30))"
out=$(due_reason)
case "$out" in
    *inconclusive*) pass "an old inconclusive verdict is retried" ;;
    *) fail "an old inconclusive verdict was not retried: '$out'" ;;
esac

# (f) no record at all is due
rm -f "$PROBE"
out=$(due_reason)
[ -n "$out" ] && pass "no recorded measurement is due ($out)" || fail "no recorded measurement was treated as current"

finish
