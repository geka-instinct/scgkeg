#!/bin/sh
# The coverage report: which features work on this device, and why not.
#
# Every line must come from a fact the engine reports or a measurement already
# recorded, so the cases that matter are pinned with a stub engine rather than
# with a device fixture: a real tc on the test machine would otherwise answer
# for the phone (the no-tc fixture still finds /usr/sbin/tc here).
#
# PROOF: coverage-upload-is-measured — the upload side takes its state from the upload probe's recorded verdict and the policy signature that says whether that verdict still applies, and from nothing else
# PROOF: coverage-no-measurement-is-unknown — with the police installed and no recorded measurement the upload side is unknown, never supported and never limited
# PROOF: coverage-state-names-no-enforcement — the four states are supported, limited, unsupported and unknown, and no line says a limit is in force
# PROOF: coverage-portal-unproven — the portal line says that the login page appearing to a client is unproven rather than reporting a working portal
# PROOF: coverage-stale-measurement-is-unknown — a recorded measurement whose policy signature no longer matches is reported unknown with the command to re-measure, never as a measurement
set -u
. "$(dirname "$0")/lib.sh"
write_fixtures

PROBE="$SCGKEG_DATA_DIR/offload.probe"

# A stub engine: coverage.sh reads `capabilities` from the script beside it.
stub_engine() {
    mkdir -p "$TMP/fake/scripts"
    cp "$PROJECT_ROOT/scripts/coverage.sh" "$PROJECT_ROOT/scripts/common.sh" "$TMP/fake/scripts/"
    cat > "$TMP/fake/scripts/qos_engine.sh"
    chmod 0755 "$TMP/fake/scripts/qos_engine.sh"
}
run_fake() {
    "$TEST_SH" "$TMP/fake/scripts/coverage.sh" "$@"
}
# The probe's recorded result, in the format datapath_probe.sh writes.
# The signature coverage.sh compares against, computed the way the module
# computes it rather than by copying the formula into the test.
now_signature() {
    ( . "$PROJECT_ROOT/scripts/common.sh" >/dev/null 2>&1; scgkeg_probe_signature wlan1 )
}
record_probe() {
    # $1 verdict, $2 fraction percent, $3 reason, $4 signature (default: current)
    if [ "$#" -ge 4 ]; then _rp_sig="$4"; else _rp_sig=$(now_signature); fi
    mkdir -p "$SCGKEG_DATA_DIR"
    {
        printf 'verdict=%s\n' "$1"
        printf 'reason=%s\n' "${3:-}"
        printf 'iface=wlan1\n'
        printf 'upstream=rmnet_data0\n'
        printf 'pref=10\n'
        printf 'window=30\n'
        printf 'police_bytes=8000\n'
        printf 'iface_rx_bytes=10000\n'
        printf 'upstream_bytes=7000\n'
        printf 'police_dropped=3\n'
        printf 'police_nodes=1\n'
        printf 'fraction_percent=%s\n' "${2:-}"
        printf 'signature=%s\n' "$_rp_sig"
    } > "$PROBE"
}
no_probe() { rm -f "$PROBE"; }

HEALTHY='#!/bin/sh
printf '"'"'tc_available=1\ntc_htb=1\nip_available=1\ntc_ipv6=1\ntc_fq_codel=available\n'"'"'
'
NOTC='#!/bin/sh
printf '"'"'tc_available=0\ntc_htb=0\nip_available=1\ntc_ipv6=unknown\n'"'"'
'

# (a) a device where everything works, with a measurement behind the upload line
stub_engine <<CAPS
$HEALTHY
CAPS
record_probe enforced 82 "police saw 82% of interface RX"
out=$(run_fake 2>&1) || fail "coverage.sh failed: $out"
assert_contains "$out" "global-down|supported|" "the download side is reported supported"
assert_contains "$out" "device-down|supported|" "per-device download is reported supported"
assert_contains "$out" "global-up|supported|the upload probe measured the police seeing the client upload (82% over 30s)" "the upload side quotes the measurement it was given"
assert_contains "$out" "ipv6-limits|supported|" "ipv6 is reported supported when the probe accepts filters"

bad=$(printf '%s\n' "$out" | awk -F'|' 'NF != 3 || ($2 != "supported" && $2 != "limited" && $2 != "unsupported" && $2 != "unknown") { print }')
assert_eq "$bad" "" "every line has three fields and one of the four states"

# No line may use a word that claims enforcement happened.
case "$out" in
    *"|available|"*|*"|unavailable|"*) fail "a line still uses available/unavailable, which reads as a claim about enforcement" ;;
    *) pass "no line uses available or unavailable" ;;
esac

summary=$(run_fake summary 2>&1)
assert_contains "$summary" "supported: 6" "the summary counts the supported features"
assert_contains "$summary" "limited: 1" "the summary counts the one feature present with a caveat"
assert_contains "$summary" "unsupported: 0" "the summary counts nothing unsupported on a healthy device"
assert_contains "$summary" "unknown: 0" "the summary counts nothing unknown when everything was answered"

# (b) no tc at all: the download side says unsupported and names the reason
stub_engine <<CAPS
$NOTC
CAPS
no_probe
out=$(run_fake 2>&1)
assert_contains "$out" "global-down|unsupported|tc is missing" "a device without tc says so"
assert_contains "$out" "device-down|unsupported|tc is missing" "the per-device side says so too"
assert_contains "$out" "global-up|unsupported|no ingress police can be installed here: tc is missing" "the upload side says why no police can be installed"
assert_not_contains "$out" "global-down|supported" "a device without tc is never reported supported"

