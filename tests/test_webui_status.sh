#!/bin/sh
# WebUI startup bundle (scripts/webui_status.sh).
#
# The bundle is what makes the WebUI's first paint one root call instead of
# sixteen. What this test pins:
#   * the framing contract: every section appears exactly once, in order, with
#     a byte length that matches its payload, so a payload containing the
#     marker text cannot split a section (the node harness
#     tests/webui_startup_test.mjs owns the parser side of the same contract);
#   * payload fidelity: each section is byte-identical to running that read on
#     its own, so the page's parsers see exactly what they saw before;
#   * failure isolation: a failing read reports its own status and the rest of
#     the bundle still arrives, and a hung read is killed at its own budget
#     instead of holding the first paint;
#   * it always exits 0 and emits every header.
set -u
. "$(dirname "$0")/lib.sh"

MOD="$TMP/mod"
SCRIPTS="$MOD/scripts"
mkdir -p "$SCRIPTS"

cp "$PROJECT_ROOT/scripts/webui_status.sh" "$SCRIPTS/webui_status.sh"
chmod 0755 "$SCRIPTS/webui_status.sh"

# Stub reads: each prints one distinguishable line so a section can be matched
# to the command that produced it.
write_stub() {
    printf '#!/bin/sh\n%s\n' "$2" > "$SCRIPTS/$1"
    chmod 0755 "$SCRIPTS/$1"
}
write_stub hotspot.sh 'echo wlan0'
write_stub qos_engine.sh 'case "$1" in capabilities) printf "tc_available=1\ntc_htb=1\n" ;; kernel-state) printf "upload=in place\ndownload=in place\niface=%s\n" "$2" ;; *) printf "Mode=global\nSaved policy=20000\n" ;; esac'
write_stub device_manager.sh 'printf "192.168.43.5|aa:bb:cc:dd:ee:ff|20000\n"'
write_stub portal.sh 'case "$1" in status) printf "state=armed iface=wlan0 gateway=192.168.43.1 clients=1 server=alive enabled=yes\n" ;; list) printf "aa:bb:cc:dd:ee:ff|phone|1700000000|1700000001|active\n" ;; pending) printf "aa:bb:cc:dd:ee:01|192.168.43.5|REACHABLE\n" ;; esac'
write_stub timers.sh 'printf "global|-|600|restore||\n"'
write_stub offload.sh 'exit 1'
write_stub connectivity.sh 'printf "ok|reachable\n"'
write_stub database.sh 'printf "x\n" >> "$SCGKEG_TEST_DB_CALLS"; case "$1" in list) printf "interval=15\\nallow_replace_foreign=0\\nmanage_offload=1\\nstrict_dual_stack=0\\nrollback_auto=1\\nportal_registration_days=30\\nunknown_setting=ignored\\n" ;; esac'

run_bundle() {
    SCGKEG_TEST_DB_CALLS="$TMP/db-call-counter" \
        SCGKEG_WEBUI_SECTION_TIMEOUT=${1:-6} SCGKEG_WEBUI_BUNDLE_TIMEOUT=${2:-20} \
        "$TEST_SH" "$SCRIPTS/webui_status.sh" 2>&1
}

# The framing assertion: for every header, the announced byte count must equal
# the bytes that follow it. This is what makes marker text inside a payload
# harmless. Reads the bundle from a file, never from $( ), which strips the
# trailing newline that separates the last payload from the end of the stream.
framing_check() {
    awk '
        /^@@S / {
            if (inpay && got - 1 != want) { printf "section %s: %s bytes announced, %s present\n", name, want, got - 1; bad = 1 }
            name = $2; want = $4; got = 0; inpay = 1; next
        }
        { if (inpay) got += length($0) + 1 }
        END { if (inpay && got - 1 != want) { printf "section %s: %s bytes announced, %s present\n", name, want, got - 1; bad = 1 } ; exit bad }
    ' "$1" > "$TMP/framing.txt" 2>&1
}

# Section payload for the well-formed bundle (the hostile-payload case below
# cannot use this: a line-based reader would see the marker inside a payload
# as a header, which is exactly what the length prefix prevents).
section_payload() {
    awk -v want="$2" '
        /^@@S / { cur = $2; collecting = (cur == want); next }
        collecting { print }
    ' "$1"
}

# --- framing ---------------------------------------------------------------
run_bundle > "$TMP/bundle.out" 2>&1
rc=$?
out=$(cat "$TMP/bundle.out")
assert_eq "$rc" "0" "the bundle exits 0"
names=$(printf '%s\n' "$out" | sed -n 's/^@@S \([a-z-]*\) .*/\1/p' | tr '\n' ' ')
assert_eq "$names" "meta iface capabilities qos devices portal timers kernel offload connectivity settings " \
    "every section appears exactly once, in the order the page reads them"
assert_eq "$(wc -l < "$TMP/db-call-counter" | tr -d ' ')" "1" "the six settings are fetched in one database process"
if framing_check "$TMP/bundle.out"; then
    pass "every section's announced byte count matches its payload"
else
    fail "section framing: $(cat "$TMP/framing.txt")"
fi

