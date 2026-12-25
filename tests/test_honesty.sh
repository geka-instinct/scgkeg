#!/bin/sh
# Honest upload status (U2, Phase 1: Universal Discovery Engine).
# status() and the doctor render the configured upload limit together
# with the probe verdict from data/offload.probe (U1): a bypassed limit
# is never shown as if it worked. The probe state is fixture-driven
# here — the probe itself is covered by tests/test_probe.sh.
set -u
. "$(dirname "$0")/lib.sh"
write_fixtures
D="$STATE/data"; mkdir -p "$D" "$STATE/config" "$STATE/run" "$STATE/log"

# write_probe VERDICT FRACTION POLICE_BYTES RX_BYTES SIGNATURE REASON [IPV6] [KBPS]
write_probe() {
    {
        printf 'verdict=%s\n' "$1"
        printf 'reason=%s\n' "$6"
        printf 'iface=wlan1\n'
        printf 'upstream=wlan0\n'
        printf 'pref=999\n'
        printf 'window=30\n'
        printf 'police_bytes=%s\n' "$3"
        printf 'iface_rx_bytes=%s\n' "$4"
        printf 'upstream_bytes=420000\n'
        printf 'police_dropped=10\n'
        printf 'police_nodes=1\n'
        printf 'fraction_percent=%s\n' "$2"
        printf 'soc=SM6150\n'
        printf 'configured_kbps=%s\n' "${8:-256}"
        printf 'ipv6_caveat=%s\n' "${7:-0}"
        printf 'signature=%s\n' "$5"
        printf 'ts=1700000000\n'
    } > "$D/offload.probe"
}

up_line() { run_script qos_engine.sh status 2>&1 | sed -n 's/^Upload limit: //p'; }

# --- no upload limit at all ----------------------------------------------
line=$(up_line)
assert_eq "$line" "<none>" "no limit: status shows <none>"

# --- limit installed, no probe result yet ---------------------------------
run_script qos_engine.sh apply-global-up 256 wlan1 >/dev/null 2>&1
assert_eq "$(sed -n 's/^LIMIT_KPS=//p' "$D/global.up.conf")" "256" "upload policy recorded"
line=$(up_line)
assert_contains "$line" "256 kbit/s — unverified" "no probe: limit is unverified, not enforced"
assert_contains "$line" "run a speed test, then re-probe" "no probe: tells the user what to do next"
assert_not_contains "$line" "enforced" "no probe: never claims enforcement"

# --- the kernel read answers "is it in place", probe or not ----------------
# The probe verdict says how much of the upload reaches the police. It does
# not say whether a filter is installed, and neither does the policy file.
# Both facts belong in the line, including on the unverified paths.
line=$(up_line)
assert_contains "$line" "the upload filter is in the kernel at pref 999" "no probe: the line also says the filter is in the kernel"
: > "$TC_STATE/ingressfilters.wlan1"
line=$(up_line)
assert_contains "$line" "unverified" "no probe and no filter: still unverified"
assert_contains "$line" "the kernel holds no upload filter at pref 999" "no probe and no filter: the line says the limit is not in place"
run_script qos_engine.sh apply-global-up 256 wlan1 >/dev/null 2>&1

# --- a filter at the wrong rate is not the recorded limit ------------------
# Counting nodes at pref 999 without reading their rate made a node at any
# rate read as "the limit is there".
sed -i 's/police rate 256Kbit/police rate 512Kbit/' "$TC_STATE/ingressfilters.wlan1"
write_probe enforced 90 900000 1000000 "wlan1|999|256|0" ""
line=$(up_line)
assert_not_contains "$line" "— enforced" "a kernel filter at another rate is never shown as enforced"
assert_contains "$line" "512 kbit/s" "the line names the rate the kernel actually holds"
sed -i 's/police rate 512Kbit/police rate 256Kbit/' "$TC_STATE/ingressfilters.wlan1"

# --- enforced --------------------------------------------------------------
write_probe enforced 90 900000 1000000 "wlan1|999|256|0" ""
line=$(up_line)
assert_contains "$line" "256 kbit/s — enforced" "enforced: limit shown as enforced"
assert_contains "$line" "offered 900000 B, let-through ≈ 900000 B, 10 packets dropped" "enforced: offered and let-through shown (drops present)"
# With no drops the enforced line keeps the fraction wording.
sed -i 's/^police_dropped=10$/police_dropped=0/' "$D/offload.probe"
line=$(up_line)
assert_contains "$line" "police saw 90% of the upload" "enforced no drops: fraction shown"
assert_contains "$line" "pref 999" "enforced: pref shown"