# (c) the police is installed and no measurement was ever taken: the upload side
# must be unknown. This is the case the report exists for — tc being present is
# not evidence that the police sees the client's upload.
stub_engine <<CAPS
$HEALTHY
CAPS
no_probe
out=$(run_fake 2>&1)
assert_contains "$out" "global-up|unknown|no traffic measurement recorded yet" "an unmeasured upload side is unknown and says how to measure it"
assert_contains "$out" "device-up|unknown|" "the per-device upload side is unknown too"
assert_not_contains "$out" "global-up|supported" "installed shaping alone never reports the upload side supported"
assert_not_contains "$out" "global-up|limited" "installed shaping alone never reports the upload side limited"

# (d) the verdict decides the state, one case each
record_probe partial 61 "only 61% reached the police"
out=$(run_fake 2>&1)
assert_contains "$out" "global-up|limited|the upload probe measured only part of the client upload reaching the police (61% over 30s)" "a partial measurement is limited and quotes the fraction"
record_probe bypassed 12 "most upload never reached the police"
out=$(run_fake 2>&1)
assert_contains "$out" "global-up|unsupported|the upload probe measured the client upload bypassing the police (12% over 30s)" "a bypassed measurement is unsupported"
assert_not_contains "$out" "global-up|supported" "a bypassed measurement is never reported supported"
record_probe inconclusive "" "the window was idle"
out=$(run_fake 2>&1)
assert_contains "$out" "global-up|unknown|the upload probe ran and could not decide: the window was idle" "an inconclusive probe stays unknown and carries its reason"

# (e) an undecided check is unknown, never supported
stub_engine <<'CAPS'
#!/bin/sh
printf 'tc_available=1\ntc_htb=1\nip_available=1\ntc_ipv6=unknown\ntc_fq_codel=unknown\n'
CAPS
record_probe enforced 90 "measured"
out=$(run_fake 2>&1)
assert_contains "$out" "ipv6-limits|unknown|" "an unprobed ipv6 check is unknown"
assert_contains "$out" "aqm-fq-codel|unknown|" "an unreported aqm is unknown"
assert_not_contains "$out" "ipv6-limits|supported" "an unprobed check is never reported supported"

# (f) a rejected probe is unsupported and carries the engine's reason
stub_engine <<'CAPS'
#!/bin/sh
printf 'tc_available=1\ntc_htb=1\nip_available=1\ntc_ipv6=0\ntc_ipv6_error=this tc rejects match ip6\n'
CAPS
assert_contains "$(run_fake 2>&1)" "ipv6-limits|unsupported|this tc rejects match ip6" "a rejected probe carries the engine's reason"

# (g) the portal: redirecting is not the same as the page appearing
stub_engine <<CAPS
$HEALTHY
CAPS
out=$(run_fake 2>&1)
assert_contains "$out" "portal|limited|iptables is present" "the portal line does not claim the portal works"
assert_contains "$out" "whether the login page appears to a client is unproven" "the portal line says the page appearing is unproven"
SCGKEG_IPTABLES=/nonexistent/iptables
export SCGKEG_IPTABLES
out=$(run_fake 2>&1)
SCGKEG_IPTABLES="$BIN/iptables"
export SCGKEG_IPTABLES
assert_contains "$out" "portal|unsupported|iptables is missing" "without iptables the portal cannot redirect at all"

# (h) a measurement taken under a policy that has since changed is stale. The
# reviewer reproduced this: a record carrying verdict=enforced and a signature
# from another policy printed "the upload probe measured..." while the policy
# was no longer the one that was measured.
stub_engine <<CAPS
$HEALTHY
CAPS
record_probe enforced 100 "police saw the whole upload" "wlan1|99|none|0"
out=$(run_fake 2>&1)
assert_contains "$out" "global-up|unknown|the recorded measurement is stale: the policy changed since the probe ran" "a measurement from another policy is unknown, not a measurement"
assert_not_contains "$out" "global-up|supported" "a stale measurement never reads as a measurement"
assert_not_contains "$out" "global-up|limited" "a stale measurement never reads as a partial result"
record_probe enforced 100 "police saw the whole upload" "$(now_signature)"
out=$(run_fake 2>&1)
assert_contains "$out" "global-up|supported|the upload probe measured the police seeing the client upload" "a measurement under the current policy still reads as measured"

# A record with no signature at all cannot be tied to a policy, so it is not a
# measurement either.
record_probe enforced 95 "police saw the upload" ""
out=$(run_fake 2>&1)
assert_contains "$out" "global-up|unknown|the recorded result carries no policy signature" "a record without a signature is unknown and says why"
assert_not_contains "$out" "global-up|supported" "a record without a signature never reads as measured"

# (i) the engine must not publish an unmeasured value under a measured name.
grep -q 'tc_ingress=' "$PROJECT_ROOT/scripts/qos_engine.sh" \
    && fail "the engine still publishes tc_ingress, which is htb under a measured name" \
    || pass "the engine publishes no tc_ingress line"

# (h) no engine at all is an error, not an empty list: an empty list would read
# like a device where nothing works.
stub_engine <<'CAPS'
#!/bin/sh
exit 0
CAPS
run_fake >/dev/null 2>&1 && fail "coverage.sh succeeded with no engine report" || pass "coverage.sh fails when the engine reports nothing"

finish
