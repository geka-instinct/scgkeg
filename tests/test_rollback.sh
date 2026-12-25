#!/bin/sh
# PROOF: rollback-auto — a failed apply or connectivity test restores the previous policy and logs why
# PROOF: external-rules-safe — only SCGKEG's own rules are removed
# V2-N4 — connection protection & automatic rollback.
#
# The wrapper around the four applies (qos_guarded_apply) snapshots the
# previous policy, verifies the kernel rules by read-back, runs a real
# connectivity test, and rolls back to the previous policy on failure.
# The differential rule is the point: roll back only on baseline-pass
# -> after-fail; an inconclusive test NEVER rolls back, and a failed
# baseline commits with a warning (the test cannot tell a broken apply
# from a broken upstream). Emergency cleanup is manual only and removes
# just the module's own rules.
#
# The ping mock (tests/mocks/ping) answers for every target unless
# $PING_STATE/sequence scripts a verdict per invocation; the tc mock
# (tests/mocks/tc) fails class installs at the rate in
# $TC_STATE/fail-rate, or installs them at 1kbit when the rate is in
# $TC_STATE/wrong-rate, so a read-back verification fails.
. "$(dirname "$0")/lib.sh"

write_fixtures

# scgkeg_log / scgkeg_warn write to SCGKEG_LOG_FILE (tests/lib.sh sets it
# to $STATE/log/test.log); only timers.sh expire_log also mirrors into
# $STATE/log/scgkeg.log. Log assertions below read LOG.
LOG="$STATE/log/test.log"

# Fresh kernel + policy state for one case: no leftover tc state, no
# policy files, no settings, no scripted ping verdicts, a gateway the
# connectivity test can resolve, and one REACHABLE client whose row
# names no interface, so the T2 check runs for any trigger interface.
# The log is truncated too, so "log contains X" assertions are per-case.
reset_env() {
    rm -rf "$TC_STATE" "$STATE/data" "$STATE/config/settings.conf"
    mkdir -p "$TC_STATE" "$STATE/data" "$STATE/config" "$STATE/log"
    rm -f "$PING_STATE/sequence" "$PING_STATE/usage-error" "$PING_STATE/hang"
    rm -f "$TC_STATE/wrong-rate" "$TC_STATE/fail-rate" "$TC_STATE/fail-ipv6"
    : > "$STATE/log/scgkeg.log" 2>/dev/null || true
    : > "$LOG" 2>/dev/null || true
    printf 'default via 192.168.1.1 dev wlan0 proto dhcp metric 600\n' > "$FIXTURE/routes.all"
    printf '192.168.43.5|aa:bb:cc:dd:ee:01|REACHABLE||\n' > "$STATE/data/clients.snapshot"
}

# One verdict per line (pass|fail|inconclusive); each ping invocation
# consumes the first line. A failing check costs two lines (the attempt
# plus its one retry); a passing check costs one.
ping_seq() {
    : > "$PING_STATE/sequence"
    for verdict in "$@"; do printf '%s\n' "$verdict" >> "$PING_STATE/sequence"; done
}

# Mutating tc calls only (replace/add/del): what reconcile must not do
# after a rollback, and what proves a rollback restored the kernel.
calls() {
    grep -cE ' (replace|add|del) ' "$TC_STATE/calls" 2>/dev/null || true
}

# One --- section of data/qos.snapshot, without its marker line.
snap_section() {
    awk -v sec="--- $1" '$0 == sec { on = 1; next } /^--- / { if (on) exit; on = 0 } on { print }' \
        "$STATE/data/qos.snapshot" 2>/dev/null
}

rollback_lines() {
    grep -c '' "$STATE/data/qos.rollback.log" 2>/dev/null || true
}

# Minimal snapshot: no policy anywhere (every section ABSENT) except the
# owner section naming wlan1, so the cross-interface sweep steps (1-2)
# see this interface as the snapshot's own and do not fire on it.
snap_no_policy() {
    {
        printf '# SCGKEG pre-apply snapshot — test fixture\n'
        printf 'epoch=1\n'
        printf 'trigger=%s\n' "$1"
        printf 'iface=wlan1\n'
        printf 'requested=256\n'
        for snap_section in global.conf qos.devices global.up.conf qos.devices.up device.bind; do
            printf '%s\n' "--- $snap_section"
            printf 'ABSENT\n'
        done
        printf '%s\n' '--- qos.owner'
        printf 'iface=wlan1\n'
        printf '%s\n' '--- qos.owner.up'
        printf 'ABSENT\n'
        printf '%s\n' '--- kernel'
    } > "$STATE/data/qos.snapshot"
}

# --- M0: a successful apply does not roll back ---------------------------
reset_env
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1 && pass "M0 first apply succeeds" || fail "M0 first apply failed"
run_script qos_engine.sh apply-global 1024 wlan1 >/dev/null 2>&1 && pass "M0 second apply succeeds" || fail "M0 second apply failed"
[ ! -f "$STATE/data/qos.rollback.log" ] && pass "M0 no rollback log after successful applies" || fail "M0 rollback log exists after successful applies"
assert_contains "$(snap_section global.conf)" "LIMIT_KPS=512" "M0 snapshot holds the first policy (512), not the new one"
assert_contains "$(cat "$TC_STATE/classes.wlan1")" "rate 1024Kbit" "M0 live classes carry the new rate"

# --- M1: kernel-verification failure restores the previous policy --------
reset_env
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1 || fail "M1 setup apply failed"
cp "$STATE/data/global.conf" "$TMP/saved-global.conf"
cp "$STATE/data/qos.owner" "$TMP/saved-owner" 2>/dev/null || true
printf '1024' > "$TC_STATE/wrong-rate"
run_script qos_engine.sh apply-global 1024 wlan1 >/dev/null 2>&1 && fail "M1 apply with the wrong rate succeeded" || pass "M1 apply with the wrong rate fails"
assert_contains "$(cat "$TC_STATE/classes.wlan1")" "rate 512Kbit" "M1 live classes still carry 512"
assert_contains "$(cat "$STATE/data/global.conf")" "LIMIT_KPS=512" "M1 global.conf restored to 512"
# The restore's internal apply re-stamps TS (the "last written" time), so
# byte-identical is the wrong bar: the policy content must match the saved
# copy exactly, TS line aside.
grep -v '^TS=' "$STATE/data/global.conf" > "$TMP/restored-no-ts"
grep -v '^TS=' "$TMP/saved-global.conf" > "$TMP/saved-no-ts"
cmp -s "$TMP/restored-no-ts" "$TMP/saved-no-ts" && pass "M1 global.conf content identical to the saved copy (TS aside)" || fail "M1 global.conf content differs from the saved copy"
cmp -s "$STATE/data/qos.owner" "$TMP/saved-owner" && pass "M1 owner record byte-identical to the saved copy" || fail "M1 owner record differs from the saved copy"
assert_eq "$(rollback_lines)" "1" "M1 exactly one rollback log line"
assert_contains "$(cat "$STATE/data/qos.rollback.log")" "kernel verification failed" "M1 rollback log names the trigger"
tail -n 1 "$STATE/data/qos.rollback.log" | grep -q '|1$' && pass "M1 rollback log records restore_ok=1" || fail "M1 rollback log does not record restore_ok=1"
assert_contains "$(cat "$STATE/data/qos.error")" "rolled back" "M1 qos.error records the rollback"

# --- M2: baseline-pass -> after-fail rolls back ---------------------------
reset_env
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1 || fail "M2 setup apply failed"
# Baseline T1 pass, T2 pass; after T1 fail + retry fail, T2 pass.
ping_seq pass pass fail fail pass
run_script qos_engine.sh apply-global 1024 wlan1 >/dev/null 2>&1 && fail "M2 apply succeeded despite the post-apply connectivity failure" || pass "M2 apply fails when connectivity breaks after it"
assert_contains "$(cat "$TC_STATE/classes.wlan1")" "rate 512Kbit" "M2 live classes still carry 512"
assert_contains "$(cat "$STATE/data/global.conf")" "LIMIT_KPS=512" "M2 global.conf restored to 512"
assert_contains "$(cat "$LOG")" "baseline=pass after=fail restore_ok=1" "M2 rollback log line records baseline pass, after fail"
grep -q '|pass|fail|1$' "$STATE/data/qos.rollback.log" && pass "M2 structured log line has baseline pass, after fail, restore_ok 1" || fail "M2 structured log line is wrong: $(cat "$STATE/data/qos.rollback.log" 2>/dev/null)"
assert_contains "$(cat "$STATE/data/qos.error")" "connectivity" "M2 qos.error names the connectivity failure"

# --- M3: baseline-fail commits with a warning, no rollback ----------------
reset_env
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1 || fail "M3 setup apply failed"
# Baseline T1 fail + retry fail, T2 pass; after the same: the test cannot
# tell a broken apply from a broken upstream, so the policy stays.
ping_seq fail fail pass fail fail pass
run_script qos_engine.sh apply-global 1024 wlan1 >/dev/null 2>&1 && pass "M3 apply succeeds when the baseline also fails" || fail "M3 apply failed though the baseline also failed"
assert_contains "$(cat "$TC_STATE/classes.wlan1")" "rate 1024Kbit" "M3 live classes carry the new rate"
assert_contains "$(cat "$STATE/data/global.conf")" "LIMIT_KPS=1024" "M3 global.conf carries the new rate"
[ ! -f "$STATE/data/qos.rollback.log" ] && pass "M3 no rollback when the baseline also fails" || fail "M3 rolled back though the baseline also failed"
assert_contains "$(cat "$LOG")" "baseline also failed" "M3 warning explains why the new policy stays"

