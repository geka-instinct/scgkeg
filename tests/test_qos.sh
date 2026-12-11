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
assert_contains "$filters" "c0a82b05/ffffffff" "filter for first device (hex, as tc prints it)"
assert_contains "$filters" "c0a82b06/ffffffff" "filter for second device (hex)"
assert_eq "$(wc -l < "$STATE/data/qos.devices" | tr -d ' ')" "2" "both device records saved"

run_script qos_engine.sh remove-device 192.168.43.5 >/dev/null 2>&1 && pass "remove-device returns success" || fail "remove-device reported failure on success"
assert_eq "$(wc -l < "$STATE/data/qos.devices" | tr -d ' ')" "1" "record removed"
assert_not_contains "$(cat "$TC_STATE/filters.wlan1")" "c0a82b05/ffffffff" "filter removed"

# Changing the limit of a device that already has one reuses its class.
run_script qos_engine.sh apply-device 192.168.43.6 64 wlan1 >/dev/null 2>&1 && pass "device limit changed" || fail "changing a device limit failed"
assert_not_contains "$(cat "$TC_STATE/classes.wlan1")" "1:1:" "re-applying a device limit builds a valid class id"
assert_contains "$(cat "$STATE/data/qos.devices")" "192.168.43.6|64|1:101|" "same class kept, new rate saved"

run_script qos_engine.sh clear-global >/dev/null 2>&1
rm -f "$TC_STATE/qdisc.wlan1" "$STATE/data/qos.devices"
out=$(run_script qos_engine.sh apply-device 192.168.43.5 256 wlan1 2>&1) && pass "a device limit works with no global limit" || fail "standalone device limit failed: $out"
assert_contains "$(cat "$TC_STATE/qdisc.wlan1")" "htb" "the htb tree was created on its own"
assert_contains "$(cat "$TC_STATE/classes.wlan1")" "100Mbit" "the ceiling is 100 Mbit/s: far above a tethered uplink, low enough that its quantum stays near one MTU"
assert_contains "$(cat "$TC_STATE/classes.wlan1")" "256Kbit" "the device class carries its limit"
assert_contains "$(cat "$TC_STATE/calls")" "r2q 8333" "the devices-only root r2q aims the quantum at one MTU"
assert_contains "$(cat "$TC_STATE/calls")" "quantum 1500" "every class carries an explicit quantum of one MTU"
assert_eq "$(sed -n 's/^MODE=//p' "$STATE/data/global.conf")" "devices-only" "the policy says per-device only, not a global limit"
st=$(run_script qos_engine.sh status 2>&1)
assert_contains "$st" "Saved policy: none (per-device limits only)" "status shows no global limit"
assert_contains "$st" "Mode: devices-only" "status mode matches the live tree"
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_contains "$(cat "$STATE/log/scgkeg.log" 2>/dev/null; cat "$SCGKEG_LOG_FILE" 2>/dev/null)" "per-device htb tree ready" "the tree creation is logged"

# A global limit later still works, and keeps the device class.
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1 && pass "global limit on top of per-device works" || fail "global limit after devices failed"
assert_contains "$(cat "$TC_STATE/classes.wlan1")" "512Kbit" "global rate installed"
assert_contains "$(cat "$TC_STATE/classes.wlan1")" "256Kbit" "device class survived"
assert_eq "$(sed -n 's/^MODE=//p' "$STATE/data/global.conf")" "global-htb" "mode switched to global-htb"
# Clearing the global limit keeps the device limit.
run_script qos_engine.sh clear-global >/dev/null 2>&1
assert_contains "$(cat "$TC_STATE/qdisc.wlan1" 2>/dev/null)" "htb" "the tree stays while a device limit exists"
assert_contains "$(cat "$TC_STATE/classes.wlan1")" "256Kbit" "device limit kept after clearing the global one"
assert_eq "$(sed -n 's/^MODE=//p' "$STATE/data/global.conf")" "devices-only" "back to per-device only"
# Removing the last device limit takes the tree down.
run_script qos_engine.sh remove-device 192.168.43.5 >/dev/null 2>&1
[ -f "$TC_STATE/qdisc.wlan1" ] && fail "the tree was left installed with no limits" || pass "removing the last device limit removes the tree"
[ -f "$STATE/data/qos.owner" ] && fail "ownership record left behind" || pass "ownership record removed with the tree"
# --- per-device download precedence (HTB total ceiling) -------------------
# A device limit above the global used to be silently capped at the
# global: every device class hangs off the total class (1:1), whose rate
# was the global rate, and HTB never lets a child exceed its parent's
# ceil. The total is now the global rate plus the sum of the device
# rates, so a device above the global applies in full. The mock reports
# the configured rate like real tc (the capping is invisible in `tc
# class show` — that is why the bug was silent), so the total is
# asserted from the 1:1 ceil and the effective rate from the status
# output, which is where the module computes it.
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1 && pass "global limit applied for the precedence test" || fail "global limit failed in the precedence test"
run_script qos_engine.sh apply-device 192.168.43.5 1024 wlan1 >/dev/null 2>&1 && pass "device limit above the global applied" || fail "device limit above the global failed"
assert_eq "$(awk '$3 == "1:1" { for (i=1;i<=NF;i++) if ($i == "ceil") print $(i+1) }' "$TC_STATE/classes.wlan1")" "1536Kbit" "total class 1:1 is global + device (512+1024)"
assert_eq "$(awk '$3 == "1:100" { for (i=1;i<=NF;i++) if ($i == "ceil") print $(i+1) }' "$TC_STATE/classes.wlan1")" "1024Kbit" "device class 1:100 holds its own rate"
assert_contains "$("$SCGKEG_TC" class show dev wlan1)" "class htb 1:1 root rate 1536Kbit ceil 1536Kbit" "class show reports the total at global + device"
st=$(run_script qos_engine.sh status 2>&1)
assert_contains "$st" "Device 192.168.43.5 (1:100): 1024 kbit/s (effective 1024 kbit/s)" "status reports the device effective rate"
# The reverse order (device first, then the global below it) must give
# the same result: the total follows the device records, not the order.
run_script qos_engine.sh remove-device 192.168.43.5 >/dev/null 2>&1
run_script qos_engine.sh clear-global >/dev/null 2>&1
run_script qos_engine.sh apply-device 192.168.43.5 1024 wlan1 >/dev/null 2>&1 && pass "device limit applied before the global" || fail "device limit before the global failed"
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1 && pass "global limit applied after the device" || fail "global limit after the device failed"
assert_eq "$(awk '$3 == "1:1" { for (i=1;i<=NF;i++) if ($i == "ceil") print $(i+1) }' "$TC_STATE/classes.wlan1")" "1536Kbit" "total class 1:1 is global + device after the reverse order"
assert_contains "$("$SCGKEG_TC" class show dev wlan1)" "class htb 1:1 root rate 1536Kbit ceil 1536Kbit" "class show reports the total at global + device in the reverse order"
st=$(run_script qos_engine.sh status 2>&1)
assert_contains "$st" "Device 192.168.43.5 (1:100): 1024 kbit/s (effective 1024 kbit/s)" "status reports the device effective rate in the reverse order"
# Removing the device shrinks the total back to the global rate.
run_script qos_engine.sh remove-device 192.168.43.5 >/dev/null 2>&1 && pass "device removed for the precedence test" || fail "device removal failed in the precedence test"
assert_eq "$(awk '$3 == "1:1" { for (i=1;i<=NF;i++) if ($i == "ceil") print $(i+1) }' "$TC_STATE/classes.wlan1")" "512Kbit" "total class 1:1 is back to the global rate after removing the device"
# Re-apply the device above the global, then force a reconcile: the
# total must survive the cycle (no self-revert) and the device must
# stay live.
run_script qos_engine.sh apply-device 192.168.43.5 1024 wlan1 >/dev/null 2>&1
before=$(calls)
run_script qos_engine.sh reconcile >/dev/null 2>&1
after=$(calls)
assert_eq "$after" "$before" "reconcile does not touch tc when the total is already correct"
assert_eq "$(awk '$3 == "1:1" { for (i=1;i<=NF;i++) if ($i == "ceil") print $(i+1) }' "$TC_STATE/classes.wlan1")" "1536Kbit" "reconcile keeps the total at global + device (no self-revert)"
assert_contains "$("$SCGKEG_TC" class show dev wlan1)" "class htb 1:1 root rate 1536Kbit ceil 1536Kbit" "the total survives a reconcile cycle"
# Clean up so the tests below start from a clean tree.
run_script qos_engine.sh remove-device 192.168.43.5 >/dev/null 2>&1
run_script qos_engine.sh clear-global >/dev/null 2>&1
# Clear all (device_manager) tears down too.
run_script qos_engine.sh apply-device 192.168.43.5 256 wlan1 >/dev/null 2>&1
run_script qos_engine.sh apply-device 192.168.43.6 128 wlan1 >/dev/null 2>&1
run_script device_manager.sh clear >/dev/null 2>&1
[ -f "$TC_STATE/qdisc.wlan1" ] && fail "clear all left the tree" || pass "clear all device limits tears the tree down"
# A foreign root is still refused.
printf 'qdisc netem 8001: root refcnt 2 limit 1000 delay 100ms\n' > "$TC_STATE/qdisc.wlan1"
rm -f "$STATE/data/qos.owner" "$STATE/data/global.conf" "$STATE/data/qos.devices"
run_script qos_engine.sh apply-device 192.168.43.5 256 wlan1 >/dev/null 2>&1 && fail "foreign root replaced by a device limit" || pass "a foreign root is still refused"
assert_contains "$(cat "$TC_STATE/qdisc.wlan1")" "netem" "foreign qdisc untouched"
rm -f "$TC_STATE/qdisc.wlan1"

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

