#!/bin/sh
# PROOF: ipv6-gate — the IPv6 gate mirrors the IPv4 shape and reports partial coverage
# V2-F: full IPv6 per-device shaping (dual-stack).
# Every case runs against the tc mock (which models `protocol ipv6` /
# `match ip6 dst|src`); on-device verification is pending — device testing
# is paused by the user — so nothing here proves the real kernel accepts
# `match ip6`. That is what the live capability probe gates on the device.
set -u
. "$(dirname "$0")/lib.sh"
write_fixtures

# The capability probe is pinned on for most cases: they assert what the
# engine does when the kernel accepts `match ip6` filters. The probe
# itself — live and forced-failure — is tested separately below.
export SCGKEG_TC_IPV6_OVERRIDE=1

# --------------------------------------------------------------------------
# Unit tests: validation and normalisation (common.sh)
# --------------------------------------------------------------------------
norm() {
    SCGKEG_STATE_DIR="$STATE" "$TEST_SH" -c '. "$PROJECT_ROOT/scripts/common.sh" >/dev/null 2>&1; scgkeg_normalise_ipv6 "$1"' _ "$1"
}
valid() {
    SCGKEG_STATE_DIR="$STATE" "$TEST_SH" -c '. "$PROJECT_ROOT/scripts/common.sh" >/dev/null 2>&1; if scgkeg_valid_ipv6 "$1"; then echo yes; else echo no; fi' _ "$1"
}
global() {
    SCGKEG_STATE_DIR="$STATE" "$TEST_SH" -c '. "$PROJECT_ROOT/scripts/common.sh" >/dev/null 2>&1; if scgkeg_ipv6_global "$1"; then echo yes; else echo no; fi' _ "$1"
}

assert_eq "$(norm '2001:db8::5')" '2001:0db8:0000:0000:0000:0000:0000:0005' "compressed address expands to the canonical form"
assert_eq "$(norm '2001:0DB8:0:0:0:0:0:5')" '2001:0db8:0000:0000:0000:0000:0000:0005' "two textual forms of one address normalise to the same record"
assert_eq "$(norm '2001:db8:0:1::9')" '2001:0db8:0000:0001:0000:0000:0000:0009' "middle :: expansion pads the right groups"
assert_eq "$(valid '2001:db8::5')" 'yes' "a global unicast address is valid"
assert_eq "$(valid '::1')" 'yes' "loopback is syntactically valid"
assert_eq "$(valid '2001:db8::5%wlan2')" 'no' "a zone id is rejected"
assert_eq "$(valid '2001:db8:::5')" 'no' "a triple colon is rejected"
assert_eq "$(valid '2001:db8::5/64')" 'no' "a prefix suffix is rejected"
assert_eq "$(valid '')" 'no' "an empty address is rejected"
assert_eq "$(valid '2001:db8::zzzz')" 'no' "non-hex groups are rejected"
assert_eq "$(global '2001:db8::5')" 'yes' "2001:db8::/32 counts as global unicast"
assert_eq "$(global '::1')" 'no' "loopback is not global"
assert_eq "$(global 'fe80::1')" 'no' "link-local is not global"
assert_eq "$(global 'fd00::1')" 'no' "ULA is not global"
assert_eq "$(global 'ff02::1')" 'no' "multicast is not global"

# --------------------------------------------------------------------------
# Fixture: two global IPv6 addresses for one device (stable + temporary),
# one ULA address that must never be shaped, and the link-local row the
# stock fixture already carries.
# --------------------------------------------------------------------------
printf '2001:db8::5 dev wlan1 lladdr aa:bb:cc:dd:ee:01 REACHABLE\n' >> "$FIXTURE/neigh.wlan1"
printf '2001:db8:0:1::9 dev wlan1 lladdr aa:bb:cc:dd:ee:01 REACHABLE\n' >> "$FIXTURE/neigh.wlan1"
printf 'fd00::6 dev wlan1 lladdr aa:bb:cc:dd:ee:02 REACHABLE\n' >> "$FIXTURE/neigh.wlan1"
run_script hotspot.sh reconcile >/dev/null 2>&1

unshaped=$(run_script qos_engine.sh status 2>/dev/null | grep 'IPv6:' || true)
assert_contains "$unshaped" '2001:db8::5' "the snapshot's global IPv6 addresses are reported before any limit is applied"
assert_contains "$unshaped" '2001:db8:0:1::9' "the temporary privacy address is reported too, not just the stable one"
assert_not_contains "$unshaped" 'fd00::6' "a ULA address is never reported as unshaped traffic"
assert_not_contains "$unshaped" 'fe80::' "a link-local address is never reported as unshaped traffic"

