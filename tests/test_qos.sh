#!/bin/sh
# QoS engine: hierarchy, ownership, idempotency, refusal paths.
set -u
. "$(dirname "$0")/lib.sh"
write_fixtures

# Count only mutating tc calls: reads are fine, writes are what churn the qdisc.
calls() { grep -cE ' (replace|add|del) ' "$TC_STATE/calls" 2>/dev/null || printf 0; }

caps=$(run_script qos_engine.sh capabilities)
assert_contains "$caps" "tc_htb=1" "iproute2 tc reports htb support"

out=$(run_script qos_engine.sh apply-global 512 wlan1 2>&1) && pass "apply-global succeeded" || fail "apply-global failed: $out"
assert_contains "$(cat "$TC_STATE/qdisc.wlan1")" "htb" "root qdisc is htb"
assert_contains "$(cat "$TC_STATE/classes.wlan1")" "1:10" "global class created"
assert_contains "$(cat "$TC_STATE/classes.wlan1")" "512Kbit" "global class carries the rate"
assert_contains "$(cat "$STATE/data/qos.owner")" "kind=htb" "ownership recorded"
assert_eq "$(sed -n 's/^LIMIT_KPS=//p' "$STATE/data/global.conf")" "512" "policy saved"

before=$(calls)
run_script qos_engine.sh reconcile >/dev/null 2>&1
after=$(calls)
assert_eq "$after" "$before" "reconcile does not touch tc when state matches"

run_script qos_engine.sh apply-global 1024 wlan1 >/dev/null 2>&1
assert_contains "$(cat "$TC_STATE/classes.wlan1")" "1024Kbit" "rate change applied"
assert_eq "$(sed -n 's/^LIMIT_KPS=//p' "$STATE/data/global.conf")" "1024" "policy updated"

printf 'qdisc netem 8001: root refcnt 2 limit 1000 delay 100ms\n' > "$TC_STATE/qdisc.wlan1"
rm -f "$STATE/data/qos.owner"
out=$(run_script qos_engine.sh apply-global 512 wlan1 2>&1) && fail "foreign netem qdisc was replaced" || pass "foreign qdisc refused"
assert_contains "$out" "foreign" "refusal names the reason"
assert_contains "$(cat "$TC_STATE/qdisc.wlan1")" "netem" "foreign qdisc left untouched"

rm -f "$TC_STATE/qdisc.wlan1"
out=$(run_script qos_engine.sh apply-global 512 wlan1 2>&1) && pass "default fq_codel root accepted" || fail "default fq_codel root refused: $out"

run_script qos_engine.sh apply-device 192.168.43.5 256 wlan1 >/dev/null 2>&1 && pass "device policy applied" || fail "device policy failed"
run_script qos_engine.sh apply-device 192.168.43.6 128 wlan1 >/dev/null 2>&1 && pass "second device policy applied" || fail "second device policy failed"
classes=$(cat "$TC_STATE/classes.wlan1")
assert_contains "$classes" "1:100" "first device class"
assert_contains "$classes" "1:101" "second device class is distinct"
filters=$(cat "$TC_STATE/filters.wlan1")
assert_contains "$filters" "192.168.43.5/32" "filter for first device"
assert_contains "$filters" "192.168.43.6/32" "filter for second device"
assert_eq "$(wc -l < "$STATE/data/qos.devices" | tr -d ' ')" "2" "both device records saved"

run_script qos_engine.sh remove-device 192.168.43.5 >/dev/null 2>&1 && pass "remove-device returns success" || fail "remove-device reported failure on success"
assert_eq "$(wc -l < "$STATE/data/qos.devices" | tr -d ' ')" "1" "record removed"
assert_not_contains "$(cat "$TC_STATE/filters.wlan1")" "192.168.43.5/32" "filter removed"

run_script qos_engine.sh clear-global >/dev/null 2>&1
rm -f "$TC_STATE/qdisc.wlan1" "$STATE/data/qos.devices"
out=$(run_script qos_engine.sh apply-device 192.168.43.5 256 wlan1 2>&1) && fail "device shaping applied without a hierarchy" || pass "device shaping refused without a hierarchy"
assert_contains "$out" "global limit" "refusal explains the requirement"