# --- reconcile recognises a device upload filter in tc's hex form --------
# Real tc prints a u32 match as hex unless pretty mode is on
# (`match c0a82b05/ffffffff at 16`), never `src 192.168.43.5`. The old
# verification grepped for the plain-text form, so on a real device it
# always failed and reconcile re-installed the filter every cycle
# (WARNING every 30 s). Rewrite the stored listing in the real-tc hex
# form and confirm reconcile leaves it alone.
grep -v "192.168.43.5\|192.168.43.6" "$TC_STATE/ingressfilters.wlan1" > "$TC_STATE/f.new" 2>/dev/null; mv "$TC_STATE/f.new" "$TC_STATE/ingressfilters.wlan1"
# Stored one-line records (the mock's storage format): filter:show expands
# them into the real multi-line blocks, so the listing still carries the
# hex form `match c0a82b05/ffffffff at 12`. Raw block lines must NOT be
# written here — the mock re-expands every stored line and would mangle
# them into `match 00000000/00000000 at 0` blocks, so reconcile would
# re-install the filters and this assertion would fail.
cat >> "$TC_STATE/ingressfilters.wlan1" <<'EOF'
filter parent ffff: protocol ip pref 10 u32 match ip src 192.168.43.5/32 police rate 128Kbit burst 1599b drop flowid 1:10
filter parent ffff: protocol ip pref 11 u32 match ip src 192.168.43.6/32 police rate 64Kbit burst 799b drop flowid 1:11
EOF
rm -f "$SCGKEG_LOG_FILE"
before=$(calls)
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_eq "$(calls)" "$before" "reconcile leaves a hex-form upload filter alone"
assert_not_contains "$(cat "$SCGKEG_LOG_FILE" 2>/dev/null)" "WARNING" "no warning for a recognised hex-form filter"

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
assert_not_contains "$(cat "$TC_STATE/ingressfilters.wlan1" 2>/dev/null)" "police" "clear-global-up deletes the module police filter on shared clsact"
assert_contains "$(cat "$TC_STATE/ingress.wlan1")" "clsact" "clsact qdisc still present after clear-global-up"
[ -f "$STATE/data/qos.owner.up" ] && fail "upload ownership survived clear-global-up on clsact" || pass "upload ownership removed on shared clsact"
[ -f "$STATE/data/global.up.conf" ] && fail "upload policy survived clear-global-up on clsact" || pass "upload policy removed on shared clsact"

# --- a missing IPv6 sibling is not an error -------------------------------
# The kernel refuses to delete an IPv6 police node that was never installed
# ("RTNETLINK answers: Invalid argument", the ERROR line in bundle 205318).
# Removal deleted that sibling blindly after the IPv4 node, so every device
# removal failed and wrote an error for a filter nobody installed.
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan1"
printf 'filter parent ffff: protocol ip pref 11 u32 match ip src 192.0.2.9/32 police rate 500Kbit burst 3000b drop flowid :1\n' > "$TC_STATE/ingressfilters.wlan1"
printf '192.0.2.9|500|11|wlan1|1700000000\n' > "$STATE/data/qos.devices.up"
: > "$TC_STATE/ipv6-del-strict"
out=$(run_script qos_engine.sh clear-global-up 2>&1) && pass "removal succeeds when no IPv6 police was ever installed" || fail "removal failed on a missing IPv6 sibling: $out"
assert_not_contains "$out" "Invalid argument" "the removal does not report the kernel's missing-filter error"
[ -f "$STATE/data/qos.devices.up" ] && fail "the device upload record survived the removal" || pass "the device upload record is gone after the removal"
rm -f "$TC_STATE/ipv6-del-strict"

# With the sibling actually present the delete still has to happen, so the
# guard above cannot be satisfied by skipping the delete entirely.
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan1"
printf 'filter parent ffff: protocol ip pref 11 u32 match ip src 192.0.2.9/32 police rate 500Kbit burst 3000b drop flowid :1\n' > "$TC_STATE/ingressfilters.wlan1"
printf 'filter parent ffff: protocol ipv6 pref 11 u32 match ip6 src 2001:db8::9/128 police rate 500Kbit burst 3000b drop flowid :1\n' >> "$TC_STATE/ingressfilters.wlan1"
printf '192.0.2.9|500|11|wlan1|1700000000\n' > "$STATE/data/qos.devices.up"
: > "$TC_STATE/ipv6-del-strict"
out=$(run_script qos_engine.sh clear-global-up 2>&1) && pass "removal succeeds with both protocols present" || fail "removal failed with both protocols present: $out"
assert_not_contains "$(cat "$TC_STATE/ingressfilters.wlan1" 2>/dev/null)" "pref 11" "both nodes at the pref are removed"
rm -f "$TC_STATE/ipv6-del-strict"

# --- the same guard on the catch-all, not only on per-device filters ------
# The catch-all at the global prio is removed by the same function and used
# to delete its IPv6 sibling blindly too, so the guard has to hold on that
# path as well: absent means the removal still succeeds, present means the
# node is still deleted.
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan1"
printf 'filter parent ffff: protocol ip pref 999 u32 match ip src 0.0.0.0/0 police rate 500Kbit burst 3000b drop flowid :1\n' > "$TC_STATE/ingressfilters.wlan1"
printf 'iface=wlan1\n' > "$STATE/data/qos.owner.up"
: > "$TC_STATE/ipv6-del-strict"
out=$(run_script qos_engine.sh clear-global-up 2>&1) && pass "the catch-all removal succeeds when its IPv6 sibling was never installed" || fail "the catch-all removal failed on a missing IPv6 sibling: $out"
assert_not_contains "$out" "Invalid argument" "the catch-all removal does not report the kernel's missing-filter error"
assert_not_contains "$(cat "$TC_STATE/ingressfilters.wlan1" 2>/dev/null)" "pref 999" "the catch-all IPv4 node is still deleted"
[ -f "$STATE/data/qos.owner.up" ] && fail "the upload ownership survived the catch-all removal" || pass "the upload ownership is gone after the catch-all removal"
rm -f "$TC_STATE/ipv6-del-strict"

# And with the catch-all's IPv6 sibling actually there, it must be deleted:
# the guard above cannot be satisfied by never deleting that node at all.
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan1"
printf 'filter parent ffff: protocol ip pref 999 u32 match ip src 0.0.0.0/0 police rate 500Kbit burst 3000b drop flowid :1\n' > "$TC_STATE/ingressfilters.wlan1"
printf 'filter parent ffff: protocol ipv6 pref 999 u32 match ip6 src ::/0 police rate 500Kbit burst 3000b drop flowid :1\n' >> "$TC_STATE/ingressfilters.wlan1"
printf 'iface=wlan1\n' > "$STATE/data/qos.owner.up"
: > "$TC_STATE/ipv6-del-strict"
out=$(run_script qos_engine.sh clear-global-up 2>&1) && pass "the catch-all removal succeeds with both protocols present" || fail "the catch-all removal failed with both protocols present: $out"
assert_not_contains "$(cat "$TC_STATE/ingressfilters.wlan1" 2>/dev/null)" "pref 999" "the catch-all IPv6 node is deleted too"
rm -f "$TC_STATE/ipv6-del-strict"