# --- M4: inconclusive test (no REACHABLE client) never rolls back ---------
reset_env
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1 || fail "M4 setup apply failed"
rm -f "$STATE/data/clients.snapshot"
ping_seq pass pass
run_script qos_engine.sh apply-global 1024 wlan1 >/dev/null 2>&1 && pass "M4 apply succeeds when the test is inconclusive" || fail "M4 apply failed on an inconclusive test"
assert_contains "$(cat "$TC_STATE/classes.wlan1")" "rate 1024Kbit" "M4 live classes carry the new rate"
[ ! -f "$STATE/data/qos.rollback.log" ] && pass "M4 no rollback on an inconclusive test" || fail "M4 rolled back on an inconclusive test"
assert_contains "$(cat "$LOG")" "inconclusive" "M4 warning records the inconclusive test"

# --- M5: emergency cleanup removes only the module's own rules -----------
reset_env
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan1"
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1 || fail "M5 global apply failed"
run_script qos_engine.sh apply-device 192.168.43.5 256 wlan1 >/dev/null 2>&1 || fail "M5 device apply failed"
run_script qos_engine.sh apply-device-up 192.168.43.6 128 wlan1 >/dev/null 2>&1 || fail "M5 device upload apply failed"
# Foreign rules the cleanup must never touch: a netem root on the other
# interface, and a police filter at the module's global prio 999 that the
# module never installed (no apply-global-up ran here).
printf 'qdisc netem 8001: root refcnt 2 limit 1000 delay 100ms\n' > "$TC_STATE/qdisc.wlan0"
printf 'filter parent ffff: protocol ip pref 999 u32 match u32 0x0 0x0 police rate 100Kbit burst 3000b drop flowid :1\n' >> "$TC_STATE/ingressfilters.wlan1"
out=$(run_script qos_engine.sh emergency-cleanup 2>&1) && pass "M5 emergency cleanup succeeds" || fail "M5 emergency cleanup failed"
[ ! -f "$TC_STATE/qdisc.wlan1" ] && pass "M5 owned root removed" || fail "M5 owned root survived cleanup"
[ ! -f "$TC_STATE/classes.wlan1" ] && pass "M5 owned classes removed" || fail "M5 owned classes survived cleanup"
for gone in global.conf qos.devices qos.devices.up qos.owner qos.owner.up; do
    [ ! -f "$STATE/data/$gone" ] && pass "M5 policy file $gone removed" || fail "M5 policy file $gone survived cleanup"
done
up_count=0; [ -f "$TC_STATE/ingressfilters.wlan1" ] && up_count=$(grep -c police "$TC_STATE/ingressfilters.wlan1" || true)
assert_eq "$up_count" "1" "M5 exactly one police filter remains: the foreign one"
assert_contains "$(cat "$TC_STATE/ingressfilters.wlan1")" "100Kbit" "M5 foreign filter at prio 999 left untouched"
assert_contains "$(cat "$TC_STATE/qdisc.wlan0")" "netem" "M5 foreign netem root left untouched"
assert_contains "$(cat "$TC_STATE/ingress.wlan1")" "clsact" "M5 shared clsact qdisc still present"
assert_contains "$out" "Left in place" "M5 output reports the foreign filter left in place"
grep -q 'emergency-cleanup' "$STATE/data/qos.rollback.log" && pass "M5 cleanup recorded in the rollback log" || fail "M5 cleanup not recorded in the rollback log"
tail -n 1 "$STATE/data/qos.rollback.log" | grep -q '|1$' && pass "M5 cleanup log line records restore_ok=1" || fail "M5 cleanup log line does not record restore_ok=1"
run_script qos_engine.sh emergency-cleanup >/dev/null 2>&1 && pass "M5 second cleanup is a no-op success" || fail "M5 second cleanup failed"

# --- M6: rollback does not corrupt the timer's previous -------------------
reset_env
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1 || fail "M6 setup apply failed"
now=$(date +%s)
printf 'global|global|%s|restore|512\n' "$((now + 3600))" > "$STATE/data/timers.conf"
cp "$STATE/data/timers.conf" "$TMP/saved-timers.conf"
printf '1024' > "$TC_STATE/wrong-rate"
run_script qos_engine.sh apply-global 1024 wlan1 >/dev/null 2>&1 && fail "M6 phase 1 apply succeeded" || pass "M6 phase 1 apply fails"
cmp -s "$STATE/data/timers.conf" "$TMP/saved-timers.conf" && pass "M6 phase 1 timer record untouched by the rollback" || fail "M6 phase 1 timer record changed by the rollback"
assert_contains "$(cat "$TC_STATE/classes.wlan1")" "rate 512Kbit" "M6 phase 1 live classes still carry 512"
# Phase 2: a timer set while the first runs carries a divergent previous
# (256). The rollback still restores the snapshot's live previous (512);
# the timer record keeps its own previous for when it expires.
printf 'global|global|%s|restore|256\n' "$((now + 3600))" > "$STATE/data/timers.conf"
run_script qos_engine.sh apply-global 1024 wlan1 >/dev/null 2>&1 && fail "M6 phase 2 apply succeeded" || pass "M6 phase 2 apply fails"
assert_contains "$(cat "$TC_STATE/classes.wlan1")" "rate 512Kbit" "M6 phase 2 rollback restores the snapshot rate, not the timer previous"
assert_contains "$(cat "$STATE/data/timers.conf")" "|restore|256" "M6 phase 2 timer previous stays 256"
# Phase 3: the timer still expires normally afterwards.
printf 'global|global|%s|restore|512\n' "$((now - 10))" > "$STATE/data/timers.conf"
run_script timers.sh tick >/dev/null 2>&1 && pass "M6 phase 3 tick succeeds" || fail "M6 phase 3 tick failed"
grep -q '^global|global|' "$STATE/data/timers.conf" 2>/dev/null && fail "M6 phase 3 timer record survived expiry" || pass "M6 phase 3 timer record dropped after expiry"
assert_contains "$(cat "$STATE/data/global.conf")" "LIMIT_KPS=512" "M6 phase 3 global still 512 after expiry"
assert_contains "$(cat "$STATE/log/scgkeg.log")" "timer expired: global limit restored to 512kbit/s" "M6 phase 3 expiry logged the restore"

# --- M7: rollback does not fight the supervisor ---------------------------
reset_env
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1 || fail "M7 setup apply failed"
ping_seq pass pass fail fail pass
run_script qos_engine.sh apply-global 1024 wlan1 >/dev/null 2>&1 && fail "M7 apply succeeded" || pass "M7 apply fails and rolls back"
before=$(calls)
: > "$LOG"
run_script qos_engine.sh reconcile >/dev/null 2>&1 && pass "M7 reconcile succeeds" || fail "M7 reconcile failed"
assert_eq "$(calls)" "$before" "M7 reconcile issues no mutating tc call after a rollback"
assert_not_contains "$(cat "$LOG")" "qos repaired" "M7 reconcile reports no repair after a rollback"

# --- M8: ten repeated applies leave exactly one node at the latest rate ---
reset_env
rate=100
while [ "$rate" -le 1000 ]; do
    run_script qos_engine.sh apply-global "$rate" wlan1 >/dev/null 2>&1 || fail "M8 apply $rate failed"
    rate=$((rate + 100))
done
assert_eq "$(grep -c 'rate 1000Kbit' "$TC_STATE/classes.wlan1" 2>/dev/null || true)" "2" "M8 exactly two classes at the latest rate"
assert_eq "$(grep -c '' "$TC_STATE/classes.wlan1" 2>/dev/null || true)" "2" "M8 exactly two class lines, no duplicates"
assert_contains "$(snap_section global.conf)" "LIMIT_KPS=900" "M8 snapshot holds the 9th policy (900), not the first"
[ ! -f "$STATE/data/qos.rollback.log" ] && pass "M8 no rollback across ten clean applies" || fail "M8 rolled back during clean applies"

# --- M9: a failed restore fails open, loudly, and the next tick retries ---
reset_env
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1 || fail "M9 setup apply failed"
printf '1024' > "$TC_STATE/wrong-rate"
printf '512' > "$TC_STATE/fail-rate"
run_script qos_engine.sh apply-global 1024 wlan1 >/dev/null 2>&1 && fail "M9 apply succeeded" || pass "M9 apply fails"
# A failed restore no longer hands back unlimited bandwidth: the rules in
# the kernel are coherent (a 512 htb tree), so they stay and the user keeps
# the limit they had. Only a limit that cannot exist is removed.
# The failed apply leaves the kernel with no owned root. The rollback must
# read that from the kernel and say so: no limit is in place. It must not
# claim the limits "in place" were kept — there are none — and it must not
# remove anything further.
[ ! -f "$TC_STATE/qdisc.wlan1" ] && pass "M9 the kernel holds no owned root after the failed apply" || fail "M9 the kernel still holds a root the failed apply should have removed"
assert_contains "$(cat "$STATE/data/qos.error")" "the limit is not in place: nothing was restored and nothing was removed" "M9 qos.error says no limit is in place, in those words"
assert_not_contains "$(cat "$STATE/data/qos.error")" "the kernel still holds the limits" "M9 qos.error does not claim a limit is in place when the kernel holds none"
assert_not_contains "$(cat "$STATE/data/qos.error")" "limit removed to keep" "M9 qos.error does not claim a limit was removed when none was"
tail -n 1 "$STATE/data/qos.rollback.log" | grep -q '|none-in-place$' && pass "M9 rollback log records none-in-place" || fail "M9 rollback log does not record none-in-place: $(tail -n 1 "$STATE/data/qos.rollback.log")"
assert_contains "$(cat "$STATE/data/global.conf")" "LIMIT_KPS=512" "M9 policy files keep describing the previous policy"
rm -f "$TC_STATE/wrong-rate" "$TC_STATE/fail-rate"
run_script qos_engine.sh reconcile >/dev/null 2>&1 && pass "M9 reconcile succeeds" || fail "M9 reconcile failed"
assert_contains "$(cat "$TC_STATE/qdisc.wlan1")" "htb" "M9 next tick re-installs the htb root"
assert_contains "$(cat "$TC_STATE/classes.wlan1")" "rate 512Kbit" "M9 next tick restores the 512 classes"