out=$(SCGKEG_TC_HTB_OVERRIDE=0 "$TEST_SH" "$PROJECT_ROOT/scripts/qos_engine.sh" apply-global 512 wlan1 2>&1) \
    && pass "tbf fallback applied" || fail "tbf fallback failed: $out"
assert_contains "$(cat "$TC_STATE/qdisc.wlan1")" "tbf" "tbf root installed when htb is unavailable"
out=$(SCGKEG_TC_HTB_OVERRIDE=0 "$TEST_SH" "$PROJECT_ROOT/scripts/qos_engine.sh" apply-device 192.168.43.5 256 wlan1 2>&1) \
    && fail "device shaping claimed success on busybox tc" || pass "busybox tc refuses device shaping"
assert_contains "$out" "iproute2" "refusal names the missing capability"

run_script qos_engine.sh apply-global not-a-rate wlan1 >/dev/null 2>&1 && fail "invalid rate accepted" || pass "invalid rate refused"
run_script qos_engine.sh apply-device 300.1.1.1 256 wlan1 >/dev/null 2>&1 && fail "invalid IP accepted" || pass "invalid IP refused"

run_script qos_engine.sh clear-global >/dev/null 2>&1
[ -f "$STATE/data/qos.owner" ] && fail "ownership record survived clear" || pass "ownership record removed"
[ -f "$STATE/data/global.conf" ] && fail "policy survived clear" || pass "policy removed"

# --- upload (ingress) policing -------------------------------------------
rm -f "$TC_STATE/qdisc.wlan1" "$TC_STATE/ingress.wlan1" "$TC_STATE/ingressfilters.wlan1" \
      "$STATE/data/qos.owner" "$STATE/data/global.conf"
out=$(run_script qos_engine.sh apply-global-up 512 wlan1 2>&1) && pass "global upload limit applied" || fail "global upload limit failed: $out"
assert_contains "$(cat "$TC_STATE/ingress.wlan1" 2>/dev/null)" "ingress" "ingress qdisc installed"
up=$(cat "$TC_STATE/ingressfilters.wlan1" 2>/dev/null)
assert_contains "$up" "police rate 512Kbit" "catch-all police filter carries the rate"
assert_contains "$up" "pref 999" "catch-all filter runs after per-device slots"
assert_contains "$(cat "$STATE/data/qos.owner.up")" "kind=ingress" "upload ownership recorded"
assert_eq "$(sed -n 's/^LIMIT_KPS=//p' "$STATE/data/global.up.conf")" "512" "upload policy saved"

run_script qos_engine.sh apply-device-up 192.168.43.5 128 wlan1 >/dev/null 2>&1 && pass "device upload limit applied" || fail "device upload limit failed"
up=$(cat "$TC_STATE/ingressfilters.wlan1")
assert_contains "$up" "match ip src 192.168.43.5/32" "device upload filter matches the source address"
assert_contains "$up" "pref 10" "first upload slot is 10"
run_script qos_engine.sh apply-device-up 192.168.43.6 64 wlan1 >/dev/null 2>&1
assert_contains "$(cat "$TC_STATE/ingressfilters.wlan1")" "pref 11" "second upload slot is distinct"
assert_eq "$(wc -l < "$STATE/data/qos.devices.up" | tr -d ' ')" "2" "both upload records saved"

before=$(calls)
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_eq "$(calls)" "$before" "reconcile leaves a matching upload policy alone"

run_script qos_engine.sh remove-device-up 192.168.43.5 >/dev/null 2>&1 && pass "remove-device-up succeeds" || fail "remove-device-up reported failure on success"
assert_not_contains "$(cat "$TC_STATE/ingressfilters.wlan1")" "192.168.43.5" "device upload filter removed"
assert_eq "$(wc -l < "$STATE/data/qos.devices.up" | tr -d ' ')" "1" "upload record removed"