# --- a foreign filter at prio 999 is not replaced -------------------------
# The install deletes the module's node at prio 999 before adding one, so
# without this guard it would silently destroy whatever filter already
# sits there. apply-global-up refuses when the slot is taken and the
# module holds no owner record for this interface saying it is its own.
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan1"
rm -f "$STATE/data/qos.owner.up" "$STATE/data/global.up.conf" "$TC_STATE/calls"
printf 'filter parent ffff: protocol ip pref 999 u32 match u32 0x0 0x0 police rate 100Kbit burst 3000b drop flowid :1\n' > "$TC_STATE/ingressfilters.wlan1"
out=$(run_script qos_engine.sh apply-global-up 512 wlan1 2>&1) && fail "replaced a foreign filter at prio 999" || pass "foreign filter at prio 999 is not replaced"
assert_contains "$out" "999" "refusal names the occupied priority"
assert_contains "$(cat "$TC_STATE/ingressfilters.wlan1")" "100Kbit" "foreign filter left untouched"
assert_contains "$(cat "$STATE/data/qos.error" 2>/dev/null)" "999" "refusal is recorded in qos.error"
rm -f "$TC_STATE/ingressfilters.wlan1"

# --- shared clsact: clear must delete every module police filter ---------
# The bug this guards: the old shared branch logged the filters as gone and
# deleted the state files without deleting anything, orphaning the global
# (prio 999) and per-device (prio 10-99) police filters in the kernel.
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan1"
rm -f "$TC_STATE/ingressfilters.wlan1" "$TC_STATE/calls"
run_script qos_engine.sh apply-global-up 256 wlan1 >/dev/null 2>&1 && pass "shared-clsact global upload applied" || fail "shared-clsact global upload failed"
run_script qos_engine.sh apply-device-up 192.168.43.5 128 wlan1 >/dev/null 2>&1 && pass "shared-clsact device upload applied" || fail "shared-clsact device upload failed"
run_script qos_engine.sh apply-device-up 192.168.43.6 64 wlan1 >/dev/null 2>&1 && pass "shared-clsact second device upload applied" || fail "shared-clsact second device upload failed"
up_count=0; [ -f "$TC_STATE/ingressfilters.wlan1" ] && up_count=$(grep -c "protocol ip .*police" "$TC_STATE/ingressfilters.wlan1" || true)
assert_eq "$up_count" "3" "global plus two device IPv4 police filters installed on clsact"
up6_count=0; [ -f "$TC_STATE/ingressfilters.wlan1" ] && up6_count=$(grep -c "protocol ipv6 .*police" "$TC_STATE/ingressfilters.wlan1" || true)
assert_eq "$up6_count" "1" "the IPv6 global catch-all is installed alongside the IPv4 one"
before=$(grep -c 'filter add.*protocol ipv6.*pref 999' "$TC_STATE/calls")
run_script qos_engine.sh reconcile >/dev/null 2>&1
after=$(grep -c 'filter add.*protocol ipv6.*pref 999' "$TC_STATE/calls")
assert_eq "$after" "$before" "reconcile leaves a verified IPv6 catch-all alone"

rm -f "$TC_STATE/calls"
run_script qos_engine.sh clear-global-up >/dev/null 2>&1 && pass "clear-global-up succeeds on shared clsact" || fail "clear-global-up failed on shared clsact"
up_count=0; [ -f "$TC_STATE/ingressfilters.wlan1" ] && up_count=$(grep -c police "$TC_STATE/ingressfilters.wlan1" || true)
assert_eq "$up_count" "0" "no police filter remains after clear-global-up on shared clsact"
assert_contains "$(cat "$TC_STATE/ingress.wlan1")" "clsact" "clsact qdisc still present after shared clear"
grep -q 'filter del dev wlan1 ingress pref 10' "$TC_STATE/calls" && pass "per-device filter prio 10 deleted" || fail "per-device filter prio 10 not deleted"
grep -q 'filter del dev wlan1 ingress pref 11' "$TC_STATE/calls" && pass "per-device filter prio 11 deleted" || fail "per-device filter prio 11 not deleted"
grep -q 'filter del dev wlan1 ingress pref 999' "$TC_STATE/calls" && pass "catch-all filter prio 999 deleted" || fail "catch-all filter prio 999 not deleted"
grep -q 'qdisc del dev wlan1 ingress' "$TC_STATE/calls" \
    && fail "shared clear deleted the clsact qdisc" \
    || pass "shared clear did not delete the clsact qdisc"
[ -f "$STATE/data/qos.owner.up" ] && fail "upload ownership survived shared clear" || pass "upload ownership removed by shared clear"
[ -f "$STATE/data/global.up.conf" ] && fail "upload policy survived shared clear" || pass "upload policy removed by shared clear"
[ -f "$STATE/data/qos.devices.up" ] && fail "device upload records survived shared clear" || pass "device upload records removed by shared clear"

# Same setup again, then cleanup() must leave no module upload filter either.
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan1"
rm -f "$TC_STATE/ingressfilters.wlan1" "$TC_STATE/calls"
run_script qos_engine.sh apply-global-up 256 wlan1 >/dev/null 2>&1
run_script qos_engine.sh apply-device-up 192.168.43.5 128 wlan1 >/dev/null 2>&1
run_script qos_engine.sh apply-device-up 192.168.43.6 64 wlan1 >/dev/null 2>&1
rm -f "$TC_STATE/calls"
run_script qos_engine.sh cleanup >/dev/null 2>&1
up_count=0; [ -f "$TC_STATE/ingressfilters.wlan1" ] && up_count=$(grep -c police "$TC_STATE/ingressfilters.wlan1" || true)
assert_eq "$up_count" "0" "no police filter remains after cleanup on shared clsact"
assert_contains "$(cat "$TC_STATE/ingress.wlan1")" "clsact" "clsact qdisc still present after cleanup"
grep -q 'filter del dev wlan1 ingress pref 10' "$TC_STATE/calls" && pass "cleanup deletes per-device filter prio 10" || fail "cleanup did not delete per-device filter prio 10"
grep -q 'filter del dev wlan1 ingress pref 11' "$TC_STATE/calls" && pass "cleanup deletes per-device filter prio 11" || fail "cleanup did not delete per-device filter prio 11"
grep -q 'filter del dev wlan1 ingress pref 999' "$TC_STATE/calls" && pass "cleanup deletes catch-all filter prio 999" || fail "cleanup did not delete catch-all filter prio 999"
grep -q 'qdisc del dev wlan1 ingress' "$TC_STATE/calls" \
    && fail "cleanup deleted the shared clsact qdisc" \
    || pass "cleanup did not delete the shared clsact qdisc"
[ -f "$STATE/data/qos.owner.up" ] && fail "upload ownership survived cleanup on shared clsact" || pass "upload ownership removed by cleanup on shared clsact"
[ -f "$STATE/data/qos.devices.up" ] && fail "device upload records survived cleanup on shared clsact" || pass "device upload records removed by cleanup on shared clsact"


