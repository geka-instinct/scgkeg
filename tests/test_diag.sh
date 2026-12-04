#!/bin/sh
# Diagnostic bundle export: one file with everything needed to diagnose a
# problem, written where the user can find it and send it.
set -u
. "$(dirname "$0")/lib.sh"
write_fixtures

mkdir -p "$STATE/data" "$STATE/log" "$STATE/config" "$STATE/run"
printf 'dev-1|192.168.43.5|aa:bb:cc:dd:ee:01|active|wlan1|512|none|2026-01-01 00:00:00\n' \
    > "$STATE/data/devices.conf"
printf 'LIMIT_KPS=512\nINTERFACE=wlan1\n' > "$STATE/data/global.conf"
printf 'allow_replace_foreign=0\n' > "$STATE/config/settings.conf"
printf 'service started\nreconcile ok\n' > "$STATE/log/test.log"

# A token file must never end up in the bundle.
printf 'SENTINEL_SECRET_TOKEN_VALUE\n' > "$STATE/data/webui.token"

# A long log has to be truncated rather than shipped whole.
i=1
while [ "$i" -le 900 ]; do
    printf 'line-%04d\n' "$i" >> "$STATE/log/test.log"
    i=$((i + 1))
done

out=$(run_script diag_export.sh 2>&1)
rc=$?
assert_eq "$rc" "0" "diag_export exits 0"

bundle="$SCGKEG_DIAG_DIR/scgkeg-diag-$SCGKEG_DIAG_STAMP.txt"
if [ -f "$bundle" ]; then pass "bundle written to the default directory"; else fail "bundle missing at $bundle"; fi
assert_contains "$out" "$bundle" "the path is printed on stdout"

body=$(cat "$bundle" 2>/dev/null)
assert_contains "$body" "SCGKEG diagnostic bundle" "bundle has a header"
assert_contains "$body" "Module version: v" "bundle names the module version"
assert_contains "$body" "versionCode" "bundle names the versionCode"
assert_contains "$body" "===== Device =====" "bundle has a device section"
assert_contains "$body" "ro.product.model=Pixel Test" "bundle records the device model"
assert_contains "$body" "5.10.0-test" "bundle records the kernel release"
assert_contains "$body" "KernelSU v1.0.0-test" "bundle records the root manager version"
assert_contains "$body" "===== Traffic control =====" "bundle has a traffic-control section"
assert_contains "$body" "tc qdisc dev wlan1" "bundle dumps the qdisc of the hotspot interface"
assert_contains "$body" "tc filter dev wlan1 (ingress)" "bundle dumps ingress filters"
assert_contains "$body" "===== Saved settings =====" "bundle has a saved-settings section"
assert_contains "$body" "allow_replace_foreign=0" "saved settings are read from the config directory"
assert_contains "$body" "===== Engine =====" "bundle has an engine section"
assert_contains "$body" "===== Hotspot clients =====" "bundle has a clients section"
assert_contains "$body" "aa:bb:cc:dd:ee:01" "bundle includes client MAC addresses"
assert_contains "$body" "192.168.43.5" "bundle includes client IP addresses"
assert_contains "$body" "===== Doctor =====" "bundle includes doctor output"
assert_contains "$body" "===== logcat (tc / hotspot related) =====" "bundle includes filtered logcat"
assert_contains "$body" "qdisc change on wlan1" "logcat filter keeps relevant lines"
assert_not_contains "$body" "unrelated line" "logcat filter drops unrelated lines"
assert_contains "$body" "net_sched: sch_htb" "bundle includes filtered dmesg"
assert_contains "$body" "===== End =====" "bundle is closed with a footer"

assert_not_contains "$body" "SENTINEL_SECRET_TOKEN_VALUE" "the token file is never included"
assert_contains "$body" "(skipped: name looks like a secret)" "the skipped secret is named in the bundle"

assert_contains "$body" "line-0900" "recent log lines are included"
assert_not_contains "$body" "line-0001" "old log lines are truncated away"