# --------------------------------------------------------------------------
# Live capability probe (no override): installs, verifies and removes a
# throwaway filter, and names its cause when the kernel rejects it.
# --------------------------------------------------------------------------
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1
unset SCGKEG_TC_IPV6_OVERRIDE
caps=$(run_script qos_engine.sh capabilities)
assert_contains "$caps" 'tc_ipv6=1' "the live probe reports IPv6 support when the kernel accepts match ip6"
assert_not_contains "$(cat "$TC_STATE/filters.wlan1" 2>/dev/null)" '501' "the egress probe leaves no filter behind"
assert_not_contains "$(cat "$TC_STATE/ingressfilters.wlan1" 2>/dev/null)" '501' "the ingress probe leaves no filter behind"
: > "$TC_STATE/fail-ipv6"
caps=$(run_script qos_engine.sh capabilities)
assert_contains "$caps" 'tc_ipv6=0' "a rejecting tc is reported as unsupported, not as a broken apply"
assert_contains "$caps" 'tc_ipv6_error=' "the probe failure names its cause"
rm -f "$TC_STATE/fail-ipv6"
export SCGKEG_TC_IPV6_OVERRIDE=1

# --------------------------------------------------------------------------
# (a) IPv6 download filter install + read-back
# --------------------------------------------------------------------------
out=$(run_script qos_engine.sh apply-device 192.168.43.5 256 wlan1)
assert_contains "$out" 'full' "applying a device limit when both protocols are shaped reports full coverage"
assert_contains "$(cat "$TC_STATE/filters.wlan1")" 'protocol ipv6 pref 100 u32 match ip6 dst 2001:0db8:0000:0000:0000:0000:0000:0005/128 flowid 1:100' "the stable address gets an IPv6 filter at the same pref and class as IPv4"
assert_contains "$(cat "$TC_STATE/filters.wlan1")" 'match ip6 dst 2001:0db8:0000:0001:0000:0000:0000:0009/128 flowid 1:100' "the temporary address gets its own IPv6 filter at the same pref and class"
assert_contains "$(cat "$TC_STATE/filters.wlan1")" 'match c0a82b05/ffffffff flowid 1:100' "the IPv4 filter is still installed at the same pref"
assert_contains "$(cat "$STATE/data/qos.devices.v6")" '2001:0db8:0000:0000:0000:0000:0000:0005|256|1:100|wlan1|aa:bb:cc:dd:ee:01' "the stable address is recorded in qos.devices.v6"
assert_contains "$(cat "$STATE/data/qos.devices.v6")" '2001:0db8:0000:0001:0000:0000:0000:0009|256|1:100|wlan1|aa:bb:cc:dd:ee:01' "the temporary address is recorded in qos.devices.v6"

# (b) IPv4+IPv6 together: one class carries the rate once, status says full.
assert_eq "$(grep -c 'class htb 1:100' "$TC_STATE/classes.wlan1")" '1' "one HTB class carries the shared download cap, not one per protocol"
st=$(run_script qos_engine.sh status)
assert_contains "$st" 'IPv6 coverage 192.168.43.5 (aa:bb:cc:dd:ee:01): full' "status reports the device fully limited when both protocols are shaped"
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" 'ipv6-shaped' "the doctor reports every known address shaped"
assert_not_contains "$doc" 'ipv6-unshaped' "the doctor does not warn about shaped addresses"
# A healthy report said "every known global IPv6 address of a limited device
# is shaped" and then, one line later, "no client with a global IPv6 address
# seen (limits are IPv4-only)". The second line is only true when there is no
# v6 client at all, which is a different condition from "there are clients and
# they are all shaped".
assert_not_contains "$doc" 'no client with a global IPv6 address seen' "a healthy report does not also claim there are no IPv6 clients"