# --- bypassed --------------------------------------------------------------
write_probe bypassed 10 100000 1000000 "wlan1|999|256|0" ""
line=$(up_line)
assert_contains "$line" "256 kbit/s — NOT enforced (bypassed)" "bypassed: limit shown as NOT enforced"
assert_contains "$line" "police saw 10% of the upload" "bypassed: fraction shown"
assert_contains "$line" "police +100000 B of interface +1000000 B" "bypassed: measured numbers shown"
assert_contains "$line" "pref 999" "bypassed: pref shown"
assert_contains "$line" "police stays installed" "bypassed: police stays installed, labelled a partial measure"
assert_contains "$line" "only caps the non-offloaded residue" "bypassed: residue role named"
assert_not_contains "$line" "— enforced" "bypassed: never presented as enforced"

# --- partial ---------------------------------------------------------------
write_probe partial 60 600000 1000000 "wlan1|999|256|0" ""
line=$(up_line)
assert_contains "$line" "256 kbit/s — NOT enforced (partial)" "partial: limit shown as NOT enforced"
assert_contains "$line" "police saw 60% of the upload" "partial: fraction shown"
assert_contains "$line" "only caps the traffic that reaches it" "partial: residue role named"
assert_not_contains "$line" "— enforced" "partial: never presented as enforced"

# --- inconclusive ----------------------------------------------------------
write_probe inconclusive "" "" "" "wlan1|999|256|0" "idle: only 0 bytes of interface TX in 30s"
line=$(up_line)
assert_contains "$line" "256 kbit/s — unverified" "inconclusive: limit is unverified, not enforced"
assert_contains "$line" "idle: only 0 bytes of interface TX in 30s" "inconclusive: reason shown"
assert_contains "$line" "run a speed test, then re-probe" "inconclusive: tells the user what to do next"
assert_not_contains "$line" "enforced" "inconclusive: never claims enforcement"

# --- stale probe result ----------------------------------------------------
# The verdict says enforced, but it belongs to a 512 kbit/s policy that
# no longer exists: status must not show it as current.
write_probe enforced 90 900000 1000000 "wlan1|999|512|0" ""
line=$(up_line)
assert_contains "$line" "256 kbit/s — unverified" "stale: verdict for another policy is not shown as current"
assert_contains "$line" "stale probe result" "stale: staleness named"
assert_not_contains "$line" "— enforced" "stale: never presents the old verdict as enforced"

# --- IPv6 caveat -----------------------------------------------------------
write_probe bypassed 10 100000 1000000 "wlan1|999|256|0" "" 1
line=$(up_line)
assert_contains "$line" "NOT enforced (bypassed)" "ipv6: verdict still shown"
assert_contains "$line" "lower bound for total upload" "ipv6: fraction labelled a lower bound"

# --- the shared signature matches the probe's own format -------------------
# U1's probe writes "wlan1|999|256|0" for this exact state; the honesty
# rendering must compute the same string or every verdict looks stale.
sig=$(sh -c '. "$0/scripts/common.sh" >/dev/null 2>&1; scgkeg_probe_signature wlan1' "$PROJECT_ROOT")
assert_eq "$sig" "wlan1|999|256|0" "signature helper matches the probe format"

# --- doctor (global limit) -------------------------------------------------
write_probe bypassed 10 100000 1000000 "wlan1|999|256|0" ""
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "WARN upload-probe: bypassed — configured 256 kbit/s — NOT enforced" "doctor bypassed: verdict with the configured rate"
assert_contains "$doc" "police +100000 B of interface +1000000 B" "doctor bypassed: measured numbers shown"
assert_contains "$doc" "police stays installed" "doctor bypassed: police stays installed"

write_probe enforced 90 900000 1000000 "wlan1|999|256|0" ""
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "OK   upload-probe: enforced — configured 256 kbit/s" "doctor enforced: verdict with the configured rate"
assert_contains "$doc" "offered 900000 B, let-through ≈ 900000 B (10 packets dropped, pref 999)" "doctor enforced: offered and let-through shown (drops present)"
# With no drops the doctor keeps the fraction wording.
sed -i 's/^police_dropped=10$/police_dropped=0/' "$D/offload.probe"
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "police sees 90% of the upload" "doctor enforced no drops: fraction shown"

