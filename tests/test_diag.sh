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
# Quota state (V2-B) rides in the bundle through the data-file dump.
printf 'aa:bb:cc:dd:ee:01|daily|1000000|0|throttle|128|1\n' > "$STATE/data/quotas.conf"
printf 'aa:bb:cc:dd:ee:01|0|0|none|none|0|0|0|0|0|0|0|1|0|2026-01-01\n' > "$STATE/data/quotas.state"
printf '2026-01-01|aa:bb:cc:dd:ee:01|123456|789|0\n' > "$STATE/data/analytics.devices"
printf 'allow_replace_foreign=0\n' > "$STATE/config/settings.conf"
printf 'service started\nreconcile ok\n' > "$STATE/log/test.log"
printf '2026-01-01 00:00:00|global|root-missing|iface=wlan1 rate=512kps|restored\n' > "$STATE/data/qos.events"

# A token file must never end up in the bundle.
printf 'SENTINEL_SECRET_TOKEN_VALUE\n' > "$STATE/data/webui.token"

# Portal registrations are private: neither the name a person typed nor
# their cookie id may ride along in a bundle, even when an older module
# log line already contains the name. Count/status is enough to diagnose.
mkdir -p "$STATE/data/portal"
printf 'aa:bb:cc:dd:ee:09|SENTINEL-REGISTERED-NAME|1|1|active|SENTINELCOOKIE123456|9999999999\n' \
    > "$STATE/data/portal/clients.tsv"
# A renamed client: the registry holds the new name, the old log line the
# old one. A one-character name: only its logged name may vanish, not the
# letter from the rest of the bundle.
printf 'aa:bb:cc:dd:ee:0b|RENAMED-NEW-NAME|1|1|active|RENAMEDCOOKIE123456|9999999999\n' \
    >> "$STATE/data/portal/clients.tsv"
printf 'aa:bb:cc:dd:ee:0c|Z|1|1|active|SINGLECOOKIE123456|9999999999\n' \
    >> "$STATE/data/portal/clients.tsv"

# A long log has to be truncated rather than shipped whole.
i=1
while [ "$i" -le 900 ]; do
    printf 'line-%04d\n' "$i" >> "$STATE/log/test.log"
    i=$((i + 1))
done

printf 'portal: registered aa:bb:cc:dd:ee:09 (SENTINEL-REGISTERED-NAME) cookie=SENTINELCOOKIE123456\n' \
    >> "$STATE/log/test.log"
# Old log lines for a deleted client, a renamed client, a one-character
# name and a deleted client's cookie: none of these are in the current
# registry under those values, so only the log itself carries them.
printf 'portal: registered aa:bb:cc:dd:ee:0a (DELETED-NAME-ONE) on wlan1\n' \
    >> "$STATE/log/test.log"
printf 'portal: recorded aa:bb:cc:dd:ee:0b (RENAMED-OLD-NAME); the gate is not armed, it applies on the next arm\n' \
    >> "$STATE/log/test.log"
printf 'portal: registered aa:bb:cc:dd:ee:0c (Z) on wlan1\n' \
    >> "$STATE/log/test.log"
printf 'portal: registered aa:bb:cc:dd:ee:0d (DELETED-NAME-TWO) cookie=DELETEDCOOKIE123456\n' \
    >> "$STATE/log/test.log"
# Names may contain the same ") on ", ");" or ") cookie=" suffixes the
# parser looks for: the whole logged name must still be redacted.
printf 'portal: registered aa:bb:cc:dd:ee:0e (TRICKY-ON) on LEAK-ON) on wlan1\n' \
    >> "$STATE/log/test.log"
printf 'portal: recorded aa:bb:cc:dd:ee:0f (TRICKY-SEMI); LEAK-SEMI); the gate is not armed, it applies on the next arm\n' \
    >> "$STATE/log/test.log"
printf 'KEEP-Z-TEXT marker\n' \
    >> "$STATE/log/test.log"