# (c) IPv4 unaffected: a device with no global IPv6 address gets no IPv6
# tc calls at all, and a failed probe leaves IPv4 working.
before=$(grep -c 'protocol ipv6' "$TC_STATE/calls")
out=$(run_script qos_engine.sh apply-device 192.168.43.6 128 wlan1)
after=$(grep -c 'protocol ipv6' "$TC_STATE/calls")
assert_eq "$after" "$before" "an IPv4-only device causes no IPv6 tc calls at all"
assert_not_contains "$(cat "$TC_STATE/filters.wlan1")" 'protocol ipv6 pref 101' "no IPv6 sibling is installed for the IPv4-only device"
assert_contains "$(cat "$TC_STATE/filters.wlan1")" 'match c0a82b06/ffffffff flowid 1:101' "the IPv4-only device still gets its IPv4 filter"
export SCGKEG_TC_IPV6_OVERRIDE=0
out=$(run_script qos_engine.sh apply-device 192.168.43.5 256 wlan1)
assert_contains "$out" 'unsupported' "a failed probe is reported, not hidden"
assert_contains "$(cat "$TC_STATE/filters.wlan1")" 'match c0a82b05/ffffffff flowid 1:100' "IPv4 proceeds untouched when the probe fails"
st=$(run_script qos_engine.sh status)
assert_contains "$st" 'ipv6-unsupported' "status names the unsupported state distinctly"
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" 'ipv6-unsupported' "the doctor reports ipv6-unsupported when the probe fails"
assert_not_contains "$doc" 'ipv6-unshaped' "an unsupported kernel is not reported as unshaped"
# The device has a global IPv6 address and the kernel will not shape it: the
# old doctor printed "no client with a global IPv6 address seen" for this,
# a false OK in the same report that said IPv6 traffic is unshaped.
assert_not_contains "$doc" 'no client with a global IPv6 address seen' "an unsupported kernel is not reported as having no IPv6 client"
assert_contains "$doc" 'has a global IPv6 address this kernel cannot shape' "the doctor says the address exists and cannot be shaped"
export SCGKEG_TC_IPV6_OVERRIDE=1

# (d) Repeated Apply Regression Test (mandatory): ten applies, then a rate
# change — exactly one node per protocol per address, latest rate wins.
i=0
while [ "$i" -lt 10 ]; do
    run_script qos_engine.sh apply-device 192.168.43.5 256 wlan1 >/dev/null 2>&1
    i=$((i + 1))
done
run_script qos_engine.sh apply-device 192.168.43.5 128 wlan1 >/dev/null 2>&1
run_script qos_engine.sh apply-device 192.168.43.5 128 wlan1 >/dev/null 2>&1
assert_eq "$(grep -c 'protocol ip pref 100' "$TC_STATE/filters.wlan1")" '1' "ten applies leave exactly one IPv4 download node at the pref"
assert_eq "$(grep -c 'protocol ipv6 pref 100' "$TC_STATE/filters.wlan1")" '2' "ten applies leave exactly one IPv6 download node per address at the shared pref"
assert_eq "$(grep -c 'match ip6 dst 2001:0db8:0000:0000:0000:0000:0000:0005/128' "$TC_STATE/filters.wlan1")" '1' "the stable address keeps one download node"
assert_eq "$(grep -c 'match ip6 dst 2001:0db8:0000:0001:0000:0000:0000:0009/128' "$TC_STATE/filters.wlan1")" '1' "the temporary address keeps one download node"
assert_contains "$(cat "$TC_STATE/classes.wlan1")" 'class htb 1:100 parent 1:1 rate 128Kbit' "the latest rate wins after repeated applies"

# (e) Upload police, both protocols, and the global catch-alls.
out=$(run_script qos_engine.sh apply-device-up 192.168.43.5 256 wlan1)
assert_contains "$out" 'full' "applying a device upload limit when both protocols are policed reports full coverage"
assert_eq "$(grep -c 'protocol ip pref 10 ' "$TC_STATE/ingressfilters.wlan1")" '1' "one IPv4 upload police node at the device prio"
assert_eq "$(grep -c 'protocol ipv6 pref 10 ' "$TC_STATE/ingressfilters.wlan1")" '2' "one IPv6 upload police node per address at the same prio"
assert_contains "$(cat "$TC_STATE/ingressfilters.wlan1")" 'match ip6 src 2001:0db8:0000:0000:0000:0000:0000:0005/128 police rate 256Kbit' "the stable address gets an IPv6 upload police node at the policy rate"
assert_contains "$(cat "$TC_STATE/ingressfilters.wlan1")" 'match ip6 src 2001:0db8:0000:0001:0000:0000:0000:0009/128 police rate 256Kbit' "the temporary address gets an IPv6 upload police node at the policy rate"
out=$(run_script qos_engine.sh apply-global-up 512 wlan1)
assert_contains "$out" 'full' "applying the global upload limit when both catch-alls install reports full coverage"
assert_eq "$(grep -c 'protocol ip pref 999 ' "$TC_STATE/ingressfilters.wlan1")" '1' "one IPv4 global upload catch-all at prio 999"
assert_eq "$(grep -c 'protocol ipv6 pref 999 ' "$TC_STATE/ingressfilters.wlan1")" '1' "one IPv6 global upload catch-all at the same prio 999"
assert_contains "$(cat "$TC_STATE/ingressfilters.wlan1")" 'protocol ipv6 pref 999 u32 match u32 0x0 0x0 police rate 512Kbit' "the IPv6 catch-all matches all IPv6 sources at the global rate"

