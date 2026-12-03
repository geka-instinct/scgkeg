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
    "get global") [ -f "$f" ] && cat "$f" || echo null ;;
    "put global") printf '%s\n' "$4" > "$f" ;;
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
