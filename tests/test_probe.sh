#!/bin/sh
# Upload capability probe (U1, Phase 1: Universal Discovery Engine).
# Verdicts from mocked tc / ip counters, following the proof.sh test
# pattern: the counters are set before the run and a background writer
# changes them mid-window, so the probe measures a real delta.
set -u
. "$(dirname "$0")/lib.sh"
write_fixtures
D="$STATE/data"; mkdir -p "$D" "$STATE/config" "$STATE/run" "$STATE/log"

# Fake getprop that knows the SoC (the shared mock answers "" for these keys).
cat > "$BIN/getprop-soc" <<'SH'
#!/bin/sh
case "${1:-}" in
    ro.soc.model) echo "SM6150" ;;
    ro.board.platform) echo "sm6150" ;;
    *) echo "" ;;
esac
SH
chmod 0755 "$BIN/getprop-soc"

# Counter helpers: the mock tc/ip read these files at call time.
#   set_police PREF BYTES DROPPED — police Sent bytes / dropped packets
#   set_police PREF BYTES PKTS DROPPED — with an explicit passed-packet count
#   set_link TX RX                — interface TX / RX bytes (ip -s link);
#                                   the probe reads RX (client upload), so
#                                   the fixtures drive RX via the 2nd argument
#   set_upstream BYTES            — upstream egress Sent bytes
set_police() {
    if [ $# -ge 4 ]; then
        printf '%s %s %s %s\n' "$1" "$2" "$3" "$4" > "$TC_STATE/ingressfilterstats.wlan1"
    else
        printf '%s %s %s\n' "$1" "$2" "$3" > "$TC_STATE/ingressfilterstats.wlan1"
    fi
}
set_link() { printf '%s %s\n' "$1" "$2" > "$FIXTURE/linkstats.wlan1"; }
set_upstream() { printf '%s\n' "$1" > "$TC_STATE/qdiscstats.wlan0"; }
probe_value() { sed -n "s/^$1=//p" "$D/offload.probe" 2>/dev/null | sed -n '1p'; }

# --- probe window synchronization -------------------------------------------
# The probe takes its first counter samples, then calls its sleeper for the
# window, then takes the second samples. The old writer used a fixed
# "sleep 1" racing the probe startup: on a slow or loaded host the first
# samples landed after the writer had already changed the counters, the two
# samples matched and the verdict came out "idle" (88/59 on a cloud run vs
# 147/0 elsewhere, same commit). The sleeper is now a wrapper that touches a
# signal file after the first samples, so the writer changes the counters
# exactly inside the window, with no timing assumption about startup.
PROBE_STARTED="$TMP/probe.started"
export PROBE_STARTED
cat > "$BIN/probe-sleeper" <<'SH'
#!/bin/sh
: > "$PROBE_STARTED" 2>/dev/null || true
exec sleep "${1:-1}"
SH
chmod 0755 "$BIN/probe-sleeper"
SCGKEG_SLEEP="$BIN/probe-sleeper"
export SCGKEG_SLEEP

# probe_writer 'cmds': apply cmds once the probe has taken its first samples.
probe_writer() {
    rm -f "$PROBE_STARTED"
    ( while [ ! -f "$PROBE_STARTED" ]; do sleep 0.05; done
      eval "$1" ) &
}

# Multi-line writer for the per-protocol IPv6 counter rows.
probe_writer_ipv6() {
    rm -f "$PROBE_STARTED"
    ( while [ ! -f "$PROBE_STARTED" ]; do sleep 0.05; done
      printf '999 ip 100000 67 0
999 ipv6 800000 533 0
' > "$TC_STATE/ingressfilterstats.wlan1"
      set_link 0 1000000; set_upstream 420000 ) &
}

probe_soc_run() { SCGKEG_GETPROP="$BIN/getprop-soc" run_script datapath_probe.sh "$@"; }

# --- nothing to probe -------------------------------------------------------
out=$(run_script datapath_probe.sh probe 999 2 2>&1); rc=$?
assert_eq "$rc" "2" "no limit: probe exits 2"
assert_contains "$out" "no upload limit installed" "no limit: says so"
[ -f "$D/offload.probe" ] && fail "no limit: wrote a probe result anyway" || pass "no limit: no probe result written"

out=$(run_script datapath_probe.sh auto 2>&1); rc=$?
assert_eq "$rc" "0" "no limit: auto exits 0"
[ -f "$D/offload.probe" ] && fail "no limit: auto probed anyway" || pass "no limit: auto stays quiet"

# --- install the upload police ----------------------------------------------
run_script qos_engine.sh apply-global-up 256 wlan1 >/dev/null 2>&1
assert_eq "$(probe_value verdict 2>/dev/null)" "" "install leaves no probe result behind"
assert_contains "$(cat "$TC_STATE/ingressfilters.wlan1")" "pref 999" "police installed at pref 999"
assert_contains "$(cat "$D/global.up.conf")" "LIMIT_KPS=256" "upload policy recorded"

# auto with a limit but no client connected: not due, no probe.
out=$(run_script datapath_probe.sh auto 2>&1); rc=$?
assert_eq "$rc" "0" "no clients: auto exits 0"
[ -f "$D/offload.probe" ] && fail "no clients: auto probed anyway" || pass "no clients: auto waits for client traffic"

# A client connects; auto runs the probe (1 s window, static counters).
printf '192.168.43.5|aa:bb:cc:dd:ee:01|REACHABLE|wlan1|ipv4\n' > "$D/clients.snapshot"
set_police 999 0 0; set_link 0 0; set_upstream 0
out=$(SCGKEG_PROBE_WINDOW=1 run_script datapath_probe.sh auto 2>&1); rc=$?
assert_eq "$rc" "0" "auto never fails the supervisor"
assert_eq "$(probe_value verdict)" "inconclusive" "auto ran the probe: idle window is inconclusive"
assert_eq "$(probe_value reason)" "idle: only 0 bytes of interface RX in 1s" "idle reason names the traffic"
assert_eq "$(probe_value signature)" "wlan1|999|256|0" "signature records iface, pref, rate, device count"
# Audit 3.4: the probe and the honesty rendering compute the signature with
# one implementation (scgkeg_probe_signature in common.sh), so a verdict
# the probe records can never look stale to the status line.
assert_eq "$(probe_value signature)" \
    "$(sh -c '. "$0/scripts/common.sh" >/dev/null 2>&1; scgkeg_probe_signature wlan1' "$PROJECT_ROOT")" \
    "signature: one implementation — the probe and the honesty rendering agree"

# --- verdicts (window 2 s, writer changes the counters at 1 s) --------------
# enforced: police 900000 of interface 1000000 (90%).
set_police 999 0 0; set_link 0 0; set_upstream 0
adds_before=$(grep -c -E 'filter (add|del)|qdisc (add|del)' "$TC_STATE/calls" 2>/dev/null || true)
probe_writer 'set_police 999 900000 10; set_link 0 1000000; set_upstream 420000'
out=$(probe_soc_run probe 999 2 2>&1); rc=$?; wait
assert_eq "$rc" "0" "enforced: probe exits 0"
assert_contains "$out" "Upload probe: enforced" "enforced: verdict printed"
assert_contains "$out" "Police saw 90% of the upload" "enforced: fraction printed"
assert_contains "$out" "Upstream egress Sent: +420000 bytes" "enforced: upstream delta printed"
assert_eq "$(probe_value verdict)" "enforced" "enforced: state verdict"
assert_eq "$(probe_value police_bytes)" "900000" "enforced: police delta recorded"
assert_eq "$(probe_value iface_rx_bytes)" "1000000" "enforced: interface delta recorded"
assert_eq "$(probe_value upstream_bytes)" "420000" "enforced: upstream delta recorded"
assert_eq "$(probe_value police_dropped)" "10" "enforced: dropped packets recorded"
assert_eq "$(probe_value fraction_percent)" "90" "enforced: fraction recorded"
assert_eq "$(probe_value reason)" "not-exceeded" "enforced: reason is not-exceeded (D=10 is burst drops)"
assert_eq "$(probe_value pref)" "999" "enforced: pref recorded"
assert_eq "$(probe_value window)" "2" "enforced: window recorded"
assert_eq "$(probe_value iface)" "wlan1" "enforced: iface recorded"
assert_eq "$(probe_value soc)" "SM6150" "enforced: SoC recorded"
assert_eq "$(probe_value configured_kbps)" "256" "enforced: configured rate recorded"
assert_eq "$(probe_value ipv6_caveat)" "0" "enforced: no IPv6 caveat without an IPv6 client"
assert_eq "$(probe_value police_nodes)" "1" "enforced: one police node at the pref"
assert_contains "$(run_script datapath_probe.sh show 2>&1)" "police_nodes=1" "show: one police node at the pref"
adds_after=$(grep -c -E 'filter (add|del)|qdisc (add|del)' "$TC_STATE/calls" 2>/dev/null || true)
assert_eq "$adds_after" "$adds_before" "probe installs nothing: no filter/qdisc add or del"

# enforced + rate-limited: same 90% fraction but D=600 of 600 seen
# packets (every seen packet dropped) — the police is actively limiting.
set_police 999 0 0; set_link 0 0; set_upstream 0
probe_writer 'set_police 999 900000 600 600; set_link 0 1000000; set_upstream 420000'
out=$(probe_soc_run probe 999 2 2>&1); rc=$?; wait
assert_eq "$rc" "0" "enforced rate-limited: probe exits 0"
assert_eq "$(probe_value verdict)" "enforced" "enforced rate-limited: state verdict"
assert_eq "$(probe_value reason)" "rate-limited" "enforced rate-limited: reason recorded"
assert_eq "$(probe_value police_dropped)" "600" "enforced rate-limited: dropped packets recorded"
assert_eq "$(probe_value fraction_percent)" "90" "enforced rate-limited: fraction recorded"
# limiting boundary: D=100 of 1950 seen packets — D is 5.1% of handled,
# so limiting holds only because handled counts seen packets once
# (1950), not seen + dropped (2050): D x 20 = 2000 >= 1950 but < 2050.
# This pins the Branch S handled count against double-counting drops.
set_police 999 0 0; set_link 0 0; set_upstream 0
probe_writer 'set_police 999 900000 1950 100; set_link 0 1000000; set_upstream 420000'
out=$(probe_soc_run probe 999 2 2>&1); rc=$?; wait
assert_eq "$rc" "0" "limiting boundary: probe exits 0"
assert_eq "$(probe_value verdict)" "enforced" "limiting boundary: state verdict"
assert_eq "$(probe_value reason)" "rate-limited" "limiting boundary: reason is rate-limited (D x 20 >= seen packets)"
assert_eq "$(probe_value police_dropped)" "100" "limiting boundary: dropped packets recorded"
assert_eq "$(probe_value fraction_percent)" "90" "limiting boundary: fraction recorded"
# police_sample sums every IPv4 node at the pref: duplicate the pref-999
# IPv4 filter line (the mock prints the same Sent row for both blocks,
# one row per pref) and the probe must read the sum, not the first block.
# The IPv6 sibling at the same pref is excluded from the sum.
cp "$TC_STATE/ingressfilters.wlan1" "$TC_STATE/ingressfilters.wlan1.bak"
grep 'protocol ip pref 999' "$TC_STATE/ingressfilters.wlan1.bak" > "$TC_STATE/ingressfilters.wlan1.dup"
cat "$TC_STATE/ingressfilters.wlan1.dup" >> "$TC_STATE/ingressfilters.wlan1"
rm -f "$TC_STATE/ingressfilters.wlan1.dup"
set_police 999 0 0; set_link 0 0; set_upstream 0
probe_writer 'set_police 999 450000 0; set_link 0 1000000; set_upstream 420000'
out=$(probe_soc_run probe 999 2 2>&1); rc=$?; wait
assert_eq "$rc" "0" "aggregate sample: probe exits 0"
assert_eq "$(probe_value verdict)" "enforced" "aggregate sample: state verdict"
assert_eq "$(probe_value reason)" "not-exceeded" "aggregate sample: no drops, not limiting"
assert_eq "$(probe_value police_bytes)" "900000" "aggregate sample: both IPv4 blocks summed (450000 x 2)"
assert_eq "$(probe_value police_pkts)" "600" "aggregate sample: seen-packet counts summed (300 x 2)"
assert_eq "$(probe_value police_nodes)" "2" "aggregate sample: two IPv4 nodes counted"
assert_eq "$(probe_value fraction_percent)" "90" "aggregate sample: fraction recorded"
mv "$TC_STATE/ingressfilters.wlan1.bak" "$TC_STATE/ingressfilters.wlan1"
# bypassed: police 100000 of interface 1000000 (10%).
set_police 999 0 0; set_link 0 0; set_upstream 0
probe_writer 'set_police 999 100000 500; set_link 0 1000000; set_upstream 420000'
out=$(run_script datapath_probe.sh probe 999 2 2>&1); rc=$?; wait
assert_eq "$rc" "1" "bypassed: probe exits 1"
assert_contains "$out" "Upload probe: bypassed" "bypassed: verdict printed"
assert_contains "$out" "NOT enforced (bypassed)" "bypassed: never claimed as enforcement"
assert_eq "$(probe_value verdict)" "bypassed" "bypassed: state verdict"
assert_eq "$(probe_value fraction_percent)" "10" "bypassed: fraction recorded"

# partial: police 600000 of interface 1000000 (60%).
set_police 999 0 0; set_link 0 0; set_upstream 0
probe_writer 'set_police 999 600000 50; set_link 0 1000000; set_upstream 420000'
out=$(run_script datapath_probe.sh probe 999 2 2>&1); rc=$?; wait
assert_eq "$rc" "1" "partial: probe exits 1"
assert_contains "$out" "Upload probe: partial" "partial: verdict printed"
assert_contains "$out" "NOT enforced (partial)" "partial: never claimed as enforcement"
assert_eq "$(probe_value verdict)" "partial" "partial: state verdict"
assert_eq "$(probe_value fraction_percent)" "60" "partial: fraction recorded"

# Boundaries: exactly 80% is enforced, exactly 50% is partial.
set_police 999 0 0; set_link 0 0; set_upstream 0
probe_writer 'set_police 999 800000 0; set_link 0 1000000'
out=$(run_script datapath_probe.sh probe 999 2 2>&1); rc=$?; wait
assert_eq "$rc" "0" "exactly 80%: enforced"
assert_eq "$(probe_value verdict)" "enforced" "exactly 80%: state verdict"
set_police 999 0 0; set_link 0 0
probe_writer 'set_police 999 500000 0; set_link 0 1000000'
out=$(run_script datapath_probe.sh probe 999 2 2>&1); rc=$?; wait
assert_eq "$rc" "1" "exactly 50%: not enforced"
assert_eq "$(probe_value verdict)" "partial" "exactly 50%: partial, not bypassed"

# Diag-window regression (diag 20261206-115502): A=637238, B=637829,
# D=108, P=1524 — under Branch S the police is limiting (D is 7.1% of
# the 1524 seen packets), so the reason is rate-limited.
set_police 999 0 0; set_link 0 0; set_upstream 0
probe_writer 'set_police 999 637238 1524 108; set_link 0 637829; set_upstream 0'
out=$(run_script datapath_probe.sh probe 999 2 2>&1); rc=$?; wait
assert_eq "$rc" "0" "diag window: probe exits 0"
assert_eq "$(probe_value verdict)" "enforced" "diag window: state verdict"
assert_eq "$(probe_value reason)" "rate-limited" "diag window: reason is rate-limited (D=108 is 6.6% of handled)"
assert_eq "$(probe_value fraction_percent)" "99" "diag window: fraction recorded"
# --- robustness --------------------------------------------------------------
# Counter reset mid-window: the writer lowers the counters at 1 s.
set_police 999 500000 5; set_link 0 500000
probe_writer 'set_police 999 100 0; set_link 0 100'
out=$(run_script datapath_probe.sh probe 999 2 2>&1); rc=$?; wait
assert_eq "$rc" "2" "counter reset: probe exits 2"
assert_contains "$out" "inconclusive" "counter reset: inconclusive, not a verdict"
assert_contains "$out" "reset mid-window" "counter reset: reason names the reset"
assert_eq "$(probe_value verdict)" "inconclusive" "counter reset: state verdict, window discarded"

# Idle: static counters, 1 s window, nothing flows.
set_police 999 0 0; set_link 0 0
out=$(run_script datapath_probe.sh probe 999 1 2>&1); rc=$?
assert_eq "$rc" "2" "idle: probe exits 2"
assert_contains "$out" "idle: only 0 bytes" "idle: reason names the traffic"
assert_eq "$(probe_value verdict)" "inconclusive" "idle: state verdict"

# Direction guard: a big TX with a small RX must NOT produce a verdict.
# The probe reads RX (upload); TX is the download direction. If it read
# TX, a 1000000-byte TX would look like traffic and the police fraction
# (0/1000000) would be judged bypassed. With RX it is idle.
set_police 999 0 0; set_link 1000000 0
out=$(run_script datapath_probe.sh probe 999 1 2>&1); rc=$?
assert_eq "$rc" "2" "direction: TX traffic alone is not upload"
assert_contains "$out" "idle: only 0 bytes" "direction: RX is what the probe reads"
assert_eq "$(probe_value verdict)" "inconclusive" "direction: no verdict from TX alone"

# No police at the pref: fast failure, no window waited.
out=$(run_script datapath_probe.sh probe 500 2 2>&1); rc=$?
assert_eq "$rc" "2" "no police: probe exits 2"
assert_contains "$out" "no upload police at pref 500" "no police: reason names the pref"
assert_eq "$(probe_value verdict)" "inconclusive" "no police: state verdict"

# Pref 1 (in front of the netd BPF) is probed when asked: seed a pref-1
# filter line and counters, leave pref 999 alone.
printf 'filter parent ffff: protocol ip pref 1 u32 match u32 0x0 0x0 police rate 256Kbit burst 3000b drop flowid :1\n' \
    >> "$TC_STATE/ingressfilters.wlan1"
set_police 1 0 0; set_link 0 0
probe_writer 'set_police 1 900000 0; set_link 0 1000000'
out=$(run_script datapath_probe.sh probe 1 2 2>&1); rc=$?; wait
assert_eq "$rc" "0" "pref 1: enforced when the pref-1 police sees the traffic"
assert_eq "$(probe_value verdict)" "enforced" "pref 1: state verdict"
assert_eq "$(probe_value pref)" "1" "pref 1: pref recorded, not assumed 999"
assert_eq "$(probe_value signature)" "wlan1|1|256|0" "pref 1: signature follows the probed pref"
# The shared helper honours the pref the probe measured (audit 3.4).
assert_eq "$(sh -c '. "$0/scripts/common.sh" >/dev/null 2>&1; scgkeg_probe_signature wlan1 1' "$PROJECT_ROOT")" \
    "wlan1|1|256|0" "signature: the shared helper takes the probed pref"

# The recorded pref also comes from data/offload.pref (the U5 input):
# with no command-line pref, the file wins over the 999 default.
printf 'PREF=1\n' > "$D/offload.pref"
set_police 1 0 0; set_link 0 0
probe_writer 'set_police 1 100000 0; set_link 0 1000000'
out=$(SCGKEG_PROBE_WINDOW=2 run_script datapath_probe.sh probe 2>&1); rc=$?; wait
assert_eq "$rc" "1" "offload.pref: probe exits 1 for a bypassed pref-1 police"
assert_eq "$(probe_value pref)" "1" "offload.pref: pref read from state"
assert_eq "$(probe_value verdict)" "bypassed" "offload.pref: verdict from the recorded pref"
rm -f "$D/offload.pref"

# No upstream counters: C is unavailable, the verdict still comes from A/B.
rm -f "$TC_STATE/qdiscstats.wlan0"
set_police 999 0 0; set_link 0 0
probe_writer 'set_police 999 900000 0; set_link 0 1000000'
out=$(run_script datapath_probe.sh probe 999 2 2>&1); rc=$?; wait
assert_eq "$rc" "0" "no upstream counters: verdict still computed"
assert_eq "$(probe_value verdict)" "enforced" "no upstream counters: state verdict"
assert_eq "$(probe_value upstream_bytes)" "" "no upstream counters: C recorded empty"
assert_contains "$out" "Upstream egress: unavailable" "no upstream counters: says so"

# IPv6 node present: with an IPv6 client and an IPv6 node at the same
# pref, A aggregates the IPv4 and IPv6 police Sent together (caveat
# decision, solution 1). IPv4 alone would read bypassed (100000 of
# 1000000 = 10%), but the IPv6 node saw 800000 more, so the fraction
# is 90% and the verdict is enforced — and the caveat does not fire.
# The per-protocol rows are written directly: set_police writes one
# shared row, which the mock attributes to the IPv4 node only.
printf '192.168.43.5|aa:bb:cc:dd:ee:01|REACHABLE|wlan1|ipv4\n2001:db8::5|aa:bb:cc:dd:ee:01|REACHABLE|wlan1|ipv6\n' > "$D/clients.snapshot"
printf '999 ip 0 0 0\n999 ipv6 0 0 0\n' > "$TC_STATE/ingressfilterstats.wlan1"
set_link 0 0; set_upstream 0
probe_writer_ipv6
out=$(run_script datapath_probe.sh probe 999 2 2>&1); rc=$?; wait
assert_eq "$rc" "0" "IPv6 node present: probe exits 0"
assert_eq "$(probe_value verdict)" "enforced" "IPv6 node present: aggregated IPv4+IPv6 Sent is enforced"
assert_eq "$(probe_value police_bytes)" "900000" "IPv6 node present: A sums both protocols"
assert_eq "$(probe_value fraction_percent)" "90" "IPv6 node present: fraction from aggregated A"
assert_eq "$(probe_value ipv6_caveat)" "0" "IPv6 node present: no caveat"
# IPv6 node missing: drop the IPv6 sibling at pref 999. Now the same
# client makes the caveat fire, and the guard withholds bypassed.
cp "$TC_STATE/ingressfilters.wlan1" "$TC_STATE/ingressfilters.wlan1.bak"
grep -v 'protocol ipv6' "$TC_STATE/ingressfilters.wlan1.bak" > "$TC_STATE/ingressfilters.wlan1"
# IPv6 client: the police is IPv4-only, so the caveat is recorded.
printf '192.168.43.5|aa:bb:cc:dd:ee:01|REACHABLE|wlan1|ipv4\n2001:db8::5|aa:bb:cc:dd:ee:01|REACHABLE|wlan1|ipv6\n' \
    > "$D/clients.snapshot"
set_police 999 0 0; set_link 0 0
probe_writer 'set_police 999 900000 0; set_link 0 1000000'
out=$(run_script datapath_probe.sh probe 999 2 2>&1); rc=$?; wait
assert_eq "$rc" "0" "IPv6 client: verdict still computed"
assert_eq "$(probe_value ipv6_caveat)" "1" "IPv6 client: caveat recorded"
assert_contains "$out" "police matches IPv4 only" "IPv6 client: caveat printed"
# IPv6 caveat guards bypassed: with an IPv6 client and no IPv6 node,
# bypassed numbers (10%) are partial, not bypassed — B is an unreliable
# denominator.
printf '192.168.43.5|aa:bb:cc:dd:ee:01|REACHABLE|wlan1|ipv4\n2001:db8::5|aa:bb:cc:dd:ee:01|REACHABLE|wlan1|ipv6\n' \
    > "$D/clients.snapshot"
set_police 999 0 0; set_link 0 0; set_upstream 0
probe_writer 'set_police 999 100000 500; set_link 0 1000000; set_upstream 420000'
out=$(run_script datapath_probe.sh probe 999 2 2>&1); rc=$?; wait
assert_eq "$rc" "1" "IPv6 guard: probe exits 1"
assert_eq "$(probe_value verdict)" "partial" "IPv6 guard: bypassed numbers are partial with an IPv6 client and no IPv6 node"
assert_eq "$(probe_value fraction_percent)" "10" "IPv6 guard: fraction recorded"
assert_eq "$(probe_value ipv6_caveat)" "1" "IPv6 guard: caveat recorded"
mv "$TC_STATE/ingressfilters.wlan1.bak" "$TC_STATE/ingressfilters.wlan1"

# --- doctor delegation --------------------------------------------------------
set_police 999 0 0; set_link 0 0
probe_writer 'set_police 999 900000 0; set_link 0 1000000'
out=$(run_script doctor.sh probe-upload 999 2 2>&1); rc=$?; wait
assert_eq "$rc" "0" "doctor probe-upload: exit code follows the verdict"
assert_contains "$out" "Upload probe: enforced" "doctor probe-upload: verdict printed"

doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "upload-probe" "doctor shows the last probe result in the full run"
assert_contains "$doc" "enforced" "doctor shows the recorded verdict"

out=$(run_script datapath_probe.sh show 2>&1)
assert_contains "$out" "Upload probe result:" "show prints the last result"
assert_contains "$out" "verdict=enforced" "show prints the recorded verdict"

# --- auto: skip, re-run, running marker ---------------------------------------
# A conclusive verdict for the current policy: auto skips it.
ts_before=$(probe_value ts)
out=$(run_script datapath_probe.sh auto 2>&1); rc=$?
assert_eq "$rc" "0" "auto with a conclusive verdict: exits 0"
assert_eq "$(probe_value ts)" "$ts_before" "auto with a conclusive verdict: does not re-probe"

# An old inconclusive verdict: auto re-runs (throttle is 300 s).
awk -F= -v OFS='=' '$1 == "verdict" { $2 = "inconclusive" } $1 == "ts" { $2 = "1" } { print }' \
    "$D/offload.probe" > "$D/offload.probe.tmp" && mv "$D/offload.probe.tmp" "$D/offload.probe"
set_police 999 0 0; set_link 0 0
out=$(SCGKEG_PROBE_WINDOW=1 run_script datapath_probe.sh auto 2>&1); rc=$?
assert_eq "$rc" "0" "auto with an old inconclusive verdict: exits 0"
assert_eq "$(probe_value verdict)" "inconclusive" "auto with an old inconclusive verdict: re-probed"
[ "$(probe_value ts)" = "1" ] && fail "auto with an old inconclusive verdict: timestamp not refreshed" \
    || pass "auto with an old inconclusive verdict: timestamp refreshed"

# A live probe holds the running marker: auto skips it.
ts_before=$(probe_value ts)
printf '%s\n' "$$" > "$STATE/run/offload.probe.running"
out=$(run_script datapath_probe.sh auto 2>&1); rc=$?
assert_eq "$rc" "0" "auto while a probe runs: exits 0"
assert_eq "$(probe_value ts)" "$ts_before" "auto while a probe runs: does not start a second probe"
rm -f "$STATE/run/offload.probe.running"

# --- diag bundle ---------------------------------------------------------------
out=$(run_script diag_export.sh 2>&1); rc=$?
assert_eq "$rc" "0" "diag export exits 0"
bundle="$SCGKEG_DIAG_DIR/scgkeg-diag-$SCGKEG_DIAG_STAMP.txt"
body=$(cat "$bundle" 2>/dev/null)
assert_contains "$body" "Upload probe result:" "bundle includes the last probe result"
assert_contains "$body" "verdict=inconclusive" "bundle includes the recorded verdict"

# --- per-device upload caps (audit 3.2) ------------------------------------
# A per-device cap has no share-of-interface figure, so the probe writes a
# state report instead of a verdict, and an unjudgeable cap never reads as a
# fault.
run_script qos_engine.sh clear-global-up >/dev/null 2>&1
rm -f "$D/offload.probe" "$D/offload.probe.devices"
run_script qos_engine.sh apply-device-up 192.168.43.5 128 wlan1 >/dev/null 2>&1
dprio=$(sed -n '1s/^[^|]*|[^|]*|\([^|]*\)|.*/\1/p' "$D/qos.devices.up")
[ -n "$dprio" ] || fail "per-device: no device record with a prio"

# Limiting: traffic moved and packets were dropped.
set_police "$dprio" 0 0 0; set_link 0 0
probe_writer 'set_police "$dprio" 900000 300 50'
out=$(run_script datapath_probe.sh probe "" 2 2>&1); rc=$?; wait
assert_eq "$rc" "0" "per-device limiting: probe exits 0"
assert_contains "$out" "Per-device upload probe" "per-device limiting: report named"
assert_contains "$out" "limiting — 900000 B seen" "per-device limiting: state and numbers shown"
assert_contains "$out" "no share-of-interface figure" "per-device limiting: says why there is no fraction"
assert_contains "$(cat "$D/offload.probe.devices" 2>/dev/null)" "|limiting|" "per-device limiting: state recorded"
assert_not_contains "$(cat "$D/offload.probe" 2>/dev/null)" "verdict=enforced" "per-device limiting: no global verdict written"

# Not limiting: traffic moved, no drops.
set_police "$dprio" 0 0 0; set_link 0 0
probe_writer 'set_police "$dprio" 900000 300 0'
out=$(run_script datapath_probe.sh probe "" 2 2>&1); rc=$?; wait
assert_eq "$rc" "0" "per-device not-limiting: probe exits 0"
assert_contains "$out" "traffic flowing and no drops" "per-device not-limiting: says so"
assert_contains "$(cat "$D/offload.probe.devices" 2>/dev/null)" "|not-limiting|" "per-device not-limiting: state recorded"

# Idle: no traffic through the device's police. Not a fault.
out=$(run_script datapath_probe.sh probe "" 2 2>&1); rc=$?
assert_contains "$out" "no traffic through its police" "per-device idle: nothing to judge, plainly"
assert_not_contains "$out" "fault" "per-device idle: never reads as a fault"
assert_contains "$(cat "$D/offload.probe.devices" 2>/dev/null)" "|idle|" "per-device idle: state recorded"

# Missing node at the recorded pref: this one is a real fault.
rm -f "$TC_STATE/ingressfilterstats.wlan1"
out=$(run_script datapath_probe.sh probe "" 1 2>&1); rc=$?
assert_contains "$out" "no police node at pref $dprio" "per-device missing: names the missing node"
assert_contains "$(cat "$D/offload.probe.devices" 2>/dev/null)" "|missing|" "per-device missing: state recorded"

# show must read the device file, not offload.probe (defect c).
set_police "$dprio" 900000 300 50
out=$(run_script datapath_probe.sh show 2>&1); rc=$?
assert_eq "$rc" "0" "per-device show: exits 0"
assert_contains "$out" "Per-device upload probe result" "per-device show: names the device result"
assert_contains "$out" "192.168.43.5" "per-device show: shows the device line"
assert_not_contains "$out" "no result yet" "per-device show: does not claim there is no result"

# auto must not re-probe on every tick, and must still probe when stale
# (defect b). The freshness record is the ts field of the device file.
printf '192.168.43.5|%s|128|1|1|0|not-limiting|%s\n' "$dprio" "$(date +%s)" > "$D/offload.probe.devices"
before=$(cat "$D/offload.probe.devices")
printf '1\n' > "$D/clients.snapshot"
out=$(run_script datapath_probe.sh auto 2>&1); rc=$?
assert_eq "$rc" "0" "per-device auto: exits 0"
assert_eq "$(cat "$D/offload.probe.devices")" "$before" "per-device auto: fresh state is not re-probed"
printf '192.168.43.5|%s|128|1|1|0|not-limiting|1\n' "$dprio" > "$D/offload.probe.devices"
set_police "$dprio" 900000 300 50
out=$(run_script datapath_probe.sh auto 2>&1); rc=$?
assert_eq "$rc" "0" "per-device auto stale: exits 0"
new_ts=$(tail -n 1 "$D/offload.probe.devices" | cut -d'|' -f8)
[ -n "$new_ts" ] && [ "$new_ts" -gt 1 ] 2>/dev/null && pass "per-device auto stale: re-probes and refreshes the state" \
    || fail "per-device auto stale: did not re-probe a stale state (ts=$new_ts)"

# A zero-size global.up.conf must take the same path as no file at all, in a
# manual probe too (review round two): -f in probe_cmd let a manual probe fall
# into the global path and write the false "no upload police at pref 999".
: > "$D/global.up.conf"
set_police "$dprio" 900000 300 50
out=$(run_script datapath_probe.sh probe "" 1 2>&1); rc=$?
assert_contains "$out" "Per-device upload probe" "empty global.up.conf: manual probe takes the device path"
assert_not_contains "$out" "no upload police at pref" "empty global.up.conf: no false global inconclusive"
rm -f "$D/global.up.conf"

finish