# --- 5.1: a failed per-device upload apply deletes the unverified filter ----
# Layer 1: with rollback disabled (rollback_auto=0) no sweep runs, so the
# delete-before-return in apply_device_up is the only thing standing
# between a failed apply and a live, unrecorded cap. The wrong-rate marker
# makes the install land at 1kbit, so verification fails; the filter must
# be gone before the apply returns, and a second apply with the marker
# disarmed must then succeed with exactly one node at prio 10.
mkdir -p "$STATE/config"
printf 'rollback_auto=0\n' > "$STATE/config/settings.conf"
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan1"
printf '128' > "$TC_STATE/wrong-rate"
run_script qos_engine.sh apply-device-up 10.0.0.5 128 wlan1 >/dev/null 2>&1 && fail "5.1 apply-device-up with the wrong rate succeeded" || pass "5.1 apply-device-up fails when verification fails"
up_count=0; [ -f "$TC_STATE/ingressfilters.wlan1" ] && up_count=$(grep -c "pref 10" "$TC_STATE/ingressfilters.wlan1" || true)
assert_eq "$up_count" "0" "5.1 no node remains at prio 10 after a failed apply"
rm -f "$TC_STATE/wrong-rate"
run_script qos_engine.sh apply-device-up 10.0.0.5 128 wlan1 >/dev/null 2>&1 || fail "5.1 second apply-device-up failed"
up_count=0; [ -f "$TC_STATE/ingressfilters.wlan1" ] && up_count=$(grep -c "pref 10" "$TC_STATE/ingressfilters.wlan1" || true)
assert_eq "$up_count" "1" "5.1 second apply leaves exactly one node at prio 10"
assert_contains "$(cat "$TC_STATE/ingressfilters.wlan1")" "police rate 128Kbit" "5.1 second apply node carries 128Kbit"
run_script qos_engine.sh remove-device-up 10.0.0.5 >/dev/null 2>&1 || fail "5.1 cleanup remove-device-up failed"
rm -f "$STATE/config/settings.conf"

# --- 5.2: reconcile repairs a lost IPv6 catch-all (global only) --------------
# With no device upload records, reconcile's upload branch checks the
# global catch-all in both protocols: losing the IPv6 node must make the
# branch reinstall the global upload limit (both protocols). The
# per-device ipv6 lines were dropped from commit 5: the IPv4 record has
# no IPv6 node to check, so per-device IPv6 lives in the dedicated v6 paths.
run_script qos_engine.sh apply-global-up 256 wlan1 >/dev/null 2>&1 && pass "5.2 global upload applied" || fail "5.2 global upload failed"
up6_count=0; [ -f "$TC_STATE/ingressfilters.wlan1" ] && up6_count=$(grep -c "protocol ipv6 .*police" "$TC_STATE/ingressfilters.wlan1" || true)
assert_eq "$up6_count" "1" "5.2 IPv6 catch-all installed before the loss"
grep -v "protocol ipv6" "$TC_STATE/ingressfilters.wlan1" > "$TC_STATE/ingressfilters.wlan1.tmp" && mv "$TC_STATE/ingressfilters.wlan1.tmp" "$TC_STATE/ingressfilters.wlan1"
up6_count=0; [ -f "$TC_STATE/ingressfilters.wlan1" ] && up6_count=$(grep -c "protocol ipv6 .*police" "$TC_STATE/ingressfilters.wlan1" || true)
assert_eq "$up6_count" "0" "5.2 IPv6 catch-all is gone before reconcile"
rm -f "$TC_STATE/calls"
run_script qos_engine.sh reconcile >/dev/null 2>&1
up6_count=0; [ -f "$TC_STATE/ingressfilters.wlan1" ] && up6_count=$(grep -c "protocol ipv6 .*police" "$TC_STATE/ingressfilters.wlan1" || true)
assert_eq "$up6_count" "1" "5.2 reconcile reinstalls the lost IPv6 catch-all"
# The repair comes from reconcile_up_ipv6 (the retry path #35 introduced),
# which installs the node through the shared ingress helper, so either
# mechanism counts: what matters is exactly one reinstall.
after6=$(grep -cE 'protocol ipv6.*(pref|prio) 999' "$TC_STATE/calls" 2>/dev/null || true)
[ "${after6:-0}" -ge 1 ] 2>/dev/null && pass "5.2 reconcile adds the IPv6 catch-all back" \
    || fail "5.2 reconcile adds the IPv6 catch-all back (no v6 install call: $after6)"
up_count=0; [ -f "$TC_STATE/ingressfilters.wlan1" ] && up_count=$(grep -c "protocol ip .*police" "$TC_STATE/ingressfilters.wlan1" || true)
assert_eq "$up_count" "1" "5.2 IPv4 catch-all still present after the repair"
run_script qos_engine.sh clear-global-up >/dev/null 2>&1 && pass "5.2 cleanup clear-global-up succeeds" || fail "5.2 cleanup clear-global-up failed"

# --- a re-apply leaves exactly one node at the pref -----------------------
# The capability probe is pinned on for the upload tests below, so the IPv6
# catch-all behaviour is deterministic instead of depending on whatever
# root qdisc the earlier tests left behind.
export SCGKEG_TC_IPV6_OVERRIDE=1
# `filter replace` without a handle creates a NEW u32 node per apply
# instead of replacing the old one (diag 20261204-094003: three pref-999
# police nodes, 256/256/1024, kernel enforcing the oldest while the
# status reported 1024). Applies delete the module's node at the pref
# before adding, and verify exactly one node carries the new rate. The
# mock models the kernel here (replace appends a node), so these
# assertions FAIL on the old engine.
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan1"
rm -f "$TC_STATE/ingressfilters.wlan1" "$TC_STATE/calls" "$STATE/data/qos.owner.up" "$STATE/data/global.up.conf" "$STATE/data/qos.devices.up"
run_script qos_engine.sh apply-global-up 256 wlan1 >/dev/null 2>&1 && pass "first upload apply works" || fail "first upload apply failed"
run_script qos_engine.sh apply-global-up 256 wlan1 >/dev/null 2>&1 && pass "second upload apply works" || fail "second upload apply failed"
run_script qos_engine.sh apply-global-up 1024 wlan1 >/dev/null 2>&1 && pass "third upload apply works" || fail "third upload apply failed"
up_count=0; [ -f "$TC_STATE/ingressfilters.wlan1" ] && up_count=$(grep -c "protocol ip pref 999" "$TC_STATE/ingressfilters.wlan1" || true)
assert_eq "$up_count" "1" "three upload applies leave exactly one IPv4 pref-999 node"
up6_count=0; [ -f "$TC_STATE/ingressfilters.wlan1" ] && up6_count=$(grep -c "protocol ipv6 pref 999" "$TC_STATE/ingressfilters.wlan1" || true)
assert_eq "$up6_count" "1" "three upload applies leave exactly one IPv6 pref-999 node (one node per protocol at the shared prio)"
before=$(grep -c 'filter add.*protocol ipv6.*pref 999' "$TC_STATE/calls")
run_script qos_engine.sh reconcile >/dev/null 2>&1
after=$(grep -c 'filter add.*protocol ipv6.*pref 999' "$TC_STATE/calls")
assert_eq "$after" "$before" "reconcile leaves a verified IPv6 catch-all alone"
assert_contains "$(cat "$TC_STATE/ingressfilters.wlan1")" "1024Kbit" "the one remaining node carries the newest rate"
assert_not_contains "$(cat "$TC_STATE/ingressfilters.wlan1")" "256Kbit" "no stale node survives a re-apply"
# The same stacking happened on the download side (four identical nodes
# at pref 101 on-device): re-applying a device limit must leave one
# filter at its pref.
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1
run_script qos_engine.sh apply-device 192.168.43.5 256 wlan1 >/dev/null 2>&1 && pass "first device apply works" || fail "first device apply failed"
run_script qos_engine.sh apply-device 192.168.43.5 128 wlan1 >/dev/null 2>&1 && pass "device limit changed" || fail "changing a device limit failed"
dev_count=0; [ -f "$TC_STATE/filters.wlan1" ] && dev_count=$(grep -c "pref 100 " "$TC_STATE/filters.wlan1" || true)
assert_eq "$dev_count" "1" "re-applying a device limit leaves exactly one filter at its pref"
assert_contains "$(cat "$TC_STATE/classes.wlan1")" "128Kbit" "the device class carries the newest rate"
# A device upload re-apply stacks the same way.
run_script qos_engine.sh apply-device-up 192.168.43.5 256 wlan1 >/dev/null 2>&1
run_script qos_engine.sh apply-device-up 192.168.43.5 512 wlan1 >/dev/null 2>&1
dev_up_count=0; [ -f "$TC_STATE/ingressfilters.wlan1" ] && dev_up_count=$(grep -c "pref 10 " "$TC_STATE/ingressfilters.wlan1" || true)
assert_eq "$dev_up_count" "1" "re-applying a device upload limit leaves exactly one node at its prio"
assert_contains "$(cat "$TC_STATE/ingressfilters.wlan1")" "512Kbit" "the device upload node carries the newest rate"

