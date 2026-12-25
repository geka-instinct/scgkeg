#!/bin/sh
# The coverage report: which features work on this device, and why not.
#
# Every line must come from a fact the engine reports, so the cases that matter
# are pinned with a stub engine rather than with a device fixture: a real tc on
# the test machine would otherwise answer for the phone (the no-tc fixture
# still finds /usr/sbin/tc here).
set -u
. "$(dirname "$0")/lib.sh"
write_fixtures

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

# (a) a device where everything works
stub_engine <<'CAPS'
#!/bin/sh
printf 'tc_available=1\ntc_htb=1\nip_available=1\ntc_ingress=1\ntc_ipv6=1\ntc_fq_codel=available\n'
CAPS
out=$(run_fake 2>&1) || fail "coverage.sh failed: $out"
assert_contains "$out" "global-down|available|" "the download side is reported available"
assert_contains "$out" "device-down|available|" "per-device download is reported available"
assert_contains "$out" "global-up|available|" "the upload side is reported available"
assert_contains "$out" "ipv6-limits|available|" "ipv6 is reported available when the probe accepts filters"

bad=$(printf '%s\n' "$out" | awk -F'|' 'NF != 3 || ($2 != "available" && $2 != "limited" && $2 != "unavailable" && $2 != "unknown") { print }')
assert_eq "$bad" "" "every line has three fields and a known state"

summary=$(run_fake summary 2>&1)
assert_contains "$summary" "available: 7" "the summary counts the available features"
assert_contains "$summary" "unavailable: 0" "the summary counts nothing unavailable on a healthy device"

# (b) no tc at all: the download side says unavailable and names the reason
stub_engine <<'CAPS'
#!/bin/sh
printf 'tc_available=0\ntc_htb=0\nip_available=1\ntc_ingress=0\ntc_ipv6=unknown\n'
CAPS
out=$(run_fake 2>&1)
assert_contains "$out" "global-down|unavailable|tc is missing" "a device without tc says so"
assert_contains "$out" "device-down|unavailable|tc is missing" "the per-device side says so too"
assert_contains "$out" "global-up|unavailable|" "the upload side is unavailable without tc"
assert_not_contains "$out" "global-down|available" "a device without tc is never reported available"

# (c) an undecided check is unknown, never available
stub_engine <<'CAPS'
#!/bin/sh
printf 'tc_available=1\ntc_htb=1\nip_available=1\ntc_ingress=1\ntc_ipv6=unknown\ntc_fq_codel=unknown\n'
CAPS
out=$(run_fake 2>&1)
assert_contains "$out" "ipv6-limits|unknown|" "an unprobed ipv6 check is unknown"
assert_contains "$out" "aqm-fq-codel|unknown|" "an unreported aqm is unknown"
assert_not_contains "$out" "ipv6-limits|available" "an unprobed check is never reported available"

# (d) a rejected probe is unavailable and carries the engine's reason
stub_engine <<'CAPS'
#!/bin/sh
printf 'tc_available=1\ntc_htb=1\nip_available=1\ntc_ingress=1\ntc_ipv6=0\ntc_ipv6_error=this tc rejects match ip6\n'
CAPS
assert_contains "$(run_fake 2>&1)" "ipv6-limits|unavailable|this tc rejects match ip6" "a rejected probe carries the engine's reason"

# (e) no engine at all is an error, not an empty list: an empty list would read
# like a device where nothing works.
stub_engine <<'CAPS'
#!/bin/sh
exit 0
CAPS
run_fake >/dev/null 2>&1 && fail "coverage.sh succeeded with no engine report" || pass "coverage.sh fails when the engine reports nothing"

finish