# (i) Accounting summation (fixture-level, PR #5 contract): the per-protocol
# counters at one prio each read 1 and sum to the total nodes at that prio,
# keyed by the same MAC — one MAC row, not one row per protocol.
counts=$(SCGKEG_STATE_DIR="$STATE" "$TEST_SH" -c '. "$PROJECT_ROOT/scripts/common.sh" >/dev/null 2>&1; printf "%s %s" "$(scgkeg_ingress_police_count wlan1 10 ip)" "$(scgkeg_ingress_police_count wlan1 10 ipv6)"' _)
assert_eq "$counts" '1 2' "per-protocol upload counters at one prio are each readable (1 IPv4 node, 2 IPv6 nodes)"
total=$(grep -c 'pref 10 ' "$TC_STATE/ingressfilters.wlan1")
assert_eq "$total" '3' "the per-protocol counters sum to the total nodes at the prio"

# (j) Multi-line tc output (audit 3.3): verification must read the
# real ss171113 block shape, not the mock's old one-line records.
# Each assertion below FAILS on the pre-fix code (0/1 mismatches) and
# PASSES after the block-tracking rewrite.
out=$(run_script qos_engine.sh apply-device 192.168.43.5 256 wlan1)
assert_contains "$out" 'full' "multi-line listing: applying a device limit still reports full coverage"
out=$(run_script qos_engine.sh apply-device-up 192.168.43.5 256 wlan1)
assert_contains "$out" 'full' "multi-line listing: applying a device upload limit still reports full coverage"
# Direct helper checks against the multi-line listing (addresses from the
# fixture: stable 2001:0db8:…:0005, temporary 2001:0db8:0:1::9):
has6=$(SCGKEG_STATE_DIR="$STATE" "$TEST_SH" -c '. "$PROJECT_ROOT/scripts/common.sh" >/dev/null 2>&1; if scgkeg_ingress_has_ip6 wlan1 10 2001:0db8:0000:0000:0000:0000:0000:0005; then echo yes; else echo no; fi' _)
assert_eq "$has6" 'yes' "ingress_has_ip6 finds the IPv6 police node in a multi-line listing"
cnt6=$(SCGKEG_STATE_DIR="$STATE" "$TEST_SH" -c '. "$PROJECT_ROOT/scripts/common.sh" >/dev/null 2>&1; scgkeg_ingress_police_count_for_ip wlan1 10 2001:0db8:0000:0000:0000:0000:0000:0005/128 ipv6' _)
assert_eq "$cnt6" '1' "ingress_police_count_for_ip counts one node per address in a multi-line listing"
hasf=$(SCGKEG_STATE_DIR="$STATE" "$TEST_SH" -c '. "$PROJECT_ROOT/scripts/common.sh" >/dev/null 2>&1; if scgkeg_filter_has_ip wlan1 1: 2001:0db8:0000:0000:0000:0000:0000:0005 1:100 ipv6; then echo yes; else echo no; fi' _)
assert_eq "$hasf" 'yes' "filter_has_ip finds the IPv6 download filter in a multi-line listing"
cntf=$(SCGKEG_STATE_DIR="$STATE" "$TEST_SH" -c '. "$PROJECT_ROOT/scripts/common.sh" >/dev/null 2>&1; scgkeg_egress_filter_count_for_ip wlan1 100 2001:0db8:0000:0000:0000:0000:0000:0005/128 ipv6' _)
assert_eq "$cntf" '1' "egress_filter_count_for_ip counts one node per address in a multi-line listing"
# No churn: reconcile must leave an installed-and-verified filter alone.
before=$(grep -c 'filter add.*match ip6 src 2001:0db8:0000:0000:0000:0000:0000:0005' "$TC_STATE/calls")
run_script qos_engine.sh reconcile >/dev/null 2>&1
after=$(grep -c 'filter add.*match ip6 src 2001:0db8:0000:0000:0000:0000:0000:0005' "$TC_STATE/calls")
assert_eq "$after" "$before" "reconcile does not reinstall a verified IPv6 upload filter"
st=$(run_script qos_engine.sh status)
assert_contains "$st" 'IPv6 coverage 192.168.43.5 (aa:bb:cc:dd:ee:01): full' "status still reports full coverage after a reconcile on multi-line output"
# Pretty form (tc-ip6-pretty marker): the same checks against the
# `match ip6 src|dst <addr>/128` listing. A pretty-only implementation
# would pass these and fail the hex checks above.
: > "$TC_STATE/tc-ip6-pretty"
out=$(run_script qos_engine.sh apply-device 192.168.43.5 256 wlan1)
assert_contains "$out" 'full' "pretty listing: applying a device limit still reports full coverage"
out=$(run_script qos_engine.sh apply-device-up 192.168.43.5 256 wlan1)
assert_contains "$out" 'full' "pretty listing: applying a device upload limit still reports full coverage"
has6=$(SCGKEG_STATE_DIR="$STATE" "$TEST_SH" -c '. "$PROJECT_ROOT/scripts/common.sh" >/dev/null 2>&1; if scgkeg_ingress_has_ip6 wlan1 10 2001:0db8:0000:0000:0000:0000:0000:0005; then echo yes; else echo no; fi' _)
assert_eq "$has6" 'yes' "ingress_has_ip6 finds the IPv6 police node in a pretty listing"
cnt6=$(SCGKEG_STATE_DIR="$STATE" "$TEST_SH" -c '. "$PROJECT_ROOT/scripts/common.sh" >/dev/null 2>&1; scgkeg_ingress_police_count_for_ip wlan1 10 2001:0db8:0000:0000:0000:0000:0000:0005/128 ipv6' _)
assert_eq "$cnt6" '1' "ingress_police_count_for_ip counts one node per address in a pretty listing"
hasf=$(SCGKEG_STATE_DIR="$STATE" "$TEST_SH" -c '. "$PROJECT_ROOT/scripts/common.sh" >/dev/null 2>&1; if scgkeg_filter_has_ip wlan1 1: 2001:0db8:0000:0000:0000:0000:0000:0005 1:100 ipv6; then echo yes; else echo no; fi' _)
assert_eq "$hasf" 'yes' "filter_has_ip finds the IPv6 download filter in a pretty listing"
cntf=$(SCGKEG_STATE_DIR="$STATE" "$TEST_SH" -c '. "$PROJECT_ROOT/scripts/common.sh" >/dev/null 2>&1; scgkeg_egress_filter_count_for_ip wlan1 100 2001:0db8:0000:0000:0000:0000:0000:0005/128 ipv6' _)
assert_eq "$cntf" '1' "egress_filter_count_for_ip counts one node per address in a pretty listing"
rm -f "$TC_STATE/tc-ip6-pretty"
# Compressed pretty form: what real modern iproute2 prints for an ip6
# match (`2001:db8::5/128`). Verification must expand the printed token,
# not just the expected value, or every address reads as uncovered.
: > "$TC_STATE/tc-ip6-compressed"
out=$(run_script qos_engine.sh apply-device 192.168.43.5 256 wlan1)
assert_contains "$out" 'full' "compressed listing: applying a device limit still reports full coverage"
has6=$(SCGKEG_STATE_DIR="$STATE" "$TEST_SH" -c '. "$PROJECT_ROOT/scripts/common.sh" >/dev/null 2>&1; if scgkeg_ingress_has_ip6 wlan1 10 2001:0db8:0000:0000:0000:0000:0000:0005; then echo yes; else echo no; fi' _)
assert_eq "$has6" 'yes' "ingress_has_ip6 reads a compressed pretty listing"
cnt6=$(SCGKEG_STATE_DIR="$STATE" "$TEST_SH" -c '. "$PROJECT_ROOT/scripts/common.sh" >/dev/null 2>&1; scgkeg_ingress_police_count_for_ip wlan1 10 2001:0db8:0000:0000:0000:0000:0000:0005/128 ipv6' _)
assert_eq "$cnt6" '1' "ingress_police_count_for_ip reads a compressed pretty listing"
hasf=$(SCGKEG_STATE_DIR="$STATE" "$TEST_SH" -c '. "$PROJECT_ROOT/scripts/common.sh" >/dev/null 2>&1; if scgkeg_filter_has_ip wlan1 1: 2001:0db8:0000:0000:0000:0000:0000:0005 1:100 ipv6; then echo yes; else echo no; fi' _)
assert_eq "$hasf" 'yes' "filter_has_ip reads a compressed pretty listing"
cntf=$(SCGKEG_STATE_DIR="$STATE" "$TEST_SH" -c '. "$PROJECT_ROOT/scripts/common.sh" >/dev/null 2>&1; scgkeg_egress_filter_count_for_ip wlan1 100 2001:0db8:0000:0000:0000:0000:0000:0005/128 ipv6' _)
assert_eq "$cntf" '1' "egress_filter_count_for_ip reads a compressed pretty listing"
rm -f "$TC_STATE/tc-ip6-compressed"
# Duplicate detection: two identical IPv6 nodes for one address (the
# kernel's append behaviour) must be reported, not silently counted once.
dup=$(grep 'match ip6 src 2001:0db8:0000:0000:0000:0000:0000:0005' "$TC_STATE/ingressfilters.wlan1")
printf '%s\n' "$dup" >> "$TC_STATE/ingressfilters.wlan1"
dup=$(grep 'match ip6 dst 2001:0db8:0000:0000:0000:0000:0000:0005' "$TC_STATE/filters.wlan1")
printf '%s\n' "$dup" >> "$TC_STATE/filters.wlan1"
dups=$(SCGKEG_STATE_DIR="$STATE" "$TEST_SH" -c '. "$PROJECT_ROOT/scripts/common.sh" >/dev/null 2>&1; scgkeg_ingress_duplicates wlan1 ipv6' _)
assert_contains "$dups" '10' "ingress_duplicates reports the duplicated IPv6 node at prio 10"
assert_contains "$dups" '2' "ingress_duplicates counts two nodes at prio 10"
dups=$(SCGKEG_STATE_DIR="$STATE" "$TEST_SH" -c '. "$PROJECT_ROOT/scripts/common.sh" >/dev/null 2>&1; scgkeg_egress_duplicates wlan1 ipv6' _)
assert_contains "$dups" '100' "egress_duplicates reports the duplicated IPv6 node at minor 100"
assert_contains "$dups" '2' "egress_duplicates counts two nodes at minor 100"