out=$(SCGKEG_TC_HTB_OVERRIDE=0 "$TEST_SH" "$PROJECT_ROOT/scripts/qos_engine.sh" apply-global-up 512 wlan1 2>&1) \
    && fail "upload limit claimed success on busybox tc" || pass "busybox tc refuses upload limits"
assert_contains "$out" "iproute2" "upload refusal names the missing capability"

run_script qos_engine.sh apply-global-up not-a-rate wlan1 >/dev/null 2>&1 && fail "invalid upload rate accepted" || pass "invalid upload rate refused"

run_script qos_engine.sh cleanup >/dev/null 2>&1
[ -f "$TC_STATE/ingress.wlan1" ] && fail "ingress qdisc survived cleanup" || pass "ingress qdisc removed by cleanup"
[ -f "$STATE/data/qos.owner.up" ] && fail "upload ownership survived cleanup" || pass "upload ownership removed"

# Android's multiqueue root cannot be replaced in place: the engine must clear
# it first, then verify the htb root is really there.
rm -f "$STATE/data/qos.owner" "$TC_STATE/calls"
printf 'qdisc mq 0: root\n' > "$TC_STATE/qdisc.wlan1"
out=$(run_script qos_engine.sh apply-global 256 wlan1 2>&1) && pass "mq root replaced" || fail "mq root not replaced: $out"
assert_contains "$(cat "$TC_STATE/qdisc.wlan1")" "htb" "root qdisc is htb after mq"
grep -q 'qdisc del dev wlan1 root' "$TC_STATE/calls" && pass "mq root cleared before installing htb" || fail "mq root not cleared first"

printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan1"
rm -f "$TC_STATE/calls"
out=$(run_script qos_engine.sh apply-global-up 128 wlan1 2>&1) && pass "upload limit works on clsact" || fail "upload limit failed on clsact: $out"
grep -q 'qdisc add dev wlan1 handle ffff: ingress' "$TC_STATE/calls" \
    && fail "added an ingress qdisc next to clsact" \
    || pass "no ingress qdisc added next to clsact"
assert_contains "$(cat "$TC_STATE/ingressfilters.wlan1")" "police rate 128Kbit" "police filter installed on the clsact hook"

rm -f "$TC_STATE/calls"
run_script qos_engine.sh clear-global-up >/dev/null 2>&1
grep -q 'qdisc del dev wlan1 ingress' "$TC_STATE/calls" \
    && fail "clear-global-up deleted Android's clsact" \
    || pass "clear-global-up leaves clsact in place"

# tc stderr must not land in a world-readable file.
if command -v stat >/dev/null 2>&1; then
    printf 'qdisc netem 8001: root\n' > "$TC_STATE/qdisc.wlan1"
    rm -f "$STATE/data/qos.owner" "$STATE/data/qos.error"
    run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1
    assert_eq "$(stat -c %a "$STATE/data/qos.error" 2>/dev/null)" "600" "qos.error is root-only"
    rm -f "$TC_STATE/qdisc.wlan1"
fi

# The tbf fallback (BusyBox tc) hits the same exclusive root.
printf 'qdisc mq 0: root\n' > "$TC_STATE/qdisc.wlan1"
rm -f "$STATE/data/qos.owner" "$TC_STATE/calls"
out=$(SCGKEG_TC_HTB_OVERRIDE=0; export SCGKEG_TC_HTB_OVERRIDE; run_script qos_engine.sh apply-global 384 wlan1 2>&1) && pass "tbf root installed over mq" || fail "tbf over mq failed: $out"
assert_contains "$(cat "$TC_STATE/qdisc.wlan1")" "tbf" "tbf root replaced mq"
rm -f "$TC_STATE/qdisc.wlan1"

caps=$(PATH="$BIN:$PATH" SCGKEG_IP=ip "$TEST_SH" "$PROJECT_ROOT/scripts/qos_engine.sh" capabilities 2>&1)
assert_contains "$caps" "ip_available=1" "a bare command name counts as available"
assert_contains "$caps" "ip_command=ip" "capabilities reports which ip it uses"

finish