# --- a failed upload apply leaves no orphan at pref 999 (3.5) -------------
# Arm wrong-rate so the first install lands at 1kbit: the second
# verification fails (the node is installed but at the wrong rate).
# Layer 1 must delete the node before returning, so the guard does not
# refuse the next apply. Before the fix the node stayed and the second
# apply was refused with "prio 999 ... does not own".
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan1"
rm -f "$TC_STATE/ingressfilters.wlan1" "$TC_STATE/calls" "$STATE/data/qos.owner.up" "$STATE/data/global.up.conf" "$STATE/data/qos.devices.up"
printf '256' > "$TC_STATE/wrong-rate"
run_script qos_engine.sh apply-global-up 256 wlan1 >/dev/null 2>&1 && fail "upload apply with the wrong rate succeeded" || pass "upload apply with the wrong rate fails"
rm -f "$TC_STATE/wrong-rate"
up_count=0; [ -f "$TC_STATE/ingressfilters.wlan1" ] && up_count=$(grep -c "protocol ip pref 999" "$TC_STATE/ingressfilters.wlan1" || true)
assert_eq "$up_count" "0" "failed upload apply leaves zero IPv4 nodes at pref 999"
up6_count=0; [ -f "$TC_STATE/ingressfilters.wlan1" ] && up6_count=$(grep -c "protocol ipv6 pref 999" "$TC_STATE/ingressfilters.wlan1" || true)
assert_eq "$up6_count" "0" "failed upload apply leaves zero IPv6 nodes at pref 999"
run_script qos_engine.sh apply-global-up 256 wlan1 >/dev/null 2>&1 && pass "second upload apply succeeds after the failed one" || fail "second upload apply refused after the failed one"
up_count=0; [ -f "$TC_STATE/ingressfilters.wlan1" ] && up_count=$(grep -c "protocol ip pref 999" "$TC_STATE/ingressfilters.wlan1" || true)
assert_eq "$up_count" "1" "second apply leaves exactly one IPv4 node at pref 999"
assert_contains "$(cat "$TC_STATE/ingressfilters.wlan1")" "256Kbit" "the one remaining node carries the requested rate"
rm -f "$TC_STATE/ingressfilters.wlan1" "$STATE/data/qos.owner.up" "$STATE/data/global.up.conf" "$STATE/data/qos.devices.up"

# --- a failed download apply leaves no orphaned htb root (3.5) ------------
# Arm wrong-rate so the total-class install lands at 1kbit: the class
# read-back verification fails. Layer 1 must delete the root before
# returning, so the next apply is not refused as a "foreign root".
# (The rollback cannot clean this up: with no owner file the root is
# not owned, so qos_clear_owned_down_kernel skips it.)
rm -f "$TC_STATE/qdisc.wlan1" "$TC_STATE/classes.wlan1" "$STATE/data/qos.owner" "$STATE/data/global.conf" "$STATE/data/qos.devices" "$TC_STATE/ingress.wlan1"
printf '512' > "$TC_STATE/wrong-rate"
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1 && fail "download apply with the wrong rate succeeded" || pass "download apply with the wrong rate fails"
rm -f "$TC_STATE/wrong-rate"
[ -f "$TC_STATE/qdisc.wlan1" ] && fail "failed download apply left an htb root behind" || pass "failed download apply leaves no root"
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1 && pass "second download apply succeeds after the failed one" || fail "second download apply refused after the failed one"
assert_contains "$(cat "$TC_STATE/qdisc.wlan1")" "htb" "second apply installs an htb root"
assert_contains "$(cat "$TC_STATE/classes.wlan1")" "512Kbit" "second apply installs the total class at the requested rate"
rm -f "$TC_STATE/qdisc.wlan1" "$TC_STATE/classes.wlan1" "$STATE/data/qos.owner" "$STATE/data/global.conf" "$STATE/data/qos.devices"

# --- doctor and status report duplicate nodes ----------------------------
# Plant the pre-fix kernel state by hand (the fixed engine never creates
# it): two pref-999 nodes, the oldest enforcing 256 while the record says
# 1024. The doctor used to report 0 warnings on exactly this state.
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan1"
printf 'filter parent ffff: protocol ip pref 999 u32 match u32 0x0 0x0 police rate 256Kbit burst 3000b drop flowid :1\nfilter parent ffff: protocol ip pref 999 u32 match u32 0x0 0x0 police rate 1024Kbit burst 3000b drop flowid :1\n' > "$TC_STATE/ingressfilters.wlan1"
printf 'LIMIT_KPS=1024\nLIMIT_KBIT=1024kbit\nIFACE=wlan1\nMODE=ingress-police\nTS=1\n' > "$STATE/data/global.up.conf"
printf 'iface=wlan1\nroot=ffff:\nkind=ingress\n' > "$STATE/data/qos.owner.up"
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "pref 999 holds 2 police nodes" "doctor warns about duplicate upload nodes"
assert_contains "$doc" "effective 256 kbit/s (recorded 1024 kbit/s)" "doctor names the effective (oldest) rate"
st=$(run_script qos_engine.sh status 2>&1)
assert_contains "$st" "2 police nodes at pref 999" "status warns about duplicate upload nodes"
assert_contains "$st" "effective 256 kbit/s (recorded 1024 kbit/s)" "status names the effective rate"
# And the egress side: two identical device filters at pref 100.
printf '192.168.43.5|256|1:100|wlan1|1\n' > "$STATE/data/qos.devices"
printf 'filter parent 1: protocol ip pref 100 u32 match c0a82b05/ffffffff flowid 1:100\nfilter parent 1: protocol ip pref 100 u32 match c0a82b05/ffffffff flowid 1:100\n' > "$TC_STATE/filters.wlan1"
printf 'qdisc htb 1: root refcnt 2 default 10 r2q 10\n' > "$TC_STATE/qdisc.wlan1"
printf 'iface=wlan1\nroot=1:\nkind=htb\n' > "$STATE/data/qos.owner"
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "pref 100 holds 2 filter nodes for 192.168.43.5" "doctor warns about duplicate device filters"
st=$(run_script qos_engine.sh status 2>&1)
assert_contains "$st" "2 filter nodes at pref 100 for 192.168.43.5" "status warns about duplicate device filters"
rm -f "$TC_STATE/ingressfilters.wlan1" "$TC_STATE/filters.wlan1" "$STATE/data/global.up.conf" "$STATE/data/qos.owner.up" "$STATE/data/qos.devices"

# --- the doctor reports a single orphaned node as a failure (3.5) ---------
# One pref-999 node with NO owner/policy files: a failed apply left it
# behind and the guard refuses the next apply. This is FAIL with the
# manual delete command — not a duplicate warning (the duplicates test
# above plants TWO nodes WITH owner/policy files, which a re-apply fixes).
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan1"
printf 'filter parent ffff: protocol ip pref 999 u32 match u32 0x0 0x0 police rate 256Kbit burst 3000b drop flowid :1\n' > "$TC_STATE/ingressfilters.wlan1"
rm -f "$STATE/data/qos.owner.up" "$STATE/data/global.up.conf" "$STATE/data/qos.owner" "$STATE/data/global.conf" "$TC_STATE/qdisc.wlan1" "$TC_STATE/classes.wlan1"
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "FAIL upload-orphan" "doctor reports the orphan as a failure, not a warning"
assert_contains "$doc" "tc filter del dev wlan1 ingress pref 999" "doctor prints the manual delete command for the orphan"
assert_not_contains "$doc" "download-orphan" "an upload-only orphan does not trigger the download check"
rm -f "$TC_STATE/ingressfilters.wlan1"