# --------------------------------------------------------------------------
# (f) Address-set following: rotate the temporary address, reconcile.
# --------------------------------------------------------------------------
sed -i '/2001:db8:0:1::9/d' "$FIXTURE/neigh.wlan1"
printf '2001:db8::77 dev wlan1 lladdr aa:bb:cc:dd:ee:01 REACHABLE\n' >> "$FIXTURE/neigh.wlan1"
# Restore the download policy to 128 (the upload policy stays 256): section
# (j) above re-applied the device at 256, so without this the reconcile
# would record the new address at 256 and the 128 expectations below (which
# prove the download record carries the *download* rate, distinct from the
# 256 upload rate) would fail. This is a test-sequencing fix only; the
# engine was recording the then-current rate correctly.
run_script qos_engine.sh apply-device 192.168.43.5 128 wlan1 >/dev/null 2>&1
run_script hotspot.sh reconcile >/dev/null 2>&1
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_contains "$(cat "$TC_STATE/filters.wlan1")" 'match ip6 dst 2001:0db8:0000:0000:0000:0000:0000:0077/128 flowid 1:100' "reconcile installs a filter for the new address"
assert_not_contains "$(cat "$TC_STATE/filters.wlan1")" '2001:0db8:0000:0001:0000:0000:0000:0009' "reconcile removes the filter for the rotated-away address"
assert_contains "$(cat "$TC_STATE/filters.wlan1")" 'match c0a82b05/ffffffff flowid 1:100' "reconcile leaves the IPv4 filter untouched"
assert_contains "$(cat "$STATE/data/qos.devices.v6")" '2001:0db8:0000:0000:0000:0000:0000:0077|128|1:100|wlan1|aa:bb:cc:dd:ee:01' "the new address is recorded at the current rate"
assert_not_contains "$(cat "$STATE/data/qos.devices.v6")" '2001:0db8:0000:0001:0000:0000:0000:0009' "the rotated-away address is no longer recorded"
assert_contains "$(cat "$TC_STATE/ingressfilters.wlan1")" 'match ip6 src 2001:0db8:0000:0000:0000:0000:0000:0077/128 police rate 256Kbit' "reconcile follows the address set on upload too"
assert_not_contains "$(cat "$TC_STATE/ingressfilters.wlan1")" '2001:0db8:0000:0001:0000:0000:0000:0009' "the stale upload node for the rotated-away address is gone"

