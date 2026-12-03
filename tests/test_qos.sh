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

finish