# --- M10: the snapshot predates the previous-interface cleanup ------------
reset_env
printf '32: wlan2: <BROADCAST,UP>\n' >> "$FIXTURE/links"
run_script qos_engine.sh apply-global 256 wlan0 >/dev/null 2>&1 || fail "M10 first apply on wlan0 failed"
assert_contains "$(cat "$TC_STATE/qdisc.wlan0")" "htb" "M10 htb root installed on wlan0"
printf '512' > "$TC_STATE/wrong-rate"
run_script qos_engine.sh apply-global 512 wlan2 >/dev/null 2>&1 && fail "M10 apply on wlan2 succeeded" || pass "M10 apply on wlan2 fails"
assert_contains "$(snap_section global.conf)" "IFACE=wlan0" "M10 snapshot names the previous interface wlan0"
assert_contains "$(snap_section global.conf)" "LIMIT_KPS=256" "M10 snapshot holds the previous rate 256"
assert_contains "$(cat "$TC_STATE/qdisc.wlan0")" "htb" "M10 htb root restored on wlan0"
assert_contains "$(cat "$TC_STATE/classes.wlan0")" "rate 256Kbit" "M10 classes restored to 256 on wlan0"
assert_contains "$(cat "$STATE/data/global.conf")" "IFACE=wlan0" "M10 global.conf back on wlan0"
[ ! -f "$TC_STATE/qdisc.wlan2" ] && pass "M10 the new root on wlan2 is swept away" || fail "M10 a root remains on wlan2"
tail -n 1 "$STATE/data/qos.rollback.log" | grep -q '|1$' && pass "M10 rollback log records restore_ok=1" || fail "M10 rollback log does not record restore_ok=1"