# (k) device_manager: the address set is recorded per MAC, and a v6-only
# lookup finds the same policy as the v4 lookup.
run_script device_manager.sh refresh >/dev/null 2>&1
assert_contains "$(cat "$STATE/data/devices.v6")" 'aa:bb:cc:dd:ee:01|2001:0db8:0000:0000:0000:0000:0000:0005' "devices.v6 records the stable address for the MAC"
assert_contains "$(cat "$STATE/data/devices.v6")" 'aa:bb:cc:dd:ee:01|2001:0db8:0000:0000:0000:0000:0000:0077' "devices.v6 records the new address for the MAC"
assert_not_contains "$(cat "$STATE/data/devices.v6")" 'fd00::6' "devices.v6 never records a ULA address"
pol=$(SCGKEG_STATE_DIR="$STATE" "$TEST_SH" -c '. "$PROJECT_ROOT/scripts/device_manager.sh" >/dev/null 2>&1; policy_for "2001:db8::5"' _ refresh)
assert_eq "$pol" '128kps' "a v6-only policy lookup finds the same policy as the v4 lookup"

# --------------------------------------------------------------------------
# (g) Strict Dual-Stack Enforcement: a forced IPv6 install failure makes
# the device partially limited, never a bare "Applied" success.
# --------------------------------------------------------------------------
printf 'strict_dual_stack=1\n' > "$STATE/config/settings.conf"
: > "$TC_STATE/fail-ipv6"
out=$(run_script qos_engine.sh apply-device 192.168.43.5 256 wlan1)
assert_contains "$out" 'PARTIAL' "a failed IPv6 install is reported as partial, not as a bare success"
assert_not_contains "$out" 'fully limited' "no fully-limited claim is printed for a partially limited device"
st=$(run_script qos_engine.sh status)
assert_contains "$st" 'PARTIAL' "status reports the device partially limited under Strict"
assert_contains "$st" 'Strict: not fully limited' "status names Strict mode in the partial report"
rm -f "$TC_STATE/fail-ipv6"