# --- per-device-only upload limits -----------------------------------------
run_script qos_engine.sh clear-global-up >/dev/null 2>&1
run_script qos_engine.sh apply-device-up 192.168.43.5 128 wlan1 >/dev/null 2>&1
assert_eq "$(wc -l < "$D/qos.devices.up" | tr -d ' ')" "1" "one per-device upload record"
write_probe bypassed 10 100000 1000000 "wlan1|999|none|1" "" 0 none
line=$(up_line)
assert_contains "$line" "<none> (per-device limits only)" "per-device-only: no global limit, honestly labelled"
assert_contains "$line" "not measured yet" "per-device-only: says not measured, never the stale global verdict"
assert_not_contains "$line" "NOT enforced (bypassed)" "per-device-only: a verdict about a global policy is not presented"

# --- doctor (per-device only, not measured yet) ---------------------------
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "per-device caps only — not measured yet" "doctor per-device: reachable with no offload.probe (defect a)"

# --- doctor: the portal's own state, in this build's words ------------------
# A switched-off portal leaves the hotspot alone; a preview serves the page and
# intercepts nothing, which is the state the shipped build arms into and the one
# a reader must not mistake for an enforced gate.
CP_SET() { sed -i '/^portal=/d' "$SCGKEG_CONFIG_DIR/settings.conf"; printf 'portal=%s\n' "$1" >> "$SCGKEG_CONFIG_DIR/settings.conf"; }
mkdir -p "$SCGKEG_RUN_DIR"
CP_SET 0
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "OK   portal-off: off in settings.conf" "doctor portal: switched off says the hotspot is unchanged"
CP_SET 1
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "OK   portal: not armed (state=down)" "doctor portal: switched on but never armed is a plain state line"
printf 'failed to bind 192.168.43.1:80\n' > "$D/portal.error"
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "WARN portal: not armed (state=down); the last arming attempt failed at failed to bind 192.168.43.1:80" "doctor portal: a refused arming quotes the step it failed at"
rm -f "$D/portal.error"
printf 'preview|wlan1|192.168.43.1|0\n' > "$SCGKEG_RUN_DIR/portal.state"
sleep 60 & CP_PID=$!
printf '%s\n' "$CP_PID" > "$SCGKEG_RUN_DIR/portal.pid"
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "OK   portal: preview only" "doctor portal: preview says nothing is intercepted"
assert_contains "$doc" "served on 192.168.43.1" "doctor portal: preview names the address a device opens"
# A trial whose rule is gone is the silent failure the doctor exists to name.
# The guard is the trial record, not "armed": armed means the rules were found,
# so guarding on it made this warning unreachable.
printf '%s|aa:bb:cc:dd:ee:01|redirect|200|%s\n' "$(( $(date +%s) + 100 ))" "$(( $(date +%s) + 600 ))" \
    > "$SCGKEG_RUN_DIR/portal.trial"
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "a one-client trial is armed but its rule is not in the kernel" "doctor portal: a trial whose rule vanished is reported, not passed over"
rm -f "$SCGKEG_RUN_DIR/portal.trial"
kill "$CP_PID" 2>/dev/null || true
rm -f "$SCGKEG_RUN_DIR/portal.state" "$SCGKEG_RUN_DIR/portal.pid"
CP_SET 0

# --- per-device state lines (audit 3.2) ------------------------------------
# A per-device cap is read from its own police as a state: node, rate, whether
# traffic moved and whether it dropped. Only a missing node is a fault.
printf '192.168.43.5|20|128|900000|300|50|limiting|1\n' > "$D/offload.probe.devices"
st=$(run_script qos_engine.sh status 2>&1)
assert_contains "$st" "192.168.43.5: 128 kbit/s — limiting (50 of 300 seen packets dropped)" "per-device status: limiting state shown"
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "192.168.43.5 — 128 kbit/s — limiting" "per-device doctor: limiting state shown as OK"

printf '192.168.43.5|20|128|0|0|0|idle|1\n' > "$D/offload.probe.devices"
st=$(run_script qos_engine.sh status 2>&1)
assert_contains "$st" "nothing to judge yet" "per-device status: idle is not a fault"
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "nothing to judge yet" "per-device doctor: idle is not a warning"
assert_not_contains "$doc" "no police node" "per-device doctor: idle is not reported as a missing node"

