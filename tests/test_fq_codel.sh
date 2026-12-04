#!/bin/sh
# V2-D: fq_codel leaf qdiscs under HTB classes (default + every device
# class), capability-gated. The old module attached fq_codel only to the
# default class; this module attaches one per class, verifies it by
# read-back, and degrades cleanly (plain HTB, no leaf, apply still
# succeeds) on a kernel without fq_codel.
set -u
. "$(dirname "$0")/lib.sh"
write_fixtures

# One leaf line for the class, from the mock's own `qdisc show` output:
# the read-back the engine itself relies on, not the state file.
leaf_lines() { "$BIN/tc" qdisc show dev wlan1 2>/dev/null | grep -c "qdisc fq_codel $1 parent $2 " || true; }
leaf_total() { "$BIN/tc" qdisc show dev wlan1 2>/dev/null | grep -c 'qdisc fq_codel .* parent 1:' || true; }

reset_state() {
    rm -rf "$TC_STATE" "$STATE/data/qos.owner" "$STATE/data/global.conf" \
        "$STATE/data/qos.devices" "$STATE/data/qos.fq_codel" \
        "$STATE/data/qos.owner.up" "$STATE/data/global.up.conf" "$STATE/data/qos.devices.up"
    mkdir -p "$TC_STATE"
}

caps=$(run_script qos_engine.sh capabilities)
assert_contains "$caps" "tc_fq_codel=unknown" "capabilities says unknown before any leaf install"

out=$(run_script qos_engine.sh apply-global 512 wlan1 2>&1) && pass "apply-global succeeded" || fail "apply-global failed: $out"
assert_eq "$(leaf_lines 10: 1:10)" "1" "a leaf sits under the default class 1:10"
assert_contains "$("$BIN/tc" qdisc show dev wlan1)" "qdisc fq_codel 10: parent 1:10" "the leaf reads back from qdisc show"
assert_eq "$(sed -n 's/^supported=//p' "$STATE/data/qos.fq_codel")" "1" "the capability is recorded as supported"
caps=$(run_script qos_engine.sh capabilities)
assert_contains "$caps" "tc_fq_codel=1" "capabilities reports fq_codel support after a successful install"

run_script qos_engine.sh apply-device 192.168.43.5 256 wlan1 >/dev/null 2>&1 && pass "first device policy applied" || fail "first device policy failed"
run_script qos_engine.sh apply-device 192.168.43.6 128 wlan1 >/dev/null 2>&1 && pass "second device policy applied" || fail "second device policy failed"
assert_eq "$(leaf_lines 100: 1:100)" "1" "a leaf sits under the first device class"
assert_eq "$(leaf_lines 101: 1:101)" "1" "a leaf sits under the second device class"
assert_eq "$(leaf_total)" "3" "default plus two device leaves installed"

# --- Repeated Apply: exactly one node per class, latest rate wins -------
i=1; ok10=1
while [ "$i" -le 10 ]; do
    run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1 || ok10=0
    i=$((i + 1))
done
[ "$ok10" = "1" ] && pass "ten global applies succeed" || fail "a repeated global apply failed"
assert_eq "$(leaf_lines 10: 1:10)" "1" "ten global applies leave exactly one leaf under 1:10"
assert_eq "$(leaf_total)" "3" "ten global applies add no leaves under device classes"

i=1; ok10=1
while [ "$i" -le 10 ]; do
    run_script qos_engine.sh apply-device 192.168.43.5 256 wlan1 >/dev/null 2>&1 || ok10=0
    i=$((i + 1))
done
[ "$ok10" = "1" ] && pass "ten device applies succeed" || fail "a repeated device apply failed"
assert_eq "$(leaf_lines 100: 1:100)" "1" "ten device applies leave exactly one leaf under 1:100"
run_script qos_engine.sh apply-device 192.168.43.5 128 wlan1 >/dev/null 2>&1 && pass "device limit changed" || fail "changing a device limit failed"
assert_eq "$(leaf_lines 100: 1:100)" "1" "a rate change still leaves exactly one leaf"
assert_contains "$(cat "$TC_STATE/classes.wlan1")" "128Kbit" "the device class carries the newest rate"

# A 1 kbit/s soft-block class gets a leaf like any other: HTB still
# enforces the rate, the leaf only manages the queue inside it.
run_script qos_engine.sh apply-device 192.168.43.9 1 wlan1 >/dev/null 2>&1 && pass "soft-block device applied" || fail "soft-block device failed"
assert_contains "$(cat "$TC_STATE/classes.wlan1")" "class htb 1:102 parent 1:1 rate 1Kbit" "the soft-block class still rate-limits at 1 kbit/s"
assert_eq "$(leaf_lines 102: 1:102)" "1" "the soft-block class carries a leaf"