# --- a foreign filter in 10-99 does not block cleanup ---------------------
# The old verification failed whenever ANY filter sat at a prio in
# 10-99/999, so a foreign filter left the module's state undeletable.
# Cleanup now verifies only the module's RECORDED prios are gone.
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan1"
rm -f "$TC_STATE/ingressfilters.wlan1" "$TC_STATE/calls"
run_script qos_engine.sh apply-global-up 256 wlan1 >/dev/null 2>&1
run_script qos_engine.sh apply-device-up 192.168.43.5 128 wlan1 >/dev/null 2>&1
printf 'filter parent ffff: protocol ip pref 50 u32 match u32 0x0 0x0 police rate 100Kbit burst 3000b drop flowid :1\n' >> "$TC_STATE/ingressfilters.wlan1"
run_script qos_engine.sh clear-global-up >/dev/null 2>&1 && pass "clear succeeds with a foreign filter at prio 50" || fail "clear failed on a foreign filter at prio 50"
assert_contains "$(cat "$TC_STATE/ingressfilters.wlan1")" "pref 50" "foreign filter at prio 50 left untouched"
assert_not_contains "$(cat "$TC_STATE/ingressfilters.wlan1" 2>/dev/null)" "pref 999" "module catch-all filter removed"
assert_not_contains "$(cat "$TC_STATE/ingressfilters.wlan1" 2>/dev/null)" "pref 10 " "module device filter removed"
[ -f "$STATE/data/qos.owner.up" ] && fail "upload ownership survived a clear blocked by nothing" || pass "upload ownership removed"
rm -f "$TC_STATE/ingressfilters.wlan1"

# --- the clsact hook takes the bare `ingress` selector --------------------
# On-device, `parent ffff:` is rejected with EINVAL on Android's shared
# clsact (Redmi Note 12 Pro 4G, kernel 4.14.357, tc iproute2-ss171113),
# while `filter ... ingress ...` installs fine. Every ingress filter
# command must use the selector that matches the hook; a plain ingress
# qdisc keeps `parent ffff:`.
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan1"
rm -f "$TC_STATE/ingressfilters.wlan1" "$TC_STATE/calls" "$STATE/data/qos.owner.up" "$STATE/data/global.up.conf" "$STATE/data/qos.devices.up"
run_script qos_engine.sh apply-global-up 512 wlan1 >/dev/null 2>&1 && pass "global upload applies on clsact" || fail "global upload failed on clsact"
grep -q 'filter add dev wlan1 ingress protocol ip prio 999' "$TC_STATE/calls" && pass "global upload install uses the ingress selector on clsact" || fail "global upload install did not use the ingress selector on clsact"
grep -q 'filter add dev wlan1 parent ffff:' "$TC_STATE/calls" && fail "global upload install used parent ffff: on clsact" || pass "global upload install never uses parent ffff: on clsact"
run_script qos_engine.sh apply-device-up 192.168.43.5 128 wlan1 >/dev/null 2>&1 && pass "device upload applies on clsact" || fail "device upload failed on clsact"
grep -q 'filter add dev wlan1 ingress protocol ip prio 10' "$TC_STATE/calls" && pass "device upload install uses the ingress selector on clsact" || fail "device upload install did not use the ingress selector on clsact"
grep -q 'filter add dev wlan1 parent ffff:' "$TC_STATE/calls" && fail "device upload install used parent ffff: on clsact" || pass "device upload install never uses parent ffff: on clsact"
# Verification reads back through the same selector.
grep -q 'filter show dev wlan1 ingress' "$TC_STATE/calls" && pass "upload verification reads through the ingress selector" || fail "upload verification did not use the ingress selector"

# A plain ingress qdisc the module installed itself keeps `parent ffff:`.
printf 'qdisc ingress ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan1"
rm -f "$TC_STATE/ingressfilters.wlan1" "$TC_STATE/calls" "$STATE/data/qos.owner.up" "$STATE/data/global.up.conf" "$STATE/data/qos.devices.up"
run_script qos_engine.sh apply-global-up 512 wlan1 >/dev/null 2>&1 && pass "global upload applies on a plain ingress qdisc" || fail "global upload failed on a plain ingress qdisc"
grep -q 'filter add dev wlan1 parent ffff: protocol ip prio 999' "$TC_STATE/calls" && pass "plain ingress qdisc keeps parent ffff:" || fail "plain ingress qdisc did not keep parent ffff:"
grep -q 'filter add dev wlan1 ingress protocol ip prio 999' "$TC_STATE/calls" && fail "plain ingress qdisc was addressed with the ingress selector" || pass "plain ingress qdisc never uses the ingress selector"

# remove-device-up deletes through the same selector on clsact.
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan1"
rm -f "$TC_STATE/ingressfilters.wlan1" "$TC_STATE/calls" "$STATE/data/qos.devices.up"
run_script qos_engine.sh apply-device-up 192.168.43.5 128 wlan1 >/dev/null 2>&1 && pass "device upload applies before removal" || fail "device upload failed before removal"
rm -f "$TC_STATE/calls"
run_script qos_engine.sh remove-device-up 192.168.43.5 >/dev/null 2>&1 && pass "remove-device-up succeeds on clsact" || fail "remove-device-up failed on clsact"
grep -q 'filter del dev wlan1 ingress pref 10' "$TC_STATE/calls" && pass "remove-device-up deletes via the ingress selector" || fail "remove-device-up did not delete via the ingress selector"
assert_not_contains "$(cat "$TC_STATE/ingressfilters.wlan1" 2>/dev/null)" "192.168.43.5" "device upload filter gone after remove-device-up"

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


# --- the total class is a real ceiling --------------------------------
rm -f "$STATE/data/qos.owner" "$TC_STATE/classes.wlan1" "$TC_STATE/qdisc.wlan1"
run_script qos_engine.sh apply-global 256 wlan1 >/dev/null 2>&1
classes=$(cat "$TC_STATE/classes.wlan1")
assert_contains "$classes" "class htb 1:1 root rate 256Kbit" "total class 1:1 carries the global rate"
assert_contains "$classes" "class htb 1:10 parent 1:1 rate 256Kbit" "default class hangs off the total class"

run_script qos_engine.sh apply-device 192.168.43.5 200 wlan1 >/dev/null 2>&1
assert_contains "$(cat "$TC_STATE/classes.wlan1")" "class htb 1:100 parent 1:1 rate 200Kbit" "device class is a child of the total class"