# The bundle must carry the police counters (`tc -s filter ... ingress`):
# without them a diag cannot tell a bypassed filter from a broken rate.
run_script qos_engine.sh apply-global-up 256 wlan1 >/dev/null 2>&1
printf '999|123456|789|12\n' > "$TC_STATE/ingressstats.wlan1"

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
assert_contains "$body" "sdk=34" "bundle includes the recorded runtime environment (data/environment)"
assert_contains "$body" "KernelSU v1.0.0-test" "bundle records the root manager version"
assert_contains "$body" "===== Traffic control =====" "bundle has a traffic-control section"
assert_contains "$body" "tc qdisc dev wlan1" "bundle dumps the qdisc of the hotspot interface"
assert_contains "$body" "tc filter dev wlan1 (ingress)" "bundle dumps ingress filters"
assert_contains "$body" "tc -s filter dev wlan1 (ingress counters)" "bundle dumps ingress filter counters"
assert_contains "$body" "Sent 123456 bytes 789 pkt (dropped 12" "police counters are in the bundle"
assert_contains "$body" "===== Saved settings =====" "bundle has a saved-settings section"
assert_contains "$body" "allow_replace_foreign=0" "saved settings are read from the config directory"
assert_contains "$body" "===== Engine =====" "bundle has an engine section"
assert_contains "$body" "limit lost events" "bundle has a limit-lost events section"
assert_contains "$body" "global|root-missing|iface=wlan1 rate=512kps|restored" "bundle includes the recorded limit-lost event"
assert_contains "$body" "===== Hotspot clients =====" "bundle has a clients section"
assert_contains "$body" "aa:bb:cc:dd:ee:01" "bundle includes client MAC addresses"
assert_contains "$body" "192.168.43.5" "bundle includes client IP addresses"
assert_contains "$body" "===== Captive portal request path =====" "bundle includes portal request path"
assert_contains "$body" "portal NAT: REDIRECT matches" "bundle includes redirect counters"
assert_contains "$body" "IPv4 INPUT: locally delivered packets after NAT" "bundle includes the local delivery check"
assert_contains "$body" "requests observed by portal CGI" "bundle distinguishes CGI evidence from matches"
assert_contains "$body" "one-client trial: the snapshot written before it was cleared" "bundle carries the trial snapshot, which outlives the two-minute window"
assert_contains "$body" "===== Firewall and DNS =====" "bundle has a firewall and DNS section"
assert_contains "$body" "iptables -t nat -S" "bundle lists the nat table as the kernel holds it"
assert_contains "$body" "iptables -t nat -L -vnx" "bundle carries the nat packet counters"
assert_contains "$body" "getprop net.dns1" "bundle records the resolver this device was given"
assert_contains "$body" "===== Doctor =====" "bundle includes doctor output"
assert_contains "$body" "===== logcat (tc / hotspot related) =====" "bundle includes filtered logcat"
assert_contains "$body" "qdisc change on wlan1" "logcat filter keeps relevant lines"
assert_not_contains "$body" "unrelated line" "logcat filter drops unrelated lines"
assert_contains "$body" "net_sched: sch_htb" "bundle includes filtered dmesg"
assert_contains "$body" "===== End =====" "bundle is closed with a footer"