# (h) Doctor + capability, three distinct states: with Strict on, the
# partial device fails the doctor; with Strict off the same state warns.
doc=$(run_script doctor.sh 2>&1); rc=$?
assert_contains "$doc" 'FAIL ipv6-unshaped' "Strict mode promotes unshaped IPv6 to a failure"
assert_eq "$rc" '1' "the doctor exits non-zero under Strict with a partially limited device"
printf 'strict_dual_stack=0\n' > "$STATE/config/settings.conf"
doc=$(run_script doctor.sh 2>&1); rc=$?
assert_contains "$doc" 'ipv6-unshaped' "with Strict off the same state is a warning"
assert_eq "$rc" '0' "a warning alone does not fail the doctor"
run_script qos_engine.sh apply-device 192.168.43.5 128 wlan1 >/dev/null 2>&1
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" 'ipv6-shaped' "once every address is covered again the doctor reports shaped"
assert_not_contains "$doc" 'ipv6-unshaped' "and stops warning"

# Proof output names the IPv6 state instead of letting a holding download
# verdict imply both protocols are shaped.
proof_out=$(run_script proof.sh 5 2>/dev/null)
assert_contains "$proof_out" 'protocol ipv6' "proof lists the installed IPv6 download filters"

# (g2) The reason an IPv6 upload catch-all could not be installed is kept:
# tc's stderr is in the log line and in data/qos.upload-ipv6.error (it
# survives clear_error), and a later successful install removes it.
UPV6="$STATE/data/qos.upload-ipv6.error"
rm -f "$UPV6"
: > "$TC_STATE/fail-ipv6"
run_script qos_engine.sh apply-global-up 512 wlan1 >/dev/null 2>&1
assert_contains "$(cat "$SCGKEG_LOG_FILE" 2>/dev/null)" 'IPv4-only (tc: ' "the IPv6 upload warning carries tc's error"
assert_contains "$(cat "$SCGKEG_LOG_FILE" 2>/dev/null)" 'Invalid argument' "the warning names the kernel's reason"
assert_contains "$(cat "$UPV6" 2>/dev/null)" 'tc_error=' "the failure reason is written to the data file"
assert_contains "$(cat "$UPV6" 2>/dev/null)" 'rate_kbps=512' "the data file records the rate"
assert_contains "$(cat "$UPV6" 2>/dev/null)" 'ingress_filters_at_failure:' "the data file carries the ingress filter list"
assert_eq "$([ -f "$STATE/data/qos.error" ] && echo present || echo absent)" "absent" "the apply still succeeds and clears qos.error"
rm -f "$TC_STATE/fail-ipv6"
run_script qos_engine.sh apply-global-up 512 wlan1 >/dev/null 2>&1
assert_eq "$([ -f "$UPV6" ] && echo present || echo absent)" "absent" "a successful IPv6 install removes the failure record"

# (g3) The upload health check notices an IPv6-only gap and retries just the
# IPv6 node. Before this, ingress_global_matches was IPv4-only, so an apply
# that left only the IPv4 catch-all read as healthy forever.
UPRUN="$STATE/run/up-ipv6.tried"
# Only the pref 999 catch-all nodes: earlier cases leave per-device nodes.
v6nodes() { grep 'protocol ipv6' "$TC_STATE/ingressfilters.wlan1" 2>/dev/null | grep -c '999' || true; }
v4nodes() { grep 'protocol ip ' "$TC_STATE/ingressfilters.wlan1" 2>/dev/null | grep -c '999' || true; }
rm -f "$UPV6" "$UPRUN"
: > "$TC_STATE/fail-ipv6"
run_script qos_engine.sh apply-global-up 512 wlan1 >/dev/null 2>&1
assert_eq "$(v6nodes)" "0" "g3: the forced failure leaves an IPv4-only upload cap"
assert_contains "$(cat "$STATE/data/global.up.conf")" 'IPV6=partial-ipv6' "g3: the policy file records the IPv6 state"
v4_before=$(v4nodes)
rm -f "$TC_STATE/fail-ipv6"
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_eq "$(v6nodes)" "1" "g3: the first reconcile after a failed apply retries and installs the IPv6 node"
assert_eq "$(v4nodes)" "$v4_before" "g3: the IPv4 node is untouched by the IPv6 retry"
assert_eq "$([ -f "$UPRUN" ] && echo present || echo absent)" "absent" "g3: a retry that worked clears the attempt marker"
assert_eq "$(v4nodes)" "$v4_before" "g3: the IPv4 node is untouched by the IPv6 retry"
assert_contains "$(cat "$STATE/data/global.up.conf")" 'IPV6=full' "g3: the policy file records the repaired state"
assert_contains "$(cat "$SCGKEG_LOG_FILE" 2>/dev/null)" 'upload IPv6 catch-all restored' "g3: the repair is logged"
# The gap is a lost limit, not silence: the bundle can show lost then
# restored for IPv6 the way it already did for IPv4.
assert_contains "$(cat "$STATE/data/qos.events" 2>/dev/null)" 'upload-ipv6|upload-ipv6-lost|iface=wlan1 rate=512kps|restored' "g3: the IPv6 gap is recorded and cleared when the node is back"