printf '192.168.43.5|20|128|0|0|0|missing|1\n' > "$D/offload.probe.devices"
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "no police node at pref 20" "per-device doctor: a missing node is named as the fault it is"
rm -f "$D/offload.probe.devices"

write_probe enforced 90 900000 1000000 "wlan1|999|256|0" "" 0 none
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "per-device caps only — not measured yet" "doctor per-device: an old global verdict is not presented as current"

# No limit installed: the last verdict is history, not the current state.
rm -f "$D/global.up.conf" "$D/qos.devices.up"
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "no upload limit installed — last probe verdict was enforced (historical)" "doctor no-limit: verdict labelled historical"

# No probe file at all: the doctor says so, without inventing a verdict.
rm -f "$D/offload.probe"
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "OK   upload-probe: no probe result yet" "doctor no-probe: says so plainly"

# --- a device whose limit is IPv4-only is named in the line ----------------
# The status line said the limit was in place and said nothing about a device
# that is only limited on IPv4: the user had to read tc to find out. The line
# names the device (up to three, then counts the rest) and says why.
printf '192.168.43.5|aa:bb:cc:dd:ee:01|REACHABLE||\n2001:db8::5|aa:bb:cc:dd:ee:01|REACHABLE|wlan1|ipv6\n' > "$D/clients.snapshot"
run_script qos_engine.sh apply-device-up 192.168.43.5 128 wlan1 >/dev/null 2>&1
grep -v "protocol ipv6" "$TC_STATE/ingressfilters.wlan1" > "$TC_STATE/if.new" 2>/dev/null; mv "$TC_STATE/if.new" "$TC_STATE/ingressfilters.wlan1"
: > "$TC_STATE/fail-ipv6"
line=$(up_line)
assert_contains "$line" "IPv4 only: 1 device not limited on IPv6 (192.168.43.5: no IPv6 filter installed)" "one IPv4-only device: named, with the reason"
for n in 6 7 8; do
    printf '192.168.43.%s|aa:bb:cc:dd:ee:0%s|REACHABLE||\n2001:db8::%s|aa:bb:cc:dd:ee:0%s|REACHABLE|wlan1|ipv6\n' "$n" "$n" "$n" "$n" >> "$D/clients.snapshot"
    run_script qos_engine.sh apply-device-up "192.168.43.$n" 128 wlan1 >/dev/null 2>&1
done
line=$(up_line)
assert_contains "$line" "IPv4 only: 4 devices not limited on IPv6 (192.168.43.5, 192.168.43.6, 192.168.43.7, +1 more)" "four IPv4-only devices: three named, the rest counted"
assert_not_contains "$line" "192.168.43.8:" "four devices: the fourth is counted, not named with a reason"
rm -f "$TC_STATE/fail-ipv6"
for n in 5 6 7 8; do run_script qos_engine.sh apply-device-up "192.168.43.$n" 128 wlan1 >/dev/null 2>&1; done
line=$(up_line)
assert_not_contains "$line" "IPv4 only" "fully covered: no IPv4-only segment"

# --- a limit the kernel does not hold is not enforced ----------------------
# The probe verdict describes what was measured once, not what is installed
# now. With the probe still saying "enforced" and the kernel holding no
# upload filter, the line used to print "enforced" over a device with no
# limit. It now reads the kernel and says the limit is not in place.
rm -f "$D/qos.devices.up" "$D/qos.devices.up.v6"
run_script qos_engine.sh apply-global-up 256 wlan1 >/dev/null 2>&1
write_probe enforced 90 900000 1000000 "wlan1|999|256|0" ""
line=$(up_line)
assert_contains "$line" "— enforced" "kernel holds the node: the probe verdict is shown"
grep -v "protocol ip pref 999 " "$TC_STATE/ingressfilters.wlan1" > "$TC_STATE/if2.new" 2>/dev/null; mv "$TC_STATE/if2.new" "$TC_STATE/ingressfilters.wlan1"
line=$(up_line)
assert_not_contains "$line" "— enforced" "no node in the kernel: the line does not say enforced"
assert_contains "$line" "NOT enforced: the kernel holds no upload filter at pref 999" "no node in the kernel: the line says the limit is not in place"

finish