# --- reconcile restores a missing leaf without rebuilding the tree ------
rm -f "$TC_STATE/leaves.wlan1"
assert_eq "$(leaf_total)" "0" "the leaves are gone (simulated driver reset)"
before=$(grep -c 'qdisc replace dev wlan1 root' "$TC_STATE/calls" 2>/dev/null || true)
run_script qos_engine.sh reconcile >/dev/null 2>&1 && pass "reconcile runs" || fail "reconcile failed"
assert_eq "$(leaf_total)" "4" "reconcile restores the default and all three device leaves"
after=$(grep -c 'qdisc replace dev wlan1 root' "$TC_STATE/calls" 2>/dev/null || true)
assert_eq "$after" "$before" "reconcile did not rebuild the root to restore the leaves"

# Removing a device takes its leaf with it; the other leaves stay.
run_script qos_engine.sh remove-device 192.168.43.5 >/dev/null 2>&1 && pass "remove-device succeeds" || fail "remove-device failed"
assert_eq "$(leaf_lines 100: 1:100)" "0" "the removed device's leaf is gone"
assert_eq "$(leaf_lines 10: 1:10)" "1" "the default leaf survives a device removal"
assert_eq "$(leaf_lines 101: 1:101)" "1" "the other device's leaf survives a device removal"

st=$(run_script qos_engine.sh status 2>&1)
assert_contains "$st" "Leaf qdiscs: 3 fq_codel leaf(s) under HTB classes" "status reports the leaf count"
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "fq-codel: 3 fq_codel leaf(s) under HTB classes" "doctor reports the installed leaves"

# --- fallback: capability forced off -------------------------------------
# The kernel is declared fq_codel-less. Every apply still succeeds, the
# classes still shape, and no leaf install is ever attempted.
reset_state
out=$(SCGKEG_FQ_CODEL_OVERRIDE=0 "$TEST_SH" "$PROJECT_ROOT/scripts/qos_engine.sh" apply-global 256 wlan1 2>&1) \
    && pass "global apply succeeds without fq_codel" || fail "global apply failed without fq_codel: $out"
assert_eq "$(leaf_total)" "0" "no leaf is installed when fq_codel is forced off"
assert_eq "$(grep -c 'fq_codel' "$TC_STATE/calls" 2>/dev/null || true)" "0" "no leaf install is attempted when fq_codel is forced off"
out=$(SCGKEG_FQ_CODEL_OVERRIDE=0 "$TEST_SH" "$PROJECT_ROOT/scripts/qos_engine.sh" apply-device 192.168.43.5 128 wlan1 2>&1) \
    && pass "device apply succeeds without fq_codel" || fail "device apply failed without fq_codel: $out"
assert_contains "$(cat "$TC_STATE/classes.wlan1")" "128Kbit" "the device class still carries its rate without a leaf"
caps=$(SCGKEG_FQ_CODEL_OVERRIDE=0 "$TEST_SH" "$PROJECT_ROOT/scripts/qos_engine.sh" capabilities 2>&1)
assert_contains "$caps" "tc_fq_codel=0" "capabilities reports fq_codel as unsupported when forced off"
st=$(SCGKEG_FQ_CODEL_OVERRIDE=0 "$TEST_SH" "$PROJECT_ROOT/scripts/qos_engine.sh" status 2>&1)
assert_contains "$st" "Leaf qdiscs: none (fq_codel is not supported by this kernel" "status says the kernel lacks fq_codel"

# --- fallback: the kernel rejects the leaf install -----------------------
# Same outcome, reached the other way: the install is attempted, the
# kernel refuses it, the apply still succeeds, the refusal is recorded,
# and a second apply does not retry the doomed install.
reset_state
: > "$TC_STATE/no-fq-codel"
out=$(run_script qos_engine.sh apply-global 512 wlan1 2>&1) && pass "global apply succeeds when the leaf install fails" || fail "global apply failed when the leaf install failed: $out"
assert_eq "$(leaf_total)" "0" "no leaf is installed when the kernel rejects fq_codel"
assert_eq "$(sed -n 's/^supported=//p' "$STATE/data/qos.fq_codel")" "0" "the failed install is recorded as unsupported"
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1 && pass "second global apply succeeds" || fail "second global apply failed"
assert_eq "$(grep -c 'fq_codel' "$TC_STATE/calls" 2>/dev/null || true)" "1" "the second apply does not retry the refused install"
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "WARN fq-codel: fq_codel is not supported by this kernel" "doctor warns that the kernel lacks fq_codel"
st=$(run_script qos_engine.sh status 2>&1)
assert_contains "$st" "Leaf qdiscs: none (fq_codel is not supported by this kernel" "status says the kernel lacks fq_codel"

# --- a stale negative is re-probed ---------------------------------------
# The kernel gains fq_codel (the flag file is gone) while the record still
# says unsupported from a day ago: the next apply probes again, installs
# the leaf, and flips the record.
printf 'supported=0\nts=1\n' > "$STATE/data/qos.fq_codel"
rm -f "$TC_STATE/no-fq-codel"
out=$(run_script qos_engine.sh apply-global 512 wlan1 2>&1) && pass "apply succeeds after the kernel gains fq_codel" || fail "apply failed after the kernel gained fq_codel: $out"
assert_eq "$(leaf_lines 10: 1:10)" "1" "the stale negative is re-probed and the leaf installs"
assert_eq "$(sed -n 's/^supported=//p' "$STATE/data/qos.fq_codel")" "1" "the record flips to supported"

finish