# (g4) A second loss in the same boot gets its own retry. The marker exists
# to stop a FAILING retry from running every tick; a guard that also blocked
# the retry after a successful repair would make the recovery one-shot.
ev_before=$(grep -c 'upload-ipv6|upload-ipv6-lost|iface=wlan1 rate=512kps' "$STATE/data/qos.events" 2>/dev/null || true)
grep -v 'protocol ipv6.*999' "$TC_STATE/ingressfilters.wlan1" > "$TC_STATE/f.new" 2>/dev/null; mv "$TC_STATE/f.new" "$TC_STATE/ingressfilters.wlan1"
assert_eq "$(v6nodes)" "0" "g4: the IPv6 node is gone again in the same boot"
: > "$SCGKEG_LOG_FILE"
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_eq "$(v6nodes)" "1" "g4: a second loss is repaired without a reboot"
assert_contains "$(cat "$SCGKEG_LOG_FILE" 2>/dev/null)" 'upload IPv6 catch-all restored' "g4: the second repair is logged"
assert_eq "$([ -f "$UPRUN" ] && echo present || echo absent)" "absent" "g4: and the marker is cleared again"
assert_eq "$(( $(grep -c 'upload-ipv6|upload-ipv6-lost|iface=wlan1 rate=512kps' "$STATE/data/qos.events" 2>/dev/null || true) - ev_before ))" "1" "g4: the second loss is recorded as its own event"
# A retry that fails is logged once per signature, not on every tick.
rm -f "$TC_STATE/ingressfilters.wlan1" "$UPRUN"
run_script qos_engine.sh apply-global-up 512 wlan1 >/dev/null 2>&1
grep -v 'protocol ipv6.*999' "$TC_STATE/ingressfilters.wlan1" > "$TC_STATE/f.new" 2>/dev/null; mv "$TC_STATE/f.new" "$TC_STATE/ingressfilters.wlan1"
rm -f "$UPRUN"; : > "$TC_STATE/fail-ipv6"; : > "$SCGKEG_LOG_FILE"
run_script qos_engine.sh reconcile >/dev/null 2>&1
run_script qos_engine.sh reconcile >/dev/null 2>&1
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_eq "$(grep -c 'IPv6 upload catch-all retry failed' "$SCGKEG_LOG_FILE")" "1" "g3: a failing retry is logged once, not every tick"
assert_contains "$(cat "$UPV6" 2>/dev/null)" 'Invalid argument' "g3: the failed retry keeps tc's reason"
rm -f "$TC_STATE/fail-ipv6"
# A device without IPv6 support is not retried at all.
rm -f "$UPRUN"; : > "$SCGKEG_LOG_FILE"
SCGKEG_TC_IPV6_OVERRIDE=0 run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_not_contains "$(cat "$SCGKEG_LOG_FILE" 2>/dev/null)" 'IPv6 upload catch-all' "g3: capability 0 means no retry and no noise"


# --- A probe that answers nothing is not "nothing to see" -------------------
# rc=2 (unknown: the probe did not answer) fell through to the same OK line
# rc=1 used to print, so an unprobed kernel read as a report with no IPv6
# clients. Kept last and wrapped so the capability answer cannot leak.
reset_env
doc=$(env SCGKEG_TC_IPV6_OVERRIDE= SCGKEG_TC_IPV6=unknown "$TEST_SH" "$PROJECT_ROOT/scripts/doctor.sh" 2>&1 || true)
assert_not_contains "$doc" 'no client with a global IPv6 address seen' "an unprobed kernel is not reported as having no IPv6 client"
assert_contains "$doc" 'ipv6-unknown' "an unprobed kernel is reported as unknown coverage, not as an OK"

finish
