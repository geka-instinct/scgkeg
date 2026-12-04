#!/bin/sh
# Dependencies: a missing system tool falls back to KernelSU's BusyBox applet.
set -u
. "$(dirname "$0")/lib.sh"

# A fake BusyBox that lists one applet and runs it.
BB="$TMP/fakebusybox"
cat > "$BB" <<'SH'
#!/bin/sh
if [ "${1:-}" = "--list" ]; then printf 'zzdeptool\nawk\n'; exit 0; fi
tool=$1; shift
printf 'bb:%s:%s\n' "$tool" "$*"
SH
chmod 0755 "$BB"

out=$(env KSU_BUSYBOX="$BB" SCGKEG_RUN_DIR="$TMP/run2" SCGKEG_STATE_DIR="$TMP/st2" \
    "$TEST_SH" -c ". '$PROJECT_ROOT/scripts/common.sh'; find_cmd zzdeptool /nonexistent/zzdeptool" 2>&1)
assert_contains "$out" "/shim/zzdeptool" "a tool missing from the system resolves to a BusyBox shim path"
shim=$(printf '%s\n' "$out" | tail -1)
[ -x "$shim" ] && pass "the shim is an executable file" || fail "the shim is not executable: $shim"
assert_eq "$("$shim" a b)" "bb:zzdeptool:a b" "the shim runs the BusyBox applet with the arguments"

out=$(env KSU_BUSYBOX="$TMP/nope" SCGKEG_RUN_DIR="$TMP/run3" \
    "$TEST_SH" -c ". '$PROJECT_ROOT/scripts/common.sh'; find_cmd zzmissing /nonexistent/zzmissing" 2>&1 | tail -1)
assert_eq "$out" "/nonexistent/zzmissing" "with no system tool and no BusyBox the old fallback path is returned"

# --- doctor ingress probe --------------------------------------------------
# The doctor used to claim "ingress policing available" from the tc binary
# kind alone. It now installs a real probe filter at pref 500 on the
# hotspot interface and reports ok only when the filter installs, shows
# up, and is removed again. The hotspot fixtures are needed for detect.
write_fixtures
mkdir -p "$TC_STATE"
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan1"
rm -f "$TC_STATE/ingressfilters.wlan1" "$TC_STATE/calls"
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "tc-ingress" "doctor reports the ingress probe"
assert_contains "$doc" "probe filter installed, verified and removed on wlan1" "doctor probe passes on a shared clsact hook"
assert_not_contains "$(cat "$TC_STATE/ingressfilters.wlan1" 2>/dev/null)" "pref 500" "probe filter is gone after the doctor run"
grep -q 'filter add dev wlan1 ingress protocol ip pref 500' "$TC_STATE/calls" && pass "doctor probe installs via the ingress selector" || fail "doctor probe did not use the ingress selector"
grep -q 'filter del dev wlan1 ingress pref 500' "$TC_STATE/calls" && pass "doctor probe removes via the ingress selector" || fail "doctor probe did not remove via the ingress selector"
grep -q 'filter add dev wlan1 parent ffff:' "$TC_STATE/calls" && fail "doctor probe used parent ffff: on clsact" || pass "doctor probe never uses parent ffff: on clsact"

# A taken probe slot is a warning, and nothing is touched.
printf 'filter parent ffff: protocol ip pref 500 u32 match u32 0x0 0x0 police rate 100Kbit burst 3000b drop flowid :1\n' > "$TC_STATE/ingressfilters.wlan1"
rm -f "$TC_STATE/calls"
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "probe slot pref 500 is already in use" "doctor warns when the probe slot is busy"
grep -q 'filter add dev wlan1 ingress protocol ip pref 500' "$TC_STATE/calls" && fail "doctor probe installed over an occupied slot" || pass "doctor probe installs nothing when the slot is busy"
rm -f "$TC_STATE/ingressfilters.wlan1"

# BusyBox tc cannot police at all: warn, do not probe.
rm -f "$TC_STATE/calls"
doc=$(SCGKEG_TC_HTB_OVERRIDE=0 "$TEST_SH" "$PROJECT_ROOT/scripts/doctor.sh" 2>&1 || true)
assert_contains "$doc" "BusyBox tc has no police action" "doctor warns about BusyBox tc instead of probing"
grep -q 'filter add dev wlan1' "$TC_STATE/calls" 2>/dev/null && fail "doctor probe ran on BusyBox tc" || pass "doctor probe does not run on BusyBox tc"

# No hotspot interface: the probe cannot run, and the doctor says so
# instead of claiming availability.
cat > "$FIXTURE/addrs" <<'EOF'
1: lo    inet 127.0.0.1/8 scope host lo
4: wlan0    inet 192.168.1.24/24 brd 192.168.1.255 scope global wlan0
EOF
cat > "$FIXTURE/links" <<'EOF'
1: lo: <LOOPBACK,UP>
4: wlan0: <BROADCAST,UP>
EOF
rm -f "$TC_STATE/calls"
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "no hotspot interface detected" "doctor reports no hotspot interface"
assert_contains "$doc" "ingress policing not verified" "doctor does not claim ingress policing without an interface"

finish