# --- M11: no ping degrades to kernel-verification-only rollback -----------
reset_env
out=$(export SCGKEG_PING=/nonexistent/ping; run_script qos_engine.sh apply-global 512 wlan1 2>&1) && pass "M11 apply succeeds without ping" || fail "M11 apply failed without ping"
assert_contains "$(cat "$LOG")" "inconclusive" "M11 log records the inconclusive connectivity test"
doc=$(export SCGKEG_PING=/nonexistent/ping; run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "FAIL connectivity-test" "M11 doctor reports the connectivity test as failed"
printf '1024' > "$TC_STATE/wrong-rate"
out=$(export SCGKEG_PING=/nonexistent/ping; run_script qos_engine.sh apply-global 1024 wlan1 2>&1) && fail "M11 apply with the wrong rate succeeded" || pass "M11 kernel failure still fails without ping"
assert_contains "$(cat "$TC_STATE/classes.wlan1")" "rate 512Kbit" "M11 kernel-verification rollback still restores 512 without ping"
tail -n 1 "$STATE/data/qos.rollback.log" | grep -q '|1$' && pass "M11 rollback log records restore_ok=1" || fail "M11 rollback log does not record restore_ok=1"

# --- M12: rollback_auto=0 disables rollback -------------------------------
reset_env
mkdir -p "$STATE/config"
printf 'rollback_auto=0\n' > "$STATE/config/settings.conf"
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1 || fail "M12 setup apply failed"
printf '1024' > "$TC_STATE/wrong-rate"
run_script qos_engine.sh apply-global 1024 wlan1 >/dev/null 2>&1 && fail "M12 apply with the wrong rate succeeded" || pass "M12 apply with the wrong rate fails"
# 3.5 layer 1: the failed apply itself deletes the root before returning,
# so the half-installed classes are gone even though no rollback ran.
# What proves rollback_auto=0 here is the missing rollback log below.
[ ! -f "$TC_STATE/qdisc.wlan1" ] && pass "M12 failed apply leaves no root (layer 1 deleted it)" || fail "M12 failed apply left a root behind"
[ ! -f "$STATE/data/qos.rollback.log" ] && pass "M12 no rollback log when rollback_auto=0" || fail "M12 rolled back despite rollback_auto=0"
assert_contains "$(cat "$STATE/data/qos.error")" "verification failed" "M12 qos.error keeps the verification failure"

# --- M13: a refusal before any mutation does not roll back ----------------
reset_env
printf 'qdisc netem 8001: root refcnt 2 limit 1000 delay 100ms\n' > "$TC_STATE/qdisc.wlan1"
rm -f "$STATE/data/qos.owner"
out=$(run_script qos_engine.sh apply-global 512 wlan1 2>&1) && fail "M13 foreign qdisc was replaced" || pass "M13 foreign qdisc refused"
assert_contains "$out" "foreign" "M13 refusal names the reason"
assert_contains "$(cat "$TC_STATE/qdisc.wlan1")" "netem" "M13 foreign qdisc left untouched"
[ ! -f "$STATE/data/qos.rollback.log" ] && pass "M13 no rollback for a refusal before any mutation" || fail "M13 rolled back though nothing changed"

# --- M14: sweep step 5 removes a same-interface global-upload orphan -----
# Layer 1 makes the end-to-end path untestable (a failed guarded apply
# leaves post_up == pre_up), so step 5 is tested directly: plant an IPv6
# node at 999 with no policy/owner files, craft a snapshot with
# global.up.conf ABSENT and markers pre_up=0, post_up=1, and call the
# sweep with trigger apply-global-up. The IPv6 plant is deliberate:
# step 2 deletes ip only, so an IPv4-only plant would prove nothing
# about step 5.
reset_env
snap_no_policy apply-global-up
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan1"
printf 'filter parent ffff: protocol ipv6 pref 999 u32 match ip6 src ::/128 police rate 256Kbit burst 3000b drop flowid :1\n' > "$TC_STATE/ingressfilters.wlan1"
run_script qos_engine.sh rollback-sweep apply-global-up wlan1 "" 1 "" "" 999 0 1 "" 0 0 >/dev/null 2>&1
up6_count=0; [ -f "$TC_STATE/ingressfilters.wlan1" ] && up6_count=$(grep -c "protocol ipv6 pref 999" "$TC_STATE/ingressfilters.wlan1" || true)
assert_eq "$up6_count" "0" "M14 sweep step 5 removes the orphaned IPv6 node at pref 999"
assert_contains "$(cat "$LOG")" "orphaned upload police filter" "M14 sweep log names step 5 (not step 2)"
# Negative case (M5 protection): same plant, but the markers say the
# apply did not add a node (pre == post) — a foreign filter — so the
# sweep must leave it untouched.
reset_env
snap_no_policy apply-global-up
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan1"
printf 'filter parent ffff: protocol ipv6 pref 999 u32 match ip6 src ::/128 police rate 256Kbit burst 3000b drop flowid :1\n' > "$TC_STATE/ingressfilters.wlan1"
run_script qos_engine.sh rollback-sweep apply-global-up wlan1 "" 1 "" "" 999 1 1 "" 0 0 >/dev/null 2>&1
up6_count=0; [ -f "$TC_STATE/ingressfilters.wlan1" ] && up6_count=$(grep -c "protocol ipv6 pref 999" "$TC_STATE/ingressfilters.wlan1" || true)
assert_eq "$up6_count" "1" "M14 sweep leaves a foreign filter untouched when pre == post"
assert_not_contains "$(cat "$LOG")" "orphaned upload police filter" "M14 sweep does not log step 5 for a foreign filter"

# --- M15: sweep step 6 removes a same-interface download-root orphan ------
# Plant an htb root with no owner file, snapshot with global.conf ABSENT,
# and call the sweep with trigger apply-global and a root that appeared
# across the apply (pre != post). The snapshot's owner section names
# wlan1 so the cross-interface step 1 does not fire on it.
reset_env
snap_no_policy apply-global
printf 'qdisc htb 1: root refcnt 2 default 10 r2q 10\n' > "$TC_STATE/qdisc.wlan1"
run_script qos_engine.sh rollback-sweep apply-global wlan1 "" 1 "" "htb 1: root" "" 0 0 "" 0 0 >/dev/null 2>&1
[ -f "$TC_STATE/qdisc.wlan1" ] && fail "M15 sweep step 6 left the orphaned htb root behind" || pass "M15 sweep step 6 removes the orphaned htb root"
assert_contains "$(cat "$LOG")" "orphaned htb root" "M15 sweep log names step 6"
# Negative case: same plant, but an owner file exists — the root is
# owned, not an orphan, so the sweep must leave it untouched.
reset_env
snap_no_policy apply-global
printf 'qdisc htb 1: root refcnt 2 default 10 r2q 10\n' > "$TC_STATE/qdisc.wlan1"
printf 'iface=wlan1\nroot=1:\nkind=htb\n' > "$STATE/data/qos.owner"
run_script qos_engine.sh rollback-sweep apply-global wlan1 "" 1 "" "htb 1: root" "" 0 0 "" 0 0 >/dev/null 2>&1
assert_contains "$(cat "$TC_STATE/qdisc.wlan1")" "htb" "M15 sweep leaves an owned root untouched"
assert_not_contains "$(cat "$LOG")" "orphaned htb root" "M15 sweep does not log step 6 for an owned root"

# --- M16: fail-open is honest about an orphan at pref 999 -----------------
# Plant an orphan at 999 with no owner record and run fail-open: it must
# report that the rules could not be fully cleared (fo_ok=0), not claim
# success. Before the fix it reported success.
reset_env
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan1"
printf 'filter parent ffff: protocol ip pref 999 u32 match u32 0x0 0x0 police rate 256Kbit burst 3000b drop flowid :1\n' > "$TC_STATE/ingressfilters.wlan1"
out=$(run_script qos_engine.sh fail-open wlan1 "test orphan" 2>&1) && fail "M16 fail-open reported success with an orphan present" || pass "M16 fail-open reports failure with an orphan present"
assert_contains "$(cat "$LOG")" "could not be removed cleanly" "M16 the removal message names the uncleared rules"


# --- M17: a failed per-device upload apply leaves no node and no rollback ---
# Layer 1 (5.1) makes the end-to-end sweep path untestable: the wrong-rate
# marker makes the install land at 1kbit, so verification fails — but
# apply_device_up deletes the unverified filter itself before returning,
# so the guarded wrapper sees a kernel state identical to the pre-apply
# fingerprint (post_up == pre_up) and correctly does no rollback at all:
# no sweep runs, so step 4 is unreachable in this scenario, and no
# rollback log is written. Step-4 coverage lives in M18/M19 (direct
# rollback-sweep calls). The second apply, with the marker disarmed,
# must then succeed with exactly one node at prio 10 at 128Kbit.
reset_env
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan1"
printf '128' > "$TC_STATE/wrong-rate"
run_script qos_engine.sh apply-device-up 10.0.0.5 128 wlan1 >/dev/null 2>&1 && fail "M17 apply-device-up with the wrong rate succeeded" || pass "M17 apply-device-up fails when verification fails"
assert_eq "$(grep -c "pref 10" "$TC_STATE/ingressfilters.wlan1")" "0" "M17 no node remains at prio 10"
assert_contains "$(cat "$LOG")" "apply failed but the kernel state is unchanged; nothing to roll back" "M17 log says the kernel state is unchanged"
assert_not_contains "$(cat "$LOG")" "removed the apply's unrecorded upload filter for 10.0.0.5" "M17 no step-4 sweep ran"
[ ! -f "$STATE/data/qos.rollback.log" ] && pass "M17 no rollback log when the kernel state is unchanged" || fail "M17 a rollback was logged though the kernel state was unchanged"
rm -f "$TC_STATE/wrong-rate"
run_script qos_engine.sh apply-device-up 10.0.0.5 128 wlan1 >/dev/null 2>&1 || fail "M17 second apply-device-up failed"
assert_eq "$(grep -c "pref 10" "$TC_STATE/ingressfilters.wlan1")" "1" "M17 second apply leaves exactly one node at prio 10"
assert_contains "$(cat "$TC_STATE/ingressfilters.wlan1")" "police rate 128Kbit" "M17 second apply node carries 128Kbit"

# --- M18: the sweep's step 4 must not touch a neighbour --------------------
# A stale node for the same device at another prio, and a foreign node at
# the apply's prio with no src match, both survive a direct sweep for
# 10.0.0.5 at prio 10 — the match is exact-field, prio-constrained and
# block-tracked (P1-5), so neither node qualifies.
reset_env
snap_no_policy apply-device-up
printf '%s\n' 'filter parent ffff: protocol ip pref 11 u32 match ip src 10.0.0.5/32 police rate 128Kbit burst 3000b drop flowid :1' 'filter parent ffff: protocol ip pref 10 u32 match u32 0x0 0x0 police rate 256Kbit burst 3000b drop flowid :1' > "$TC_STATE/ingressfilters.wlan1"
run_script qos_engine.sh rollback-sweep apply-device-up wlan1 10.0.0.5 1 "" "" 10 0 1 "" 0 0 >/dev/null 2>&1
assert_eq "$(grep -c "pref 10" "$TC_STATE/ingressfilters.wlan1")" "1" "M18 foreign node at prio 10 survives"
assert_eq "$(grep -c "pref 11" "$TC_STATE/ingressfilters.wlan1")" "1" "M18 stale 10.0.0.5 node at prio 11 survives"
assert_not_contains "$(cat "$LOG")" "removed the apply's unrecorded upload filter for 10.0.0.5" "M18 no step-4 delete is logged"
# Second half: a live node for a NEIGHBOUR address (10.0.0.10) at prio 11
# must survive a sweep for 10.0.0.1 at prio 10. The node is planted in
# the hex print form real tc produces (match <hex>/ffffffff at 12), so
# the old substring `src 10.0.0.1` matches nothing and this half passes
# before the fix too — it is a regression guard, not a pre-fix failure.
reset_env
snap_no_policy apply-device-up
printf '%s\n' 'filter parent ffff: protocol ip pref 11 u32 match 0a00000a/ffffffff at 12 police rate 128Kbit burst 3000b drop flowid :1' > "$TC_STATE/ingressfilters.wlan1"
run_script qos_engine.sh rollback-sweep apply-device-up wlan1 10.0.0.1 1 "" "" 10 0 1 "" 0 0 >/dev/null 2>&1
assert_eq "$(grep -c "pref 11" "$TC_STATE/ingressfilters.wlan1")" "1" "M18 10.0.0.10 node at prio 11 survives"
assert_not_contains "$(cat "$LOG")" "removed the apply's unrecorded upload filter for 10.0.0.1" "M18 no step-4 delete is logged for the neighbour"

# M19's snapshot: like snap_no_policy, but the previous upload policy
# lived on wlan1 (global.up.conf IFACE=wlan1 LIMIT_KPS=256, qos.owner.up
# iface=wlan1), so a sweep for an apply on wlan2 takes the step-2
# cross-interface branch.
snap_prev_up_wlan1() {
    {
        printf '# SCGKEG pre-apply snapshot — test fixture\n'
        printf 'epoch=1\n'
        printf 'trigger=%s\n' "apply-device-up"
        printf 'iface=wlan2\n'
        printf 'requested=128\n'
        printf '%s\n' '--- global.conf'
        printf 'ABSENT\n'
        printf '%s\n' '--- qos.devices'
        printf 'ABSENT\n'
        printf '%s\n' '--- global.up.conf'
        printf 'IFACE=wlan1\n'
        printf 'LIMIT_KPS=256\n'
        printf '%s\n' '--- qos.devices.up'
        printf 'ABSENT\n'
        printf '%s\n' '--- device.bind'
        printf 'ABSENT\n'
        printf '%s\n' '--- qos.owner'
        printf 'iface=wlan1\n'
        printf '%s\n' '--- qos.owner.up'
        printf 'iface=wlan1\n'
        printf '%s\n' '--- kernel'
    } > "$STATE/data/qos.snapshot"
}
# --- M19: the sweep's step 2 deletes both protocols on a cross-interface apply
# The snapshot names wlan1 as the previous upload interface; the apply
# ran on wlan2, so the step-2 branch must delete the apply's node there.
reset_env
snap_prev_up_wlan1
printf '32: wlan2: <BROADCAST,UP>\n' >> "$FIXTURE/links"
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan2"
printf '%s\n' 'filter parent ffff: protocol ip pref 10 u32 match ip src 10.0.0.5/32 police rate 128Kbit burst 3000b drop flowid :1' > "$TC_STATE/ingressfilters.wlan2"
run_script qos_engine.sh rollback-sweep apply-device-up wlan2 10.0.0.5 1 "" "" 10 0 1 "" 0 0 >/dev/null 2>&1
assert_eq "$(grep -c "pref 10" "$TC_STATE/ingressfilters.wlan2")" "0" "M19 no node remains at prio 10 on wlan2"
assert_contains "$(cat "$LOG")" "removed the apply's upload filter for 10.0.0.5 from wlan2" "M19 sweep log names the step-2 delete"
# IPv6-sibling half: both protocols at prio 10 must go — the sweep
# deletes the whole pref (del_pref), not just the IPv4 node the match
# found. Before the fix the step-2 delete named only `ip`, so the IPv6
# sibling survived.
reset_env
snap_prev_up_wlan1
printf '32: wlan2: <BROADCAST,UP>\n' >> "$FIXTURE/links"
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan2"
printf '%s\n' 'filter parent ffff: protocol ip pref 10 u32 match ip src 10.0.0.5/32 police rate 128Kbit burst 3000b drop flowid :1' 'filter parent ffff: protocol ipv6 pref 10 u32 match ip6 src 2001:db8::5/128 police rate 128Kbit burst 3000b drop flowid :1' > "$TC_STATE/ingressfilters.wlan2"
run_script qos_engine.sh rollback-sweep apply-device-up wlan2 10.0.0.5 1 "" "" 10 0 1 "" 0 0 >/dev/null 2>&1
assert_eq "$(grep -c "pref 10" "$TC_STATE/ingressfilters.wlan2")" "0" "M19 both protocols at prio 10 are gone"
assert_eq "$(grep -c "protocol ipv6" "$TC_STATE/ingressfilters.wlan2")" "0" "M19 IPv6 sibling at prio 10 is gone"
assert_contains "$(cat "$LOG")" "removed the apply's upload filter for 10.0.0.5 from wlan2" "M19 sweep log names the step-2 delete"
# Negative case: the same plant, but the markers show the apply added
# nothing (pre_up=1, post_up=1) — the sweep must not fire at all.
reset_env
snap_prev_up_wlan1
printf '32: wlan2: <BROADCAST,UP>\n' >> "$FIXTURE/links"
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan2"
printf '%s\n' 'filter parent ffff: protocol ip pref 10 u32 match ip src 10.0.0.5/32 police rate 128Kbit burst 3000b drop flowid :1' 'filter parent ffff: protocol ipv6 pref 10 u32 match ip6 src 2001:db8::5/128 police rate 128Kbit burst 3000b drop flowid :1' > "$TC_STATE/ingressfilters.wlan2"
run_script qos_engine.sh rollback-sweep apply-device-up wlan2 10.0.0.5 1 "" "" 10 1 1 "" 0 0 >/dev/null 2>&1
assert_eq "$(grep -c "pref 10" "$TC_STATE/ingressfilters.wlan2")" "2" "M19 both nodes survive when the markers show no change"
assert_not_contains "$(cat "$LOG")" "removed the apply's upload filter for 10.0.0.5 from wlan2" "M19 no step-2 delete is logged"

# --- M20: a lost IPv6 catch-all is a partial restore, not a fail-open -----
# The live-check verifies the global catch-all in both protocols. With the
# IPv6 node deleted and fail-ipv6 blocking its reinstall, the restore cannot
# bring that node back. The verdict must be honest and it must not cost the
# user the limit they still have: every IPv4 rule stays exactly as it is,
# the rollback reports restore_ok=partial, and it never takes the fail-open
# branch (which would clear the IPv4 catch-all the device is still using).
# Before commit 5 the live-check passed on IPv4 alone and falsely certified
# restore_ok=1; the first fix then failed open instead, which deleted the
# working IPv4 cap. This test pins the third, correct outcome.
# The rollback is driven the M2 way (baseline passes, the post-apply
# connectivity test fails), so the restore is exercised.
reset_env
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan1"
run_script qos_engine.sh apply-global-up 256 wlan1 >/dev/null 2>&1 || fail "M20 setup apply-global-up failed"
up6_count=0; [ -f "$TC_STATE/ingressfilters.wlan1" ] && up6_count=$(grep -c "protocol ipv6 .*police" "$TC_STATE/ingressfilters.wlan1" || true)
assert_eq "$up6_count" "1" "M20 IPv6 catch-all installed before the loss"
grep -v "protocol ipv6" "$TC_STATE/ingressfilters.wlan1" > "$TC_STATE/ingressfilters.wlan1.tmp" && mv "$TC_STATE/ingressfilters.wlan1.tmp" "$TC_STATE/ingressfilters.wlan1"
up6_count=0; [ -f "$TC_STATE/ingressfilters.wlan1" ] && up6_count=$(grep -c "protocol ipv6 .*police" "$TC_STATE/ingressfilters.wlan1" || true)
assert_eq "$up6_count" "0" "M20 IPv6 catch-all is gone before the rollback"
: > "$TC_STATE/fail-ipv6"
# Baseline T1 pass, T2 pass; after T1 fail + retry fail, T2 pass.
ping_seq pass pass fail fail pass
run_script qos_engine.sh apply-device-up 10.0.0.5 128 wlan1 >/dev/null 2>&1 && fail "M20 apply-device-up succeeded despite the post-apply connectivity failure" || pass "M20 apply-device-up fails when connectivity breaks after it"
assert_eq "$(rollback_lines)" "1" "M20 exactly one rollback log line"
assert_contains "$(cat "$LOG")" "baseline=pass after=fail restore_ok=partial partial=global(upload,v6)" "M20 the rollback reports a partial restore and names what is missing"
grep -q '|pass|fail|partial$' "$STATE/data/qos.rollback.log" && pass "M20 structured log line ends in partial" || fail "M20 structured log line is wrong: $(cat "$STATE/data/qos.rollback.log")"
assert_contains "$(cat "$STATE/data/qos.error")" "IPv6 coverage is partial (global(upload,v6))" "M20 qos.error records the partial restore"
assert_not_contains "$(cat "$LOG")" "fail open to no-limit" "M20 a v6 catch-all that cannot be reinstalled does not fail open"
assert_not_contains "$(cat "$STATE/data/qos.error")" "rollback failed" "M20 qos.error does not call the partial restore a failure"
up4_count=0; [ -f "$TC_STATE/ingressfilters.wlan1" ] && up4_count=$(grep -c "protocol ip .*pref 999 .*police rate 256Kbit" "$TC_STATE/ingressfilters.wlan1" || true)
assert_eq "$up4_count" "1" "M20 the IPv4 catch-all is still installed at the previous rate"
up6_count=0; [ -f "$TC_STATE/ingressfilters.wlan1" ] && up6_count=$(grep -c "protocol ipv6" "$TC_STATE/ingressfilters.wlan1" || true)
assert_eq "$up6_count" "0" "M20 IPv6 catch-all still missing after the partial restore"
pass "M20: a lost IPv6 catch-all restores IPv4 and reports partial, never fail-open"

# --- M21: a rollback with a per-device upload cap restores it, never fails open
# The snapshot's per-device rows must be matched against the device's own
# addresses: with the IPv4 address used as the IPv6 key the live state never
# matched, the rollback took the fail-open path, deleted every rule and left
# the device with no cap at all while logging "rollback failed" (review 3.3).
reset_env
run_script qos_engine.sh apply-device-up 192.168.43.5 128 wlan1 >/dev/null 2>&1 || fail "M21 setup apply-device-up failed"
dprio20=$(sed -n '1s/^[^|]*|[^|]*|\([^|]*\)|.*/\1/p' "$STATE/data/qos.devices.up")
[ -n "$dprio20" ] || fail "M21 no device upload record"
ping_seq pass pass fail fail pass
run_script qos_engine.sh apply-device-up 192.168.43.5 512 wlan1 >/dev/null 2>&1 && fail "M21 apply succeeded despite the post-apply connectivity failure" || pass "M21 apply fails when connectivity breaks after it"
assert_eq "$(grep -c "pref $dprio20" "$TC_STATE/ingressfilters.wlan1")" "1" "M21 the device cap survives the rollback as one node"
assert_contains "$(cat "$TC_STATE/ingressfilters.wlan1")" "police rate 128Kbit" "M21 the device cap is back at its old 128Kbit"
assert_contains "$(cat "$STATE/data/qos.devices.up")" "|128|" "M21 the device record is restored to 128"
assert_contains "$(cat "$LOG")" "restore_ok=1" "M21 the rollback restored the previous policy"
assert_not_contains "$(cat "$LOG")" "rollback failed" "M21 the rollback did not report a failure"
assert_not_contains "$(cat "$LOG")" "fail-open" "M21 the rollback did not fail open"
assert_not_contains "$(cat "$LOG")" "FAIL-OPEN" "M21 no fail-open marker in the log"

# --- M22: a rollback restores the device's IPv6 upload siblings ------------
# The snapshot records the device's v6 addresses (qos.devices.up.v6) but the
# restore only ever looked at the IPv4 node: with v4 already right and the v6
# sibling missing, the live-check failed, the rollback took the fail-open path
# and wiped the cap while the device file still said 128. Two silent failures
# ride on this: a device with no v6 node has its limit applied to v4 only with
# nothing telling the user, and a failed per-device apply clears the v6 filters
# together with the v4 rules.
reset_env
# A global upload policy exists, so the snapshot holds global.up.conf and the
# restore takes the apply_global_up path, which leaves the per-device filters
# alone: that is the case where a missing v6 sibling was never repaired.
run_script qos_engine.sh apply-global-up 512 wlan1 >/dev/null 2>&1 || fail "M22 setup apply-global-up failed"
printf '192.168.43.5|aa:bb:cc:dd:ee:01|REACHABLE||\n2001:db8::5|aa:bb:cc:dd:ee:01|REACHABLE|wlan1|ipv6\n' > "$STATE/data/clients.snapshot"
run_script qos_engine.sh apply-device-up 192.168.43.5 128 wlan1 >/dev/null 2>&1 || fail "M22 setup apply-device-up failed"
dprio22=$(sed -n '1s/^[^|]*|[^|]*|\([^|]*\)|.*/\1/p' "$STATE/data/qos.devices.up")
[ -n "$dprio22" ] || fail "M22 no device upload record"
assert_contains "$(cat "$STATE/data/qos.devices.up.v6")" "2001:0db8:0000:0000:0000:0000:0000:0005" "M22 the v6 address is recorded for the device"
assert_eq "$(grep -c "protocol ipv6 .*match ip6 src 2001:0db8:0000:0000:0000:0000:0000:0005/128 police rate 128Kbit" "$TC_STATE/ingressfilters.wlan1")" "1" "M22 the v6 sibling is installed at the device prio"
# The v6 node is lost (a failed v6 install, a tc flush); the IPv4 node stays.
grep -v "protocol ipv6" "$TC_STATE/ingressfilters.wlan1" > "$TC_STATE/ingressfilters.wlan1.tmp" && mv "$TC_STATE/ingressfilters.wlan1.tmp" "$TC_STATE/ingressfilters.wlan1"
assert_eq "$(grep -c "protocol ipv6" "$TC_STATE/ingressfilters.wlan1")" "0" "M22 the v6 sibling is gone before the rollback"
ping_seq pass pass fail fail pass
run_script qos_engine.sh apply-global-up 256 wlan1 >/dev/null 2>&1 && fail "M22 apply-global-up succeeded despite the post-apply connectivity failure" || pass "M22 apply-global-up fails when connectivity breaks after it"
assert_contains "$(cat "$TC_STATE/ingressfilters.wlan1")" "match ip6 src 2001:0db8:0000:0000:0000:0000:0000:0005/128 police rate 128Kbit" "M22 the rollback reinstalls the v6 sibling at the old 128Kbit"
assert_eq "$(grep -c "pref $dprio22" "$TC_STATE/ingressfilters.wlan1")" "2" "M22 the device prio holds the v4 node and the v6 sibling again"
assert_contains "$(cat "$LOG")" "restore_ok=1" "M22 the rollback restored the previous policy"
assert_not_contains "$(cat "$LOG")" "rollback failed" "M22 the rollback did not report a failure"
assert_not_contains "$(cat "$LOG")" "fail open to no-limit" "M22 the rollback did not fail open"
assert_not_contains "$(cat "$LOG")" "ABSENT" "M22 no ABSENT row is applied as a device address"
pass "M22: a missing IPv6 sibling is restored, not failed open"

# --- M24: a v6 node that cannot be reinstalled is partial, never a fail-open ---
# The snapshot records the device's v6 upload sibling. The restore runs on a
# kernel where the v6 install fails (fail-ipv6): apply_device_up_v6 installs
# nothing, records nothing and still exits 0, so the restore reads it as
# success. The live-check then demands the v6 node the snapshot recorded, gets
# a mismatch, and the rollback clears the IPv4 rules too (fail open to
# no-limit) — the limit disappears from a device that had one. A node that
# cannot be reinstalled is a partial-coverage fact, not a restore failure:
# keep the IPv4 rules, mark the device partial, and never fail open.
reset_env
run_script qos_engine.sh apply-global-up 512 wlan1 >/dev/null 2>&1 || fail "M24 setup apply-global-up failed"
printf '192.168.43.5|aa:bb:cc:dd:ee:01|REACHABLE||\n2001:db8::5|aa:bb:cc:dd:ee:01|REACHABLE|wlan1|ipv6\n' > "$STATE/data/clients.snapshot"
run_script qos_engine.sh apply-device-up 192.168.43.5 128 wlan1 >/dev/null 2>&1 || fail "M24 setup apply-device-up failed"
dprio24=$(sed -n '1s/^[^|]*|[^|]*|\([^|]*\)|.*/\1/p' "$STATE/data/qos.devices.up")
[ -n "$dprio24" ] || fail "M24 no device upload record"
assert_contains "$(cat "$STATE/data/qos.devices.up.v6")" "2001:0db8:0000:0000:0000:0000:0000:0005" "M24 the v6 address is recorded for the device"
# The v6 node is gone (a tc flush, a failed reinstall) and from here the
# kernel cannot install an IPv6 filter at all, so the restore cannot put the
# recorded sibling back: the snapshot says the policy had it, the kernel
# cannot have it.
grep -v "protocol ipv6" "$TC_STATE/ingressfilters.wlan1" > "$TC_STATE/ingressfilters.wlan1.tmp" && mv "$TC_STATE/ingressfilters.wlan1.tmp" "$TC_STATE/ingressfilters.wlan1"
assert_eq "$(grep -c "protocol ipv6" "$TC_STATE/ingressfilters.wlan1")" "0" "M24 the v6 sibling is gone before the rollback"
: > "$TC_STATE/fail-ipv6"
ping_seq pass pass fail fail pass
run_script qos_engine.sh apply-global-up 256 wlan1 >/dev/null 2>&1 && fail "M24 apply-global-up succeeded despite the post-apply connectivity failure" || pass "M24 apply-global-up fails when connectivity breaks after it"
assert_eq "$(grep -c "pref $dprio24" "$TC_STATE/ingressfilters.wlan1")" "1" "M24 the device prio still holds exactly its IPv4 node"
assert_contains "$(cat "$TC_STATE/ingressfilters.wlan1")" "match ip src 192.168.43.5/32 police rate 128Kbit" "M24 the IPv4 upload rule survives a v6 reinstall failure"
assert_not_contains "$(cat "$LOG")" "fail open to no-limit" "M24 a v6 node that cannot be reinstalled does not fail open"
assert_not_contains "$(cat "$LOG")" "restore_ok=1" "M24 a partial restore is not reported as restored"
assert_contains "$(cat "$LOG")" "restore_ok=partial" "M24 the rollback reports the partial restore"
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "WARN rollback-partial: the last rollback kept the IPv4 limits but could not reinstall the IPv6 upload filter for 192.168.43.5 (this kernel rejected an IPv6 filter). The IPv4 limit is active; IPv6 upload from that device is not limited" "M24 doctor says in words what a partial rollback means"
assert_not_contains "$doc" "FAIL rollback-partial" "M24 the partial rollback is a warning, not a failure"
pass "M24: a v6 node that cannot be reinstalled stays partial and keeps the IPv4 rules"

# --- M26: a recorded row whose interface is gone is named, not skipped ------
# A per-device upload row can outlive its interface (the hotspot moved, the
# device's row still names wlan1). The live-check skipped such a row with
# `continue` and still reported restore_ok=1 — a silent "restored" for a rule
# it never looked at — while the global branch failed the same condition and
# took the fail-open path. Neither is acceptable: the row cannot be verified,
# which is a named partial, and it never costs the rules that are still there.
reset_env
printf '192.168.43.5|aa:bb:cc:dd:ee:01|REACHABLE||\n2001:db8::5|aa:bb:cc:dd:ee:01|REACHABLE|wlan1|ipv6\n' > "$STATE/data/clients.snapshot"
run_script qos_engine.sh apply-device-up 192.168.43.5 128 wlan1 >/dev/null 2>&1 || fail "M26 setup apply-device-up failed"
# The record outlives its interface: the row now names wlan9, which does not
# exist. The next apply snapshots it as it is.
awk -F'|' 'BEGIN { OFS = "|" } $1 == "192.168.43.5" { $4 = "wlan9" } { print }' \
    "$STATE/data/qos.devices.up" > "$STATE/data/qos.devices.up.new" && mv "$STATE/data/qos.devices.up.new" "$STATE/data/qos.devices.up"
assert_contains "$(cat "$STATE/data/qos.devices.up")" "wlan9" "M26 the record names a missing interface"
ping_seq pass pass fail fail pass
run_script qos_engine.sh apply-device-up 192.168.43.5 256 wlan1 >/dev/null 2>&1 && fail "M26 the second apply succeeded despite the post-apply connectivity failure" || pass "M26 the apply fails when connectivity breaks after it"
assert_contains "$(snap_section qos.devices.up)" "wlan9" "M26 the snapshot carries the row as it stood"
assert_not_contains "$(cat "$LOG")" "restore_ok=1" "M26 a row the check cannot verify is not reported as restored"
assert_contains "$(cat "$LOG")" "restore_ok=partial partial=192.168.43.5(upload,iface-missing:wlan9)" "M26 the row with a missing interface is named in the partial list"
assert_not_contains "$(cat "$LOG")" "fail open to no-limit" "M26 a missing interface does not fail open"
assert_contains "$(cat "$STATE/data/qos.error")" "iface-missing" "M26 qos.error names the unverifiable row"
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "WARN rollback-partial: the last rollback could not verify the upload limit recorded for 192.168.43.5: it was recorded on wlan9, which no longer exists. That device's upload limit is unconfirmed until it connects again" "M26 doctor says the unverifiable limit is unconfirmed, and what to do about it"
pass "M26: a recorded row whose interface is gone is named, never silently restored"

# --- M27: a snapshot that records partial IPv6 upload restores as partial ----
# When the recorded policy itself says IPV6=partial-ipv6 (the kernel refused
# the v6 catch-all when it was applied), the live-check did not require a v6
# node at all, so the rollback reported a full restore while IPv6 upload was
# open. Restoring a policy that was never fully installed cannot be a full
# restore: it is partial, and doctor says which limit is affected.
reset_env
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan1"
: > "$TC_STATE/fail-ipv6"
run_script qos_engine.sh apply-global-up 512 wlan1 >/dev/null 2>&1
grep -q "^IPV6=partial-ipv6$\|^IPV6=unsupported$" "$STATE/data/global.up.conf" && pass "M27 the recorded policy says IPv6 upload is not full" || fail "M27 the recorded policy does not record partial IPv6: $(cat "$STATE/data/global.up.conf")"
ping_seq pass pass fail fail pass
run_script qos_engine.sh apply-global-up 256 wlan1 >/dev/null 2>&1 && fail "M27 the second apply succeeded despite the post-apply connectivity failure" || pass "M27 the apply fails when connectivity breaks after it"
assert_not_contains "$(cat "$LOG")" "restore_ok=1" "M27 a policy recorded as partial-ipv6 is not restored as full"
assert_contains "$(cat "$LOG")" "restore_ok=partial" "M27 the rollback reports the partial restore"
assert_contains "$(cat "$LOG")" "partial=global(upload,v6)" "M27 the partial list names the IPv6 catch-all"
assert_not_contains "$(cat "$LOG")" "removed" "M27 the partial restore removes no rule"
assert_contains "$(cat "$TC_STATE/ingressfilters.wlan1")" "police rate 512Kbit" "M27 the IPv4 catch-all is back at the previous rate"
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "rollback-partial" "M27 doctor surfaces the partial restore"
pass "M27: a partial-ipv6 snapshot restores as partial, never as full"
# --- M23: the rollback snapshot records the device's IPv6 download state ---
# qos.devices.v6 was not in the snapshot at all, so a rollback had no record of
# the device's v6 download filters: it could not verify them, could not restore
# them, and the download live-check compared only the IPv4 class, so a restore
# that lost a v6 filter still read restore_ok=1. The snapshot must carry the v6
# records, and the rollback must put them back.
reset_env
printf '192.168.43.5|aa:bb:cc:dd:ee:01|REACHABLE||\n2001:db8::5|aa:bb:cc:dd:ee:01|REACHABLE|wlan1|ipv6\n192.168.43.6|aa:bb:cc:dd:ee:02|REACHABLE||\n' > "$STATE/data/clients.snapshot"
run_script qos_engine.sh apply-device 192.168.43.5 512 wlan1 >/dev/null 2>&1 || fail "M23 setup apply-device failed"
assert_contains "$(cat "$STATE/data/qos.devices.v6")" "2001:0db8:0000:0000:0000:0000:0000:0005" "M23 the v6 address is recorded for the device"
assert_eq "$(grep -c "match ip6 dst 2001:0db8:0000:0000:0000:0000:0000:0005/128" "$TC_STATE/filters.wlan1")" "1" "M23 the v6 download filter is installed"
# A second device's apply fails, so the rollback runs; the snapshot it took
# must carry the first device's v6 record, and the rollback must keep it.
ping_seq pass pass fail fail pass
run_script qos_engine.sh apply-device 192.168.43.6 256 wlan1 >/dev/null 2>&1 && fail "M23 the second apply succeeded despite the post-apply connectivity failure" || pass "M23 the second apply fails when connectivity breaks after it"
assert_contains "$(snap_section qos.devices.v6)" "2001:0db8:0000:0000:0000:0000:0000:0005" "M23 the snapshot records the device's v6 download address"
assert_contains "$(cat "$STATE/data/qos.devices.v6")" "2001:0db8:0000:0000:0000:0000:0000:0005" "M23 the v6 record survives the rollback"
assert_contains "$(cat "$TC_STATE/filters.wlan1")" "match ip6 dst 2001:0db8:0000:0000:0000:0000:0000:0005/128" "M23 the v6 download filter is still installed after the rollback"
assert_contains "$(cat "$LOG")" "restore_ok=1" "M23 the rollback restored the previous policy"
assert_not_contains "$(cat "$LOG")" "fail open to no-limit" "M23 the rollback did not fail open"
pass "M23: the rollback snapshot carries the device's IPv6 download state"

# --- M28: a malformed policy row never authorises deleting a live limit ---
# The reviewer's scenario: a healthy kernel holds the 256Kbit upload
# catch-all, one malformed row (rate 0, no timestamp) appears in
# qos.devices.up, and the next rollback removed the live limit because
# qos_kernel_rules_state read the bad row as "broken". Files may inform
# what to restore; they may never authorise deletion.
reset_env
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan1"
run_script qos_engine.sh apply-global-up 256 wlan1 >/dev/null 2>&1 || fail "M28 setup apply-global-up failed"
assert_contains "$(cat "$TC_STATE/ingressfilters.wlan1")" "police rate 256Kbit" "M28 the kernel holds the 256Kbit catch-all before the rollback"
printf '192.168.43.9|0|10|wlan1\n' >> "$STATE/data/qos.devices.up"
ping_seq pass pass fail fail pass
run_script qos_engine.sh apply-global-up 512 wlan1 >/dev/null 2>&1 && fail "M28 the second apply succeeded despite the post-apply connectivity failure" || pass "M28 the apply fails when connectivity breaks after it"
assert_contains "$(cat "$TC_STATE/ingressfilters.wlan1")" "police rate 256Kbit" "M28 the live 256Kbit catch-all is still in the kernel after the rollback"
assert_not_contains "$(cat "$STATE/data/qos.error")" "limit removed" "M28 qos.error does not say the limit was removed"
assert_contains "$(cat "$STATE/data/qos.error")" "192.168.43.9" "M28 qos.error names the malformed row"
assert_not_contains "$(cat "$LOG")" "restore_ok=removed" "M28 the rollback log records no removal"
assert_contains "$(cat "$LOG")" "restore_ok=kept" "M28 the rollback records that the kernel rules were kept"
assert_contains "$(cat "$STATE/data/qos.error")" "the download limit is not in place" "M28 qos.error names the direction that is not in place"
assert_contains "$(cat "$LOG")" "192.168.43.9" "M28 the rollback log names the malformed row"
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "192.168.43.9" "M28 doctor names the malformed row"
pass "M28: a malformed policy row never deletes a live limit"

# --- M29: reconcile never claims a full upload restore from the v4 node ---
# On a kernel that rejects IPv6 filters the apply records IPV6=partial-ipv6.
# reconcile then saw the IPv4 catch-all missing, re-applied, and logged
# "upload limit restored" — a full restore of a policy that was never fully
# installed. The claim is gated on the same two facts the rollback's
# live-check uses: what the policy records and what the kernel holds.
reset_env
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan1"
: > "$TC_STATE/fail-ipv6"
run_script qos_engine.sh apply-global-up 256 wlan1 >/dev/null 2>&1 || fail "M29 setup apply-global-up failed"
assert_not_contains "$(sed -n 's/^IPV6=//p' "$STATE/data/global.up.conf")" "full" "M29 the recorded policy says IPv6 upload is not full"
: > "$TC_STATE/ingressfilters.wlan1"
rm -f "$LOG"
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_not_contains "$(cat "$LOG")" "upload limit restored:" "M29 reconcile does not claim a full upload restore when IPv6 was never installed"
assert_contains "$(cat "$LOG")" "upload limit restored for IPv4 only" "M29 reconcile says the restore is IPv4 only"
pass "M29: reconcile does not claim a full upload restore it cannot verify"

# --- M30: a healthy download root reads kept ------------------------------
# Every state test so far was upload-only, so the download-root line of
# qos_kernel_rules_state never executed and an undefined rate reader made
# every kernel with a download root read broken — which means restore_ok=
# removed and fail-open on a healthy kernel. A download root and a device
# class that the kernel holds at their recorded rates must read kept.
reset_env
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1 || fail "M30 setup apply-global failed"
run_script qos_engine.sh apply-device 192.168.43.5 256 wlan1 >/dev/null 2>&1 || fail "M30 setup apply-device failed"
assert_contains "$(cat "$TC_STATE/classes.wlan1")" "1:1" "M30 the kernel holds the root class"
assert_contains "$(cat "$TC_STATE/classes.wlan1")" "512Kbit" "M30 the root class carries its recorded rate"
printf '192.168.43.9|0|1:110|wlan1\n' >> "$STATE/data/qos.devices"
ping_seq pass pass fail fail pass
run_script qos_engine.sh apply-device 192.168.43.6 128 wlan1 >/dev/null 2>&1 && fail "M30 the second apply succeeded despite the post-apply connectivity failure" || pass "M30 the apply fails when connectivity breaks after it"
assert_contains "$(cat "$TC_STATE/qdisc.wlan1")" "htb" "M30 the healthy download root survives the rollback"
assert_contains "$(cat "$TC_STATE/classes.wlan1")" "512Kbit" "M30 the root class is still at its recorded rate"
assert_not_contains "$(cat "$LOG")" "restore_ok=removed" "M30 a healthy download root is never removed"
assert_contains "$(cat "$LOG")" "restore_ok=1" "M30 the rollback restores the previous policy over the healthy root"
pass "M30: a healthy download root is never removed by a rollback"

# --- M31: doctor names each rollback outcome, and keeps both lists -------
# Field 6 of the rollback log can carry two lists: the IPv6 coverage gaps
# and the policy rows the rollback could not verify. doctor split one on
# top of the other, so an unverified token swallowed the partial list and
# the user got three mangled general lines instead of the partial line.
# Every outcome the rollback can record now gets its own line, in words,
# naming the interface and saying whether a limit is in place.
rb_log="$STATE/data/qos.rollback.log"
printf '1|apply-global-up|wlan1|512|256|connectivity failed after apply; partial: global(upload,v6); unverified: qos.devices.up:192.168.43.9, qos.devices:192.168.43.8|pass|fail|partial\n' > "$rb_log"
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "rollback-partial" "M31 the partial outcome keeps its own line"
assert_contains "$doc" "global(upload,v6)" "M31 the v6 coverage gap is still named"
assert_contains "$doc" "rollback-unverified" "M31 the unverified rows get a line of their own"
assert_contains "$doc" "qos.devices.up:192.168.43.9" "M31 the unverified row appears by name"
assert_contains "$doc" "qos.devices:192.168.43.8" "M31 the second unverified row appears too"
printf '1|apply-global-up|wlan1|512|256|connectivity failed after apply|pass|fail|kept\n' > "$rb_log"
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "rollback-kept" "M31 the kept outcome gets its own line"
assert_contains "$doc" "nothing was removed" "M31 kept says nothing was removed"
assert_contains "$doc" "which directions are in place" "M31 kept points at the live reading for directions"
assert_contains "$doc" "wlan1" "M31 kept names the interface"
printf '1|apply-global-up|wlan1|512|256|connectivity failed after apply|pass|fail|none-in-place\n' > "$rb_log"
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "rollback-none-in-place" "M31 the none-in-place outcome gets its own line"
assert_contains "$doc" "no limit in place" "M31 none-in-place says the limit is not in place"
printf '1|apply-global-up|wlan1|512|256|the rules were incoherent|pass|fail|removed\n' > "$rb_log"
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "rollback-removed" "M31 the removed outcome gets its own line"
assert_contains "$doc" "removed the limit" "M31 removed says the limit was removed"
pass "M31: doctor names every rollback outcome and keeps both lists"

# --- M32: the kept path over a download root, and an unreadable rate ------
# The kernel reading is its own CLI now (kernel-state), so the four readings
# can be asserted directly. In the normal restore paths an unreadable rate
# does not survive to the read — the restore rewrites the class — so the
# reachable route is an outside hand on tc, a race or a partially applied
# state. It still matters because the other outcome for it is deletion.
reset_env
# The reviewer's own experiment: only the upload police survived and the
# download root is gone. kept must not read as "everything is fine".
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan1"
run_script qos_engine.sh apply-global-up 256 wlan1 >/dev/null 2>&1 || fail "M32 setup apply-global-up failed"
m32_out=$(run_script qos_engine.sh kernel-state wlan1 2>&1 | tail -1)
assert_eq "${m32_out%% *}" "kept" "M32 a valid upload rule alone reads kept"
assert_contains "$m32_out" "upload=in-place" "M32 the upload direction is reported in place"
assert_contains "$m32_out" "download=not-in-place" "M32 the download direction is reported not in place"
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "download limit is not in place" "M32 doctor says the download limit is not in place"

reset_env
printf 'qdisc htb 1: root\n' > "$TC_STATE/qdisc.wlan1"
printf 'class htb 1:1 root prio 0 rate 512Kbit ceil 512Kbit\n' > "$TC_STATE/classes.wlan1"
printf 'iface=wlan1\nroot=1:\nkind=htb\n' > "$STATE/data/qos.owner"
st=$(run_script qos_engine.sh kernel-state wlan1 2>&1 | tail -1 | cut -d" " -f1)
assert_eq "$st" "kept" "M32 a download root at a rate tc can honour reads kept"
# The read-only assertions below cannot pass on absence: a command that
# does nothing changes nothing. First make sure the reader answers.
m32_verdict=$(run_script qos_engine.sh kernel-state wlan1 2>&1 | tail -1 | cut -d" " -f1)
m32_reader_ok=0
case "$m32_verdict" in
    kept|none|broken|unknown) pass "M32 the reader answers with a known verdict"; m32_reader_ok=1 ;;
    *) fail "M32 the reader did not answer with a known verdict: ${m32_verdict:-<empty>}" ;;
