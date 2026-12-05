#!/bin/sh
# Hardware offload guard and the traffic proof.
set -u
. "$(dirname "$0")/lib.sh"
write_fixtures
D="$STATE/data"; mkdir -p "$D" "$STATE/config"

# a fake `settings` command backed by a file
cat > "$BIN/settings" <<'SH'
#!/bin/sh
f="${SETTINGS_FILE:?}"
case "$1 $2" in
    "get global")
        # Failure modes for the guard-diagnostics tests: a read that fails,
        # and a read that returns a stale value after a successful write.
        if [ -n "${SETTINGS_FAIL_GET:-}" ]; then printf '%s\n' "Error: settings provider not ready" >&2; exit 1; fi
        if [ -n "${SETTINGS_STALE_READBACK:-}" ]; then printf '0\n'; exit 0; fi
        [ -f "$f" ] && cat "$f" || echo null ;;
    "put global")
        if [ -n "${SETTINGS_FAIL_PUT:-}" ]; then printf '%s\n' "Error: settings put failed" >&2; exit 1; fi
        printf '%s\n' "$4" > "$f" ;;
    "delete global") rm -f "$f" ;;
esac
SH
chmod 0755 "$BIN/settings"
export SCGKEG_SETTINGS="$BIN/settings"
export SETTINGS_FILE="$TMP/offload.setting"
cat > "$BIN/dmesg" <<'SH'
#!/bin/sh
echo "[ 179.4] wlan: [2860:I:IPA] wlan_ipa_uc_offload_enable_disable: 1966: offload_type=0, session_id=1, enable=1"
SH
chmod 0755 "$BIN/dmesg"

st=$(run_script offload.sh status)
assert_contains "$st" "Setting tether_offload_disabled: null" "setting read"
assert_contains "$st" "IPA offload in the kernel log: yes" "IPA evidence found"
assert_contains "$st" "Limits installed: no" "no limits yet"

run_script offload.sh ensure
[ -f "$SETTINGS_FILE" ] && fail "touched the setting with no limit" || pass "no limit: setting untouched"

run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1
assert_eq "$(cat "$SETTINGS_FILE" 2>/dev/null)" "1" "applying a limit turns hardware offload off"
assert_eq "$(cat "$D/offload.prev")" "null" "the previous (unset) value is remembered"
assert_contains "$(cat "$SCGKEG_LOG_FILE")" "offload disabled" "logged"

run_script qos_engine.sh apply-global 256 wlan1 >/dev/null 2>&1
assert_eq "$(cat "$D/offload.prev")" "null" "the remembered value is not overwritten by our own write"

run_script qos_engine.sh clear-global >/dev/null 2>&1
[ -f "$SETTINGS_FILE" ] && fail "setting not restored" || pass "last limit gone: the setting is given back (was unset)"
[ -f "$D/offload.prev" ] && fail "prev file left" || pass "prev file removed"

# the user's own value is restored
printf '0\n' > "$SETTINGS_FILE"
run_script qos_engine.sh apply-device 192.168.43.5 256 wlan1 >/dev/null 2>&1
assert_eq "$(cat "$SETTINGS_FILE")" "1" "device limit also turns offload off"
run_script qos_engine.sh remove-device 192.168.43.5 >/dev/null 2>&1
assert_eq "$(cat "$SETTINGS_FILE")" "0" "the user's own value (0) is restored"