# --- payload fidelity ------------------------------------------------------
assert_eq "$(section_payload "$TMP/bundle.out" iface)" "wlan0" "iface payload is the interface read's own output"
assert_eq "$(section_payload "$TMP/bundle.out" capabilities)" "tc_available=1
tc_htb=1" "capabilities payload is byte-identical to the read"
assert_eq "$(section_payload "$TMP/bundle.out" devices)" "192.168.43.5|aa:bb:cc:dd:ee:ff|20000" "devices payload is byte-identical to the read"
assert_contains "$(section_payload "$TMP/bundle.out" portal)" "state=armed iface=wlan0" "the portal section carries the gate state"
assert_contains "$(section_payload "$TMP/bundle.out" portal)" "client|aa:bb:cc:dd:ee:ff|phone|1700000000|1700000001|active" "the portal section lists a registered client"
assert_contains "$(section_payload "$TMP/bundle.out" portal)" "pending|aa:bb:cc:dd:ee:01|192.168.43.5|REACHABLE" "the portal section lists a connected but unregistered client"
assert_eq "$(section_payload "$TMP/bundle.out" kernel)" "upload=in place
download=in place
iface=wlan0" "kernel state was read for the interface the bundle found"
assert_eq "$(section_payload "$TMP/bundle.out" settings)" "interval=15
allow_replace_foreign=0
manage_offload=1
strict_dual_stack=0
rollback_auto=1
portal_registration_days=30" "all exposed settings arrive in one section"

# offload answers with its exit code alone: the section status must carry it.
offload_header=$(printf '%s\n' "$out" | sed -n 's/^@@S offload \([0-9]*\) .*/\1/p')
assert_eq "$offload_header" "1" "the offload section carries the read's exit code as its status"

# --- a payload that contains the marker text ------------------------------
printf '#!/bin/sh\nprintf "@@S qos 0 4\\nno\\n"\n' > "$SCRIPTS/device_manager.sh"
chmod 0755 "$SCRIPTS/device_manager.sh"
run_bundle > "$TMP/hostile.out" 2>&1
hostile_len=$(sed -n 's/^@@S devices 0 \([0-9]*\)$/\1/p' "$TMP/hostile.out")
assert_eq "$hostile_len" "15" "a payload containing the marker text is framed by its true byte count"
if grep -F -q '@@S qos 0 4' "$TMP/hostile.out"; then
    pass "a payload containing the marker text arrives intact on the wire"
else
    fail "a payload containing the marker text was altered"
fi
# Eleven real headers plus the marker text that sits inside the devices payload.
# That the parser still sees ten sections is asserted in the node harness,
# which reads the length prefix the way api.js does.
header_count=$(sed -n 's/^@@S \([a-z-]*\) .*/\1/p' "$TMP/hostile.out" | wc -l | tr -d ' ')
assert_eq "$header_count" "12" "the marker inside a payload stays inside the payload on the wire"

# --- a failing read -------------------------------------------------------
printf '#!/bin/sh\nprintf "device_manager: no such device\\n" >&2\nexit 4\n' > "$SCRIPTS/device_manager.sh"
chmod 0755 "$SCRIPTS/device_manager.sh"
run_bundle > "$TMP/failing.out" 2>&1
out=$(cat "$TMP/failing.out")
dev_header=$(printf '%s\n' "$out" | sed -n 's/^@@S devices \([0-9]*\) .*/\1/p')
assert_eq "$dev_header" "4" "a failing read reports its own exit code"
assert_eq "$(section_payload "$TMP/failing.out" devices)" "device_manager: no such device" "a failing read's message is carried in its section"
assert_eq "$(section_payload "$TMP/failing.out" qos)" "Mode=global
Saved policy=20000" "the reads after a failing one still arrive"
assert_eq "$(section_payload "$TMP/failing.out" settings)" "interval=15
allow_replace_foreign=0
manage_offload=1
strict_dual_stack=0
rollback_auto=1
portal_registration_days=30" "all settings still arrive after a failing section"

# --- a hung read ----------------------------------------------------------
printf '#!/bin/sh\nsleep 30\nprintf "too late\\n"\n' > "$SCRIPTS/device_manager.sh"
chmod 0755 "$SCRIPTS/device_manager.sh"
start=$(date -u +%s)
run_bundle 2 20 > "$TMP/hung.out" 2>&1
elapsed=$(( $(date -u +%s) - start ))
out=$(cat "$TMP/hung.out")
dev_header=$(printf '%s\n' "$out" | sed -n 's/^@@S devices \([0-9]*\) .*/\1/p')
assert_eq "$dev_header" "124" "a hung read is killed and reports 124"
if [ "$elapsed" -lt 15 ]; then
    pass "a hung read does not hold the bundle (${elapsed}s, budget 2s per read)"
else
    fail "a hung read held the bundle for ${elapsed}s"
fi
assert_eq "$(section_payload "$TMP/hung.out" qos)" "Mode=global
Saved policy=20000" "the reads after a hung one still arrive"

# --- the bundle budget ----------------------------------------------------
printf '#!/bin/sh\nsleep 30\n' > "$SCRIPTS/device_manager.sh"
printf '#!/bin/sh\nsleep 30\n' > "$SCRIPTS/timers.sh"
chmod 0755 "$SCRIPTS/device_manager.sh" "$SCRIPTS/timers.sh"
run_bundle 2 4 > "$TMP/budget.out" 2>&1
skipped=$(sed -n 's/^@@S \([a-z-]*\) 3 .*/\1/p' "$TMP/budget.out" | tr '\n' ' ')
case "$skipped" in
    *settings*) pass "once the bundle budget is spent the remaining reads report skipped (3): ${skipped}" ;;
    *) fail "the bundle budget did not skip the remaining reads: ${skipped:-none}" ;;
esac
header_count=$(sed -n 's/^@@S \([a-z-]*\) .*/\1/p' "$TMP/budget.out" | wc -l | tr -d ' ')
assert_eq "$header_count" "11" "every section header is still emitted after the budget is spent"

# --- the module dir the bundle reports is the one it ran from -------------
assert_eq "$(sed -n 's/^module_dir=//p' "$TMP/bundle.out")" "$MOD" \
    "the meta section reports the module dir the bundle ran from"

finish