esac
printf 'class htb 1:1 root prio 0 rate garbage ceil garbage\n' > "$TC_STATE/classes.wlan1"
st=$(run_script qos_engine.sh kernel-state wlan1 2>&1 | tail -1 | cut -d" " -f1)
if [ "$m32_reader_ok" = "1" ]; then
    assert_eq "$st" "unknown" "M32 an unreadable root rate reads unknown, not broken"
    assert_contains "$(cat "$TC_STATE/qdisc.wlan1")" "htb" "M32 the reading is read-only"
    assert_contains "$(cat "$TC_STATE/classes.wlan1")" "rate garbage" "M32 the reading changes nothing in the kernel"
else
    fail "M32 the read-only assertions were skipped because the reader did not answer"
fi
printf 'class htb 1:1 root prio 0 rate 0Kbit ceil 0Kbit\n' > "$TC_STATE/classes.wlan1"
st=$(run_script qos_engine.sh kernel-state wlan1 2>&1 | tail -1 | cut -d" " -f1)
assert_eq "$st" "broken" "M32 a rate of zero is broken, not unknown"
rm -f "$TC_STATE/qdisc.wlan1" "$TC_STATE/classes.wlan1" "$STATE/data/qos.owner"
st=$(run_script qos_engine.sh kernel-state wlan1 2>&1 | tail -1 | cut -d" " -f1)
assert_eq "$st" "none" "M32 no rules at all reads none"
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "kernel-rules" "M32 doctor reports the live reading from the same function"
pass "M32: the kernel reading has four values and never changes the kernel"