# An explicit output directory wins.
custom="$TMP/custom"
mkdir -p "$custom"
out2=$(run_script diag_export.sh "$custom" 2>&1)
if [ -f "$custom/scgkeg-diag-$SCGKEG_DIAG_STAMP.txt" ]; then
    pass "an explicit output directory is honoured"
else
    fail "explicit output directory ignored: $out2"
fi

# An unwritable directory falls back instead of failing.
out3=$(SCGKEG_DIAG_DIR=/proc/scgkeg-not-here run_script diag_export.sh 2>&1)
rc3=$?
assert_eq "$rc3" "0" "unwritable output directory falls back instead of failing"
case "$out3" in
    *scgkeg-diag-*) pass "fallback still reports a written bundle" ;;
    *) fail "fallback did not report a bundle: $out3" ;;
esac

# The bundle is plain text and readable.
if [ -r "$bundle" ] && file "$bundle" 2>/dev/null | grep -qi 'text'; then
    pass "bundle is plain text"
else
    fail "bundle is not plain text"
fi

# --- the same bundle, re-pointed at the reference device (C-C2) ---------
# The assertions above run against the legacy single fictional device.
# The same export, unchanged, must describe the reference device when the
# fixture says so — this is the test that would have failed against the
# old mock, which could only ever print "Pixel Test" / 5.10.0-test.
load_fixture reference
printf 'dev-1|10.210.29.5|aa:bb:cc:dd:ee:01|active|wlan2|512|none|2026-01-01 00:00:00\n' \
    > "$STATE/data/devices.conf"
printf 'LIMIT_KPS=512\nINTERFACE=wlan2\n' > "$STATE/data/global.conf"
out=$(run_script diag_export.sh 2>&1)
rc=$?
assert_eq "$rc" "0" "reference fixture: diag_export exits 0"
body=$(cat "$bundle" 2>/dev/null)
assert_contains "$body" "ro.product.model=Redmi Note 12 Pro 4G" "reference fixture: bundle records the reference model"
assert_contains "$body" "4.14.357-reforge" "reference fixture: bundle records the reference kernel"
assert_contains "$body" "KernelSU v3.4.2" "reference fixture: bundle records the reference ksud"
assert_not_contains "$body" "Pixel Test" "reference fixture: no trace of the fictional device"
assert_contains "$body" "tc qdisc dev wlan2" "reference fixture: bundle dumps the wlan2 qdisc"
assert_contains "$body" "qdisc mq 0: root" "reference fixture: bundle shows the mq root"
assert_contains "$body" "!!!Deficit" "reference fixture: bundle keeps the 4.14 noise line"
assert_contains "$body" "wlan_ipa_uc_offload_enable_disable" "reference fixture: bundle includes the IPA evidence line"
assert_contains "$body" "softap started on wlan2" "reference fixture: logcat filter keeps the softap line"
assert_not_contains "$body" "unrelated line" "reference fixture: logcat filter still drops unrelated lines"
assert_contains "$body" "magisk version" "reference fixture: bundle has a magisk section"
assert_contains "$body" "(exit 1)" "reference fixture: bundle shows the magisk command failing, not a version"
assert_not_contains "$body" "28000" "reference fixture: no Magisk version is recorded"

finish

# Wiring: the action button and the WebUI both reach the export.
grep -q 'diag_export.sh' "$PROJECT_ROOT/action.sh" \
    && pass "the Action button runs the export" \
    || fail "action.sh does not run the export"
grep -q 'exportDiagnostics' "$PROJECT_ROOT/webroot/js/api.js" \
    && pass "the WebUI API exposes the export" \
    || fail "api.js has no export"
grep -q 'id="exportDiag"' "$PROJECT_ROOT/webroot/index.html" \
    && pass "the WebUI has an export button" \
    || fail "index.html has no export button"
grep -q 'diag_export.sh' "$PROJECT_ROOT/webroot/js/api.js" \
    && pass "the export script is on the WebUI allow-list" \
    || fail "the export script is not allowed by the WebUI runner"

finish