# --- offload honesty (v1.3.3-mv1) -------------------------------------------
# Software cannot confirm that offload is off: status says so, records when
# the setting was changed, and only asks for a hotspot restart when an IPA
# enable line appears after the guard was set.
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1
st=$(run_script offload.sh status)
assert_contains "$st" "Confirmed: no — software cannot confirm; run proof.sh" "status never claims offload is confirmed off"
assert_contains "$st" "Setting changed:" "status records when the setting was changed"
assert_contains "$st" "Hotspot last started: unknown" "no hotspot start recorded yet in this fixture"
run_script offload.sh restart-needed >/dev/null 2>&1 && fail "restart needed with no new IPA line" || pass "no restart needed while the IPA line predates the guard"
cat > "$BIN/dmesg" <<'SH'
#!/bin/sh
echo "[ 250.0] wlan: [2860:I:IPA] wlan_ipa_uc_offload_enable_disable: 1966: offload_type=0, session_id=1, enable=1"
SH
chmod 0755 "$BIN/dmesg"
st=$(run_script offload.sh status)
assert_contains "$st" "restart hotspot" "status warns after a new IPA enable line"
run_script offload.sh restart-needed >/dev/null 2>&1 && pass "restart-needed fires after a new IPA line" || fail "restart-needed missed a new IPA line"
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "restart hotspot" "doctor warns to restart the hotspot"
run_script qos_engine.sh clear-global >/dev/null 2>&1

# opt out
printf 'manage_offload=0\n' > "$STATE/config/settings.conf"
rm -f "$SETTINGS_FILE"
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1
[ -f "$SETTINGS_FILE" ] && fail "manage_offload=0 ignored" || pass "manage_offload=0 keeps the user's setting"
run_script qos_engine.sh clear-global >/dev/null 2>&1
rm -f "$STATE/config/settings.conf"

# no settings command: silent
SCGKEG_SETTINGS=/nonexistent run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1 && pass "missing settings command does not break a limit" || fail "limit failed without settings"
run_script qos_engine.sh clear-global >/dev/null 2>&1

# --- guard failure diagnostics (offload-guard hardening) -------------------
# The 2026-12-04 diag showed one warning — "could not disable tethering
# hardware offload" — with no clue why: `settings get` and `settings put`
# both discarded their output. The warning now carries the observed value,
# the put exit status/output and the read-back get result.
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1

# A read that fails: the old code logged the same bare warning for a failed
# read, a failed write and a lying read-back. The new one names the cause.
SETTINGS_FAIL_GET=1 run_script offload.sh ensure >/dev/null 2>&1
log=$(cat "$SCGKEG_LOG_FILE")
assert_contains "$log" "could not disable tethering hardware offload" "a failed read still warns"
assert_contains "$log" "put rc=0" "the warning says the write itself worked"
assert_contains "$log" "read-back: null get rc=1" "the warning names the failed read-back"
assert_contains "$log" "settings provider not ready" "the warning carries the command's error text"
[ -f "$D/offload.prev" ] && fail "a failed guard run keeps the change record" || pass "a failed guard run drops the change record (why the diag had none)"
[ -f "$D/offload.changed" ] && fail "a failed guard run keeps the changed record" || pass "a failed guard run drops the changed record"

# A write that fails: the put exit status and its error text are logged.
rm -f "$SETTINGS_FILE"
SETTINGS_FAIL_PUT=1 run_script offload.sh ensure >/dev/null 2>&1
log=$(cat "$SCGKEG_LOG_FILE")
assert_contains "$log" "could not disable tethering hardware offload" "a failed write warns"
assert_contains "$log" "put rc=1" "the warning names the failed put"
assert_contains "$log" "settings put failed" "the warning carries the put error text"
[ -f "$SETTINGS_FILE" ] && fail "a failed put still wrote the setting" || pass "a failed put leaves the setting unwritten"

# A write that works but a read-back that lies: the warning says the put
# worked and names the stale read-back, instead of hiding both behind one
# bare line.
rm -f "$SETTINGS_FILE"
SETTINGS_STALE_READBACK=1 run_script offload.sh ensure >/dev/null 2>&1
log=$(cat "$SCGKEG_LOG_FILE")
assert_contains "$log" "put rc=0" "a lying read-back still says the put worked"
assert_contains "$log" "read-back: 0" "the warning names the stale read-back value"
assert_eq "$(cat "$SETTINGS_FILE")" "1" "the put really did write 1 (only the read-back lied)"