# --- rate text is compared as a number, whatever unit tc prints -------
rates=$(SCGKEG_STATE_DIR="$STATE" "$TEST_SH" -c '. "$PROJECT_ROOT/scripts/common.sh" >/dev/null 2>&1;
    for t in 256Kbit 256kbit 1Mbit 512Kbps 256Kibit 300; do
        printf "%s=%s " "$t" "$(scgkeg_rate_text_kbit "$t" 2>/dev/null || echo bad)"
    done
    scgkeg_rate_text_matches 1Mbit 1000 && printf "match-mbit=ok "
    scgkeg_rate_text_matches 256Kbit 512 || printf "reject-wrong=ok "')
assert_contains "$rates" "256Kbit=256" "Kbit parses to kbit"
assert_contains "$rates" "1Mbit=1000" "Mbit is decimal, like tc"
assert_contains "$rates" "512Kbps=512" "Kbps parses to kbit"
assert_contains "$rates" "256Kibit=256" "Kibit parses to kbit"
assert_contains "$rates" "300=300" "a plain number is kbit"
assert_contains "$rates" "match-mbit=ok" "1Mbit matches 1000 kbit"
assert_contains "$rates" "reject-wrong=ok" "a different rate does not match"

# --- "!!!Deficit" lines do not break parsing --------------------------
: > "$TC_STATE/noise"
out=$(run_script qos_engine.sh status 2>&1)
assert_contains "$out" "Root qdisc: htb" "root kind is read past the Deficit noise"
assert_contains "$out" "Live state: matches the saved policy" "noise does not fake a drift"
out=$(run_script qos_engine.sh reconcile 2>&1)
assert_contains "$(cat "$TC_STATE/qdisc.wlan1")" "htb" "reconcile leaves a correct root alone"
rm -f "$TC_STATE/noise"

# --- reconcile restores a device policy that disappeared --------------
run_script qos_engine.sh apply-device 192.168.43.9 128 wlan1 >/dev/null 2>&1
grep -v "flowid 1:1[0-9][0-9]$" "$TC_STATE/filters.wlan1" > "$TC_STATE/f.new" 2>/dev/null; mv "$TC_STATE/f.new" "$TC_STATE/filters.wlan1"
rm -f "$SCGKEG_LOG_FILE"
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_contains "$(cat "$TC_STATE/filters.wlan1")" "c0a82b09/ffffffff" "lost device filter is restored"
assert_contains "$(cat "$SCGKEG_LOG_FILE")" "device policy restored" "the repair is logged"
assert_contains "$(cat "$STATE/data/qos.events" 2>/dev/null)" "device-policy-lost" "the device repair is recorded as a limit-lost event"

# --- reconcile restores a per-device upload filter that disappeared ----
# (V2-B: reconcile used to repair only download policies.)
# 192.168.43.9 is known by MAC and has no IPv6 address: that is the `none`
# case, and the line must say so rather than guess at another cause.
printf '192.168.43.9|aa:bb:cc:dd:ee:09|REACHABLE||\n' >> "$STATE/data/clients.snapshot"
out=$(run_script qos_engine.sh apply-device-up 192.168.43.9 128 wlan1 2>&1)
assert_contains "$(cat "$TC_STATE/ingressfilters.wlan1")" "192.168.43.9" "device upload filter installed"
assert_contains "$out" "IPv4 only — no IPv6 address is recorded for this device, so its IPv6 upload is not limited" "a known device with no IPv6 address says its IPv6 upload is not limited"
assert_not_contains "$out" "could not be identified" "a known device is not reported as unidentified"
grep -v "192.168.43.9" "$TC_STATE/ingressfilters.wlan1" > "$TC_STATE/f.new" 2>/dev/null; mv "$TC_STATE/f.new" "$TC_STATE/ingressfilters.wlan1"
rm -f "$SCGKEG_LOG_FILE"
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_contains "$(cat "$TC_STATE/ingressfilters.wlan1")" "192.168.43.9" "lost device upload filter is restored"
assert_contains "$(cat "$TC_STATE/ingressfilters.wlan1")" "128Kbit" "the restored upload filter carries the recorded rate"
assert_contains "$(cat "$SCGKEG_LOG_FILE")" "device upload policy restored" "the upload repair is logged"

# --- a device the module cannot identify says so, not "no address" -----
# The `none` coverage word covers two different facts: a known device with
# no IPv6 address (nothing to shape) and a device the module could not
# identify at all. Telling the user "no IPv6 address is recorded" in the
# second case sends them looking in the wrong place.
out=$(run_script qos_engine.sh apply-device-up 192.168.43.77 128 wlan1 2>&1)
assert_contains "$out" "this device could not be identified" "an unidentified device says its IPv6 upload is not confirmed"
assert_not_contains "$out" "no IPv6 address is recorded for this device" "an unidentified device is not told an address is missing"
run_script qos_engine.sh remove-device-up 192.168.43.77 >/dev/null 2>&1 || true

# --- a lost v6 sibling is repaired without emptying the device pref ----
# The repair used a pref-scoped `filter del` and then re-installed IPv4 only.
# Whether a pref-scoped delete takes both protocols is unestablished on real
# kernels (Q3); where it does, every reconcile cycle emptied the device's
# pref — the cap disappeared for a moment every tick — and the v6 sibling
# never came back. The repair must name the IPv4 node and put the v6
# siblings back in the same pass.
printf '192.168.43.9|aa:bb:cc:dd:ee:09|REACHABLE||\n2001:db8::9|aa:bb:cc:dd:ee:09|REACHABLE|wlan1|ipv6\n' > "$STATE/data/clients.snapshot"
run_script qos_engine.sh apply-device-up 192.168.43.9 128 wlan1 >/dev/null 2>&1
up9_prio=$(awk -F'|' '$1 == "192.168.43.9" { print $3; exit }' "$STATE/data/qos.devices.up" 2>/dev/null)
[ -n "$up9_prio" ] || fail "M25 no device upload record"
assert_contains "$(cat "$TC_STATE/ingressfilters.wlan1")" "match ip6 src 2001:0db8:0000:0000:0000:0000:0000:0009/128" "M25 the v6 sibling is installed"
# Only the v6 sibling is lost; the IPv4 node is untouched.
grep -v "protocol ipv6" "$TC_STATE/ingressfilters.wlan1" > "$TC_STATE/f.new" 2>/dev/null; mv "$TC_STATE/f.new" "$TC_STATE/ingressfilters.wlan1"
rm -f "$SCGKEG_LOG_FILE"
: > "$TC_STATE/calls"
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_contains "$(cat "$TC_STATE/ingressfilters.wlan1")" "match ip6 src 2001:0db8:0000:0000:0000:0000:0000:0009/128" "M25 the v6 sibling comes back"
assert_contains "$(cat "$TC_STATE/ingressfilters.wlan1")" "match ip src 192.168.43.9/32 police rate 128Kbit" "M25 the IPv4 node is still the recorded one"
assert_eq "$(grep -c "pref $up9_prio" "$TC_STATE/ingressfilters.wlan1")" "2" "M25 the pref holds the v4 node and its v6 sibling"
assert_eq "$(grep -cE "filter del .*pref $up9_prio" "$TC_STATE/calls" 2>/dev/null || true)" "0" "M25 the repair never deletes the pref the cap lives on"
assert_not_contains "$(cat "$SCGKEG_LOG_FILE")" "restored on IPv4 only" "M25 the repair does not report IPv4-only coverage when the v6 sibling came back"

# --- the IPv6 summary follows the coverage lines above it -----------------
# It said "every known global IPv6 address belongs to a limited device" while
# the line above said PARTIAL: covered, when it is not.
grep -v "protocol ipv6" "$TC_STATE/filters.wlan1" > "$TC_STATE/f.new" 2>/dev/null; mv "$TC_STATE/f.new" "$TC_STATE/filters.wlan1"
out=$(run_script qos_engine.sh status 2>&1)
assert_contains "$out" "IPv6 coverage" "the per-device coverage line is present"
assert_not_contains "$out" "belongs to a limited device and is shaped" "the summary does not claim shaping when coverage is partial"
assert_contains "$out" "coverage is PARTIAL" "the summary follows the coverage verdict"

# --- one writer at a time --------------------------------------------
mkdir -p "$STATE/run/state.lock"; printf '%s\n' "$$" > "$STATE/run/state.lock/pid"
out=$(SCGKEG_LOCK_TIMEOUT=2; export SCGKEG_LOCK_TIMEOUT; run_script qos_engine.sh apply-global 512 wlan1 2>&1) && fail "a live lock did not block the apply" || pass "a live lock blocks a second writer"
assert_contains "$out" "state lock" "the refusal names the lock"
rm -rf "$STATE/run/state.lock"
mkdir -p "$STATE/run/state.lock"; printf '999999\n' > "$STATE/run/state.lock/pid"
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1 && pass "a stale lock is recovered" || fail "a stale lock blocked the apply"
assert_contains "$(cat "$SCGKEG_LOG_FILE")" "removed stale state lock" "stale recovery is logged"
[ -d "$STATE/run/state.lock" ] && fail "the lock was left behind" || pass "the lock is released after the command"

# --- the interface moves: the old root goes, the new one gets the limit ----
# Regression for a bundle where the log said "removed ... from previous
# interface wlan0" and then "applied: iface=wlan0": a helper overwrote the
# caller's iface variable.
printf "30: wlan0: <BROADCAST,UP>\n32: wlan2: <BROADCAST,UP>\n" >> "$FIXTURE/links"
rm -rf "$TC_STATE" "$STATE/data/qos.owner" "$STATE/data/global.conf" "$STATE/data/qos.owner.up"
mkdir -p "$TC_STATE"
run_script qos_engine.sh apply-global 256 wlan0 >/dev/null 2>&1 || fail "initial apply on wlan0 failed"
assert_contains "$(cat "$TC_STATE/qdisc.wlan0" 2>/dev/null)" "htb" "limit starts on wlan0"
out=$(run_script qos_engine.sh apply-global 256 wlan2 2>&1) && pass "apply on the new interface succeeded" || fail "move to wlan2 failed: $out"
assert_contains "$(cat "$TC_STATE/qdisc.wlan2" 2>/dev/null)" "htb" "the new interface carries the htb root"
[ -f "$TC_STATE/qdisc.wlan0" ] && fail "wlan0 still has a qdisc after the move" || pass "the old interface was cleaned"
assert_eq "$(sed -n 's/^IFACE=//p' "$STATE/data/global.conf")" "wlan2" "the policy records the new interface"
assert_eq "$(sed -n 's/^iface=//p' "$STATE/data/qos.owner")" "wlan2" "ownership moved with it"
assert_contains "$out" "on wlan2" "the message names the new interface"

# Upload limit on an interface that has the clsact qdisc, no flowid sent.
run_script qos_engine.sh apply-global-up 256 wlan2 >/dev/null 2>&1 && pass "upload police installs without a bad flowid" || fail "upload police failed: $(cat "$STATE/data/qos.error" 2>/dev/null)"

# --- status never claims a mode the kernel is not running --------------
rm -rf "$TC_STATE" "$STATE/data/qos.owner" "$STATE/data/global.conf" "$STATE/data/qos.devices"
mkdir -p "$TC_STATE"
printf 'LIMIT_KPS=256\nMODE=global-htb\nIFACE=wlan1\n' > "$STATE/data/global.conf"
printf 'qdisc mq 0: dev wlan1 root\n' > "$TC_STATE/qdisc.wlan1"
st=$(run_script qos_engine.sh status 2>&1)
assert_contains "$st" "Mode: not applied (root: mq)" "an mq root is reported as not applied, not as global-htb"
assert_contains "$st" "Saved mode: global-htb" "the saved mode is still visible"

# --- IPv6: detected and warned about, not shaped -------------------------
write_fixtures
printf '2001:db8::5 dev wlan1 lladdr aa:bb:cc:dd:ee:05 REACHABLE\n' >> "$FIXTURE/neigh.wlan1"
run_script hotspot.sh reconcile >/dev/null 2>&1
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1
st=$(run_script qos_engine.sh status 2>&1)
assert_contains "$st" "IPv6 traffic is not shaped" "status warns that IPv6 traffic is unshaped"
assert_contains "$st" "2001:db8::5" "status names the unshaped IPv6 address"
assert_not_contains "$st" "fe80::" "a link-local IPv6 address is not warned about"
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "ipv6-unshaped" "doctor warns about unshaped IPv6"
assert_not_contains "$doc" "fe80::" "doctor does not warn about link-local IPv6"

# --- one detect per process: the iface cache is cleaned up --------------
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1
assert_not_contains "$(ls "$STATE/run" 2>/dev/null)" "iface." "the per-process iface cache is removed on exit"

# --- V2-K: "limit lost" events -------------------------------------------
# Reconcile records a structured event when a saved limit is missing from
# the kernel, status() shows it, and the next healthy tick clears it.
# An open event is recorded once, never once per tick, including when the
# repair keeps failing.
rm -f "$STATE/data/qos.events"
run_script qos_engine.sh reconcile >/dev/null 2>&1
[ -f "$STATE/data/qos.events" ] && fail "a quiet reconcile recorded an event" || pass "a quiet reconcile records no event"

# The global root disappears (driver reset, another tool): one tick restores
# it and records exactly one event; the next tick clears it.
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1
rm -f "$TC_STATE/qdisc.wlan1"
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_contains "$(cat "$TC_STATE/qdisc.wlan1")" "htb" "reconcile restores a lost global root"
assert_eq "$(wc -l < "$STATE/data/qos.events" | tr -d ' ')" "1" "one limit-lost event recorded for a lost root"
assert_contains "$(cat "$STATE/data/qos.events")" "global|root-changed|iface=wlan1 rate=512kps|lost" "the event names scope, reason and rate"
st=$(run_script qos_engine.sh status 2>&1)
assert_contains "$st" "Limit lost events: 1 recorded (1 unresolved)" "status shows the unresolved event"
assert_contains "$st" "global root-changed iface=wlan1 rate=512kps (lost)" "status shows the latest event with its state"
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_eq "$(wc -l < "$STATE/data/qos.events" | tr -d ' ')" "1" "a second tick adds no second event"
assert_contains "$(cat "$STATE/data/qos.events")" "|restored" "the event is cleared once the limit is back"
st=$(run_script qos_engine.sh status 2>&1)
assert_contains "$st" "Limit lost events: 1 recorded (0 unresolved)" "status shows the event as resolved"

# A device filter disappears: the repair is recorded, and the next tick
# clears it.
run_script qos_engine.sh apply-device 192.168.43.9 128 wlan1 >/dev/null 2>&1
grep -v "c0a82b09/ffffffff" "$TC_STATE/filters.wlan1" > "$TC_STATE/f.new" 2>/dev/null; mv "$TC_STATE/f.new" "$TC_STATE/filters.wlan1"
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_contains "$(cat "$TC_STATE/filters.wlan1")" "c0a82b09/ffffffff" "lost device filter is restored again"
assert_contains "$(cat "$STATE/data/qos.events")" "device|device-policy-lost|ip=192.168.43.9 class=1:100 rate=128kps|lost" "the device loss is recorded"
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_contains "$(cat "$STATE/data/qos.events")" "device|device-policy-lost|ip=192.168.43.9 class=1:100 rate=128kps|restored" "the device event is cleared once the filter is back"

# The upload police filter disappears: reconcile restores it and records
# the loss; the next tick clears it.
run_script qos_engine.sh apply-global-up 512 wlan1 >/dev/null 2>&1
rm -f "$TC_STATE/ingressfilters.wlan1"
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_contains "$(cat "$TC_STATE/ingressfilters.wlan1")" "police rate 512Kbit" "lost upload filter is restored"
assert_contains "$(cat "$STATE/data/qos.events")" "upload|upload-policy-lost|iface=wlan1 rate=512kps|lost" "the upload loss is recorded"
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_contains "$(cat "$STATE/data/qos.events")" "upload|upload-policy-lost|iface=wlan1 rate=512kps|restored" "the upload event is cleared once the filter is back"

# A repair that cannot happen (foreign root) records repair-failed once,
# not once per tick, and is cleared when the repair finally succeeds.
printf 'qdisc netem 8001: root refcnt 2 limit 1000 delay 100ms\n' > "$TC_STATE/qdisc.wlan1"
rm -f "$STATE/data/qos.owner" "$STATE/data/qos.events"
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_contains "$(cat "$STATE/data/qos.events")" "global|repair-failed|iface=wlan1 rate=512kps|lost" "a failed repair is recorded"
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_eq "$(wc -l < "$STATE/data/qos.events" | tr -d ' ')" "1" "a failed repair is not re-recorded on every tick"
rm -f "$TC_STATE/qdisc.wlan1"
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_contains "$(cat "$STATE/data/qos.events")" "global|root-changed|iface=wlan1 rate=512kps|lost" "the successful repair is recorded too"
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_contains "$(cat "$STATE/data/qos.events")" "global|repair-failed|iface=wlan1 rate=512kps|restored" "the failed repair is cleared once the limit is back"
assert_contains "$(cat "$STATE/data/qos.events")" "global|root-changed|iface=wlan1 rate=512kps|restored" "the successful repair is cleared too"

# Removing a limit deliberately clears its open event instead of leaving
# it unresolved forever.
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1
rm -f "$TC_STATE/qdisc.wlan1"
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_contains "$(cat "$STATE/data/qos.events")" "|lost" "a fresh loss is open before the removal"
run_script qos_engine.sh clear-global >/dev/null 2>&1
assert_not_contains "$(cat "$STATE/data/qos.events")" "|lost" "clearing the limit clears its open event"

# The events file stays bounded: with a cap of 3, five losses keep three.
rm -f "$STATE/data/qos.events"
i=1
while [ "$i" -le 5 ]; do
    run_script qos_engine.sh apply-global $((100 + i)) wlan1 >/dev/null 2>&1
    rm -f "$TC_STATE/qdisc.wlan1"
    ( SCGKEG_EVENTS_MAX=3; export SCGKEG_EVENTS_MAX; run_script qos_engine.sh reconcile >/dev/null 2>&1 )
    i=$((i + 1))
done
assert_eq "$(wc -l < "$STATE/data/qos.events" | tr -d ' ')" "3" "the events file is bounded to the newest entries"
assert_not_contains "$(cat "$STATE/data/qos.events")" "rate=101kps" "the oldest events are pruned away"
assert_contains "$(cat "$STATE/data/qos.events")" "rate=105kps" "the newest event is kept"

finish