# --- M35: the v6 live-check reads the rate on the v6 side -------------------
# A device with two IPv6 addresses gets one police node per address at the same
# prio. The check took the pref-wide "first rate", so a node whose rate drifted
# on the second address read clean off the first node and the rollback reported
# "restored" for a filter that no longer carried the recorded rate.
reset_env
run_script qos_engine.sh apply-global-up 512 wlan1 >/dev/null 2>&1 || fail "M35 setup apply-global-up failed"
printf '192.168.43.5|aa:bb:cc:dd:ee:01|REACHABLE||\n2001:db8::5|aa:bb:cc:dd:ee:01|REACHABLE|wlan1|ipv6\n2001:db8::6|aa:bb:cc:dd:ee:01|REACHABLE|wlan1|ipv6\n' > "$STATE/data/clients.snapshot"
run_script qos_engine.sh apply-device-up 192.168.43.5 128 wlan1 >/dev/null 2>&1 || fail "M35 setup apply-device-up failed"
assert_eq "$(grep -c "match ip6 src 2001:0db8:0000:0000:0000:0000:0000:0006/128 police rate 128Kbit" "$TC_STATE/ingressfilters.wlan1")" "1" "M35 the second address gets its own node at 128Kbit"
sed -i 's|\(match ip6 src 2001:0db8:0000:0000:0000:0000:0000:0006/128 police rate \)128Kbit|\1512Kbit|' "$TC_STATE/ingressfilters.wlan1"
assert_eq "$(grep -c "0000:0006/128 police rate 512Kbit" "$TC_STATE/ingressfilters.wlan1")" "1" "M35 the second address node drifted to 512Kbit"
ping_seq pass pass fail fail pass
run_script qos_engine.sh apply-global-up 256 wlan1 >/dev/null 2>&1 && fail "M35 apply-global-up succeeded despite the post-apply connectivity failure" || pass "M35 the apply fails when connectivity breaks after it"
# The rollback must put the recorded rate back on that address's own node.
# Before the fix the check read the pref-wide first rate, found the first
# address's 128Kbit, called the second node clean, skipped the reinstall and
# left the device capped at 512Kbit while reporting a full restore.
assert_eq "$(grep -c "0000:0006/128 police rate 128Kbit" "$TC_STATE/ingressfilters.wlan1")" "1" "M35 the rollback restores the recorded rate on the second address"
assert_eq "$(grep -c "0000:0006/128 police rate 512Kbit" "$TC_STATE/ingressfilters.wlan1")" "0" "M35 the drifted 512Kbit node is not left in place"
assert_contains "$(cat "$LOG")" "restore_ok=1" "M35 a repaired v6 rate is a full restore"
pass "M35: the v6 check reads the rate on the v6 side, per address"
# --- M33: a restore that loses a recorded v6 download filter is partial ---
# qos.devices.v6 is in the snapshot, but the live-check compared only the
# IPv4 class, so a restore that could not put the v6 filter back still read
# restore_ok=1. A recorded v6 filter is part of the previous policy: losing
# it is partial, it names the device, and it never clears the IPv4 class.
reset_env
printf '192.168.43.5|aa:bb:cc:dd:ee:01|REACHABLE||\n2001:db8::5|aa:bb:cc:dd:ee:01|REACHABLE|wlan1|ipv6\n' > "$STATE/data/clients.snapshot"
run_script qos_engine.sh apply-device 192.168.43.5 512 wlan1 >/dev/null 2>&1 || fail "M33 setup apply-device failed"
assert_contains "$(cat "$TC_STATE/filters.wlan1")" "match ip6 dst 2001:0db8:0000:0000:0000:0000:0000:0005/128" "M33 the v6 download filter is installed"
assert_contains "$(cat "$STATE/data/qos.devices.v6")" "2001:0db8:0000:0000:0000:0000:0000:0005" "M33 the v6 record is written"
# The v6 filter is lost (a driver reset does this) and the kernel will not
# take it back: the restore cannot put the recorded policy back in full.
grep -v "match ip6 dst" "$TC_STATE/filters.wlan1" > "$TC_STATE/f.new" 2>/dev/null; mv "$TC_STATE/f.new" "$TC_STATE/filters.wlan1"
: > "$TC_STATE/fail-ipv6"
ping_seq pass pass fail fail pass
run_script qos_engine.sh apply-device 192.168.43.6 256 wlan1 >/dev/null 2>&1 || true
assert_not_contains "$(cat "$LOG")" "restore_ok=1" "M33 a restore that lost the v6 filter is not reported as full"
assert_contains "$(cat "$LOG")" "restore_ok=partial" "M33 the restore is reported partial"
assert_contains "$(cat "$LOG")" "192.168.43.5(download,v6)" "M33 the partial list names the device and the direction"
assert_contains "$(cat "$TC_STATE/classes.wlan1")" "1:1" "M33 the IPv4 tree stays in place"
# The entry exists on this branch, so doctor has to word it: the download
# direction had no branch and fell through to "could not restore everything".
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "WARN rollback-partial: the last rollback kept the IPv4 limits but could not reinstall the IPv6 download filter for 192.168.43.5 (this kernel rejected an IPv6 filter). The IPv4 limit is active; IPv6 download from that device is not limited" "M33 doctor says in words what a lost v6 download filter means"
assert_not_contains "$doc" "could not restore everything" "M33 the download gap gets its own wording, not the generic line"
pass "M33: a lost v6 download filter makes the restore partial, never full"