# The success path logs the observed value and records what was set.
rm -f "$SETTINGS_FILE"
run_script offload.sh ensure >/dev/null 2>&1
assert_contains "$(cat "$SCGKEG_LOG_FILE")" "was: null, now: 1" "the success line records the observed value"
assert_contains "$(cat "$D/offload.changed")" "value=1" "the change record records the value that was set"
assert_eq "$(cat "$D/offload.prev")" "null" "the previous (unset) value is remembered again"

# --- the guard re-asserts on reconcile (hotspot restart) --------------------
# The IPA path switches on when the hotspot starts, before any limit is
# applied. The supervisor tick runs reconcile, so a restart is covered
# within one cycle: the setting is re-asserted while limits exist.
printf '0\n' > "$SETTINGS_FILE"
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_eq "$(cat "$SETTINGS_FILE")" "1" "reconcile re-asserts the guard while limits exist"
assert_contains "$(cat "$SCGKEG_LOG_FILE")" "was: 0, now: 1" "the re-assertion is logged with the observed value"
# Already correct: reconcile stays silent instead of logging every cycle.
before_log=$(wc -l < "$SCGKEG_LOG_FILE" | tr -d ' ')
run_script qos_engine.sh reconcile >/dev/null 2>&1
after_log=$(wc -l < "$SCGKEG_LOG_FILE" | tr -d ' ')
assert_eq "$after_log" "$before_log" "reconcile with the guard already on adds no log lines"
run_script qos_engine.sh clear-global >/dev/null 2>&1

# --- traffic proof ------------------------------------------------------------
mkdir -p "$NET/wlan1/statistics" "$NET/wlan0/statistics"
setstat() { printf '%s\n' "$2" > "$NET/$1/statistics/$3"; }
setstat wlan1 0 tx_bytes; setstat wlan1 0 rx_bytes; setstat wlan0 0 rx_bytes
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1
run_script qos_engine.sh apply-device 192.168.43.5 256 wlan1 >/dev/null 2>&1
mkdir -p "$TC_STATE"

out=$(run_script proof.sh 3)
assert_contains "$out" "no meaningful traffic" "idle: asks for a download"

# traffic leaves wlan1 and is counted in the device class near its limit
# 256 kbit/s * 3 s = 96000 bytes
( sleep 1; setstat wlan1 90000 tx_bytes; setstat wlan0 95000 rx_bytes; printf '1:100 90000\n1:10 0\n1:1 90000\n' > "$TC_STATE/stats.wlan1" ) &
printf '1:100 0\n1:10 0\n1:1 0\n' > "$TC_STATE/stats.wlan1"
out=$(run_script proof.sh 3); wait
assert_contains "$out" "class 1:100" "device class reported"
assert_contains "$out" "limit is holding" "bytes counted near the limit: holding"

# upstream busy, almost nothing to clients: bypass
printf '1:100 0\n1:10 0\n1:1 0\n' > "$TC_STATE/stats.wlan1"
setstat wlan1 0 tx_bytes; setstat wlan0 0 rx_bytes
( sleep 1; setstat wlan0 900000 rx_bytes ) &
out=$(run_script proof.sh 3); wait
assert_contains "$out" "hardware tethering offload" "upstream data but nothing to clients: offload suspected"

# traffic on wlan1 not counted by any class: unmatched
setstat wlan1 0 tx_bytes; setstat wlan0 0 rx_bytes
( sleep 1; setstat wlan1 500000 tx_bytes; setstat wlan0 500000 rx_bytes ) &
out=$(run_script proof.sh 3); wait
assert_contains "$out" "did not count" "traffic that no class counts is reported"

# counted well above the limit: not holding
setstat wlan1 0 tx_bytes
( sleep 1; setstat wlan1 900000 tx_bytes; printf '1:100 900000\n1:10 0\n1:1 900000\n' > "$TC_STATE/stats.wlan1" ) &
printf '1:100 0\n1:10 0\n1:1 0\n' > "$TC_STATE/stats.wlan1"
out=$(run_script proof.sh 3); wait
assert_contains "$out" "not holding" "rate far above the limit: shaping not holding"

finish