assert_not_contains "$body" "SENTINEL_SECRET_TOKEN_VALUE" "the token file is never included"
assert_not_contains "$body" "SENTINEL-REGISTERED-NAME" "registered portal names are redacted from the bundle"
assert_not_contains "$body" "SENTINELCOOKIE123456" "portal cookie ids are redacted from the bundle"
assert_contains "$body" "clients=3" "portal registration count still rides in the bundle"
assert_contains "$body" "[redacted]" "redactions are marked, not silently dropped"
assert_not_contains "$body" "DELETED-NAME-ONE" "a deleted client's logged name is redacted"
assert_not_contains "$body" "DELETED-NAME-TWO" "a deleted client's logged name is redacted beside a cookie"
assert_not_contains "$body" "DELETEDCOOKIE123456" "a deleted client's logged cookie id is redacted"
assert_not_contains "$body" "RENAMED-OLD-NAME" "a renamed client's old logged name is redacted"
assert_contains "$body" "aa:bb:cc:dd:ee:0a ([redacted]) on wlan1" "the old registration line stays with its name redacted"
assert_contains "$body" "aa:bb:cc:dd:ee:0b ([redacted]); the gate is not armed" "the old recorded line stays with its name redacted"
assert_contains "$body" "aa:bb:cc:dd:ee:0c ([redacted]) on wlan1" "a one-character name is redacted in its log line"
assert_contains "$body" "KEEP-Z-TEXT" "a one-character name does not redact that letter everywhere else"
assert_not_contains "$body" "TRICKY-ON" "a logged name containing ') on ' is redacted in full"
assert_not_contains "$body" "LEAK-ON" "the part after an embedded ') on ' is redacted too"
assert_contains "$body" "aa:bb:cc:dd:ee:0e ([redacted]) on wlan1" "the delimiter-shaped name keeps only the log suffix"
assert_not_contains "$body" "TRICKY-SEMI" "a logged name containing ');' is redacted in full"
assert_not_contains "$body" "LEAK-SEMI" "the part after an embedded ');' is redacted too"
assert_contains "$body" "aa:bb:cc:dd:ee:0f ([redacted]); the gate is not armed" "the delimiter-shaped recorded line keeps its suffix"
assert_contains "$body" "(skipped: name looks like a secret)" "the skipped secret is named in the bundle"

assert_contains "$body" "line-0900" "recent log lines are included"
assert_contains "$body" "aa:bb:cc:dd:ee:01|daily|1000000|0|throttle|128|1" "bundle includes quotas.conf"
assert_contains "$body" "quotas.state" "bundle names quotas.state"
assert_contains "$body" "2026-01-01|aa:bb:cc:dd:ee:01|123456|789|0" "bundle includes analytics.devices"
assert_not_contains "$body" "analytics log (" "bundle has no ghost analytics-log section"
assert_not_contains "$body" "line-0001" "old log lines are truncated away"
assert_contains "$body" "Log files are included as the last 400 lines only (SCGKEG_DIAG_LINES)" "the bundle header documents the log cap"

# The supervisor log (service.log) is a separate file from the module log
# (scgkeg.log): the first bundle ran without it, so its section must say so
# instead of failing or silently dropping the section.
assert_contains "$body" "--- supervisor log ($STATE/log/service.log) ---" "the bundle has a supervisor-log section"
assert_contains "$body" "(missing)" "a missing supervisor log is reported, not fatal"

# With service.log present its recent lines are in the bundle, bounded the
# same way as the other logs (last DIAG_LINES_MAX lines only). The sentinel
# lines go last so they survive the tail cap.
i=1
while [ "$i" -le 900 ]; do
    printf 'svc-%04d\n' "$i" >> "$STATE/log/service.log"
    i=$((i + 1))
done
printf 'supervisor started\nSVC-SENTINEL-TICK\n' >> "$STATE/log/service.log"
out=$(run_script diag_export.sh 2>&1)
rc=$?
assert_eq "$rc" "0" "diag_export exits 0 with service.log present"
body=$(cat "$bundle" 2>/dev/null)
assert_contains "$body" "SVC-SENTINEL-TICK" "the supervisor log is included in the bundle"
assert_contains "$body" "supervisor started" "supervisor log lines are included"
assert_contains "$body" "svc-0900" "recent supervisor log lines are included"
assert_not_contains "$body" "svc-0001" "old supervisor log lines are truncated away"

# When the export runs under the supervisor, SCGKEG_LOG_FILE already is
# service.log: it must appear once, not twice under two labels.
SCGKEG_LOG_FILE="$STATE/log/service.log" run_script diag_export.sh > /dev/null 2>&1
# Reset for the later export runs (the child scripts read it from the
# environment); the value is the one lib.sh set.
# shellcheck disable=SC2034
SCGKEG_LOG_FILE="$STATE/log/test.log"
svc_count=$(grep -c 'SVC-SENTINEL-TICK' "$bundle" 2>/dev/null)
assert_eq "$svc_count" "1" "service.log is not dumped twice when it is already the module log"
assert_not_contains "$(cat "$bundle" 2>/dev/null)" "--- supervisor log ($STATE/log/service.log) ---" "the duplicate supervisor section is skipped"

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