# --- M34: a missing v6 record is unknown coverage, not full --------------
# The live-check took its want-list from qos.devices.v6 alone, so an absent
# or empty record section passed as full. A device that has a v6 address
# but no recorded v6 state is unknown coverage: the record cannot vouch for
# what it does not contain. The want-list comes from the live MAC-to-IPv6
# table as well, the same source the repair path uses.
reset_env
printf '192.168.43.5|aa:bb:cc:dd:ee:01|REACHABLE||\n2001:db8::5|aa:bb:cc:dd:ee:01|REACHABLE|wlan1|ipv6\n' > "$STATE/data/clients.snapshot"
run_script qos_engine.sh apply-device 192.168.43.5 512 wlan1 >/dev/null 2>&1 || fail "M34 setup apply-device failed"
assert_contains "$(cat "$TC_STATE/filters.wlan1")" "match ip6 dst 2001:0db8:0000:0000:0000:0000:0000:0005/128" "M34 the v6 download filter is installed"
# The record is gone (an old build never wrote it) and the filter is gone.
rm -f "$STATE/data/qos.devices.v6"
grep -v "match ip6 dst" "$TC_STATE/filters.wlan1" > "$TC_STATE/f.new" 2>/dev/null; mv "$TC_STATE/f.new" "$TC_STATE/filters.wlan1"
: > "$TC_STATE/fail-ipv6"
ping_seq pass pass fail fail pass
run_script qos_engine.sh apply-device 192.168.43.6 256 wlan1 >/dev/null 2>&1 || true
assert_not_contains "$(cat "$LOG")" "restore_ok=1" "M34 a missing v6 record does not read as a full restore"
assert_contains "$(cat "$LOG")" "restore_ok=partial" "M34 the restore is reported partial"
assert_contains "$(cat "$LOG")" "192.168.43.5(download,v6)" "M34 the partial list names the device"
pass "M34: a missing v6 record is unknown coverage, never full"

finish
