#!/bin/sh
# The captive portal's teardown paths, on their own because this is the case
# that can brick a hotspot: a gate left in FORWARD with no state record blocks
# every client and nothing on the phone knows it is there.
#
# Covered here:
#   - down with a live state record, and down twice (idempotent)
#   - down with the record already gone (a crash, or a state dir removed by a
#     half-finished uninstall) still removes the gate
#   - sweep removes a leftover chain and jump that no record claims
#   - tick takes the gate down when the hotspot interface goes away
#   - uninstall.sh removes the gate before it removes the state it needs
set -u
# This suite covers the teardown of the full forwarding gate, which an enabled
# shipped build no longer arms by default: it arms into preview. Without the
# full-gate switch the scenarios below would exercise the preview path and the
# teardown they exist to prove would never run.
export SCGKEG_PORTAL_TEST_FULL_GATE=1
. "$(dirname "$0")/lib.sh"
write_fixtures

PORTAL="$PROJECT_ROOT/scripts/portal.sh"
RUN="$SCGKEG_RUN_DIR"
DATA="$SCGKEG_DATA_DIR"
SETTINGS="$SCGKEG_CONFIG_DIR/settings.conf"
LOG="$IPT_STATE/log"
IFACE=wlan1
GW=192.168.43.1

mkdir -p "$RUN" "$DATA" "$SCGKEG_CONFIG_DIR" "$SCGKEG_LOG_DIR" 2>/dev/null || true

cat > "$BIN/portal-httpd-stub" <<'EOF'
#!/bin/sh
while :; do sleep 1; done
EOF
cat > "$BIN/portal-probe-stub" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$BIN/fast-sleep" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod 0755 "$BIN/portal-httpd-stub" "$BIN/portal-probe-stub" "$BIN/fast-sleep"

# The IPv6 gate shares the mock binary with its own state directory, so the
# teardown paths remove a real v6 chain instead of finding the host's.
export IPT6_STATE="$TMP/ipt6state"
mkdir -p "$IPT6_STATE"
cat > "$BIN/ip6tables" <<'EOF6'
#!/bin/sh
IPT_STATE="${IPT6_STATE:-$IPT_STATE}"
export IPT_STATE
exec "$(dirname "$0")/iptables" "$@"
EOF6
chmod 0755 "$BIN/ip6tables"
export SCGKEG_IP6TABLES="$BIN/ip6tables"

export SCGKEG_HTTPD="$BIN/portal-httpd-stub"
export SCGKEG_PORTAL_PROBE="$BIN/portal-probe-stub"
export SCGKEG_SLEEP="$BIN/fast-sleep"

reset_env() {
    # uninstall.sh removes the whole state directory on a clean run, so every
    # reset has to put its directories back, not only the iptables mock state.
    mkdir -p "$RUN" "$DATA" "$SCGKEG_CONFIG_DIR" "$SCGKEG_LOG_DIR" 2>/dev/null || true
    rm -rf "$IPT_STATE" "$IPT6_STATE"
    mkdir -p "$IPT_STATE" "$IPT6_STATE"
    rm -f "$RUN/portal.state" "$RUN/portal.pid" "$DATA/portal.error"
    rm -rf "$DATA/portal"
    : > "$SETTINGS"
    printf 'portal=1\n' >> "$SETTINGS"
    printf '%s\n' "$IFACE" > "$RUN/active_iface"
}

ipt_show() {
    "$BIN/iptables" -t "${1:-filter}" -S 2>/dev/null
}

ipt6_show() {
    IPT6_STATE="$IPT6_STATE" "$BIN/ip6tables" -S 2>/dev/null
}

count_log() {
    if [ -f "$LOG" ]; then
        grep -c -e "$1" "$LOG" 2>/dev/null || true
    else
        printf '0\n'
    fi
}

# --- down with a live record ------------------------------------------------

reset_env
run_script portal.sh arm >/dev/null 2>&1
assert_contains "$(ipt_show filter)" "-j SCGKEG_PORTAL" "the gate is armed before teardown"
assert_contains "$(cat "$RUN/portal.state" 2>/dev/null)" "armed|$IFACE|$GW" "the armed record names the interface and the gateway"
assert_contains "$("$TEST_SH" "$PORTAL" status 2>/dev/null)" "state=armed" "the engine reports armed before teardown begins"
server_pid=$(sed -n '1p' "$RUN/portal.pid" 2>/dev/null)
run_script portal.sh down >/dev/null 2>&1
assert_eq "$?" "0" "down returns success"
assert_not_contains "$(ipt_show filter)" "SCGKEG_PORTAL" "down removes the chain and the jump"
assert_not_contains "$(ipt_show nat)" "SCGKEG_PORTAL_NAT" "down removes the nat chain and the redirect"
assert_not_contains "$(ipt6_show)" "SCGKEG_PORTAL6" "down removes the IPv6 chain and its jump"
[ -f "$RUN/portal.state" ] && fail "down leaves no state record behind" || pass "down leaves no state record behind"
_alive=0
if [ -n "$server_pid" ] && kill -0 "$server_pid" 2>/dev/null; then
    _st=$(sed -n 's/^.*) \([A-Za-z]\).*/\1/p' "/proc/$server_pid/stat" 2>/dev/null || true)
    [ "$_st" = "Z" ] || _alive=1
fi
assert_eq "$_alive" "0" "down stops the portal server"
[ -f "$RUN/portal.pid" ] && fail "down removes the pid file" || pass "down removes the pid file"
assert_eq "$(count_log '-P ')" "0" "teardown never writes a policy rule"

# twice: the second call has nothing to remove and still succeeds
run_script portal.sh down >/dev/null 2>&1
assert_eq "$?" "0" "down is idempotent"
assert_eq "$(count_log '-P ')" "0" "the second down writes no policy rule either"

# preview down with no iptables must not hang: preview installed no gate
reset_env
run_script portal.sh arm preview >/dev/null 2>&1
assert_contains "$(cat "$RUN/portal.state" 2>/dev/null)" "preview|$IFACE|$GW" "preview record is written"
env SCGKEG_IPTABLES="$BIN/nonexistent" "$TEST_SH" "$PORTAL" down >/dev/null 2>&1
assert_eq "$?" "0" "preview down succeeds when iptables is missing"
[ -f "$RUN/portal.state" ] && fail "preview down with missing iptables leaves state behind" || pass "preview down with missing iptables clears state"
[ -f "$RUN/portal.pid" ] && fail "preview down with missing iptables leaves the pid file" || pass "preview down with missing iptables stops the server"
assert_contains "$(cat "$SCGKEG_LOG_FILE" 2>/dev/null)" "preview installed no rules" "the log explains preview teardown without iptables"

# a failed removal must be reported, not hidden: down fails, leaves the chain
# and keeps the state record and server for a retry.
reset_env
run_script portal.sh arm >/dev/null 2>&1
env IPT_FAIL="-X SCGKEG_PORTAL" "$TEST_SH" "$PORTAL" down >/dev/null 2>&1
assert_eq "$?" "1" "down fails when a chain cannot be removed"
"$BIN/iptables" -S SCGKEG_PORTAL >/dev/null 2>&1
assert_eq "$?" "0" "the unremoved chain is still visible"
[ -f "$RUN/portal.state" ] && pass "failed down keeps the state record" || fail "failed down cleared the state record"
[ -f "$RUN/portal.pid" ] && pass "failed down keeps the server pid file" || fail "failed down stopped and forgot the server"
run_script portal.sh down >/dev/null 2>&1
assert_eq "$?" "0" "down succeeds after the removal failure clears"
assert_not_contains "$(ipt_show filter)" "SCGKEG_PORTAL" "the retry removes the gate"
"$BIN/iptables" -S SCGKEG_PORTAL >/dev/null 2>&1
assert_eq "$?" "1" "the retry removes the chain"
[ -f "$RUN/portal.state" ] && fail "retry down leaves no state record" || pass "retry down leaves no state record"

# a missing iptables while armed cannot tell us whether rules remain: keep
# the state record and server rather than calling cleanup clean.
reset_env
run_script portal.sh arm >/dev/null 2>&1
env SCGKEG_IPTABLES="$BIN/nonexistent" "$TEST_SH" "$PORTAL" down >/dev/null 2>&1
assert_eq "$?" "1" "down fails when iptables is missing while armed"
[ -f "$RUN/portal.state" ] && pass "missing iptables keeps the state record" || fail "missing iptables cleared the state record"
[ -f "$RUN/portal.pid" ] && pass "missing iptables keeps the server pid file" || fail "missing iptables stopped the server"
assert_contains "$(cat "$SCGKEG_LOG_FILE" 2>/dev/null)" "iptables is unavailable; cannot tell whether portal rules remain" "the log says iptables is unavailable"
assert_contains "$(ipt_show filter)" "-j SCGKEG_PORTAL" "the armed gate is still there after the missing-binary failure"
run_script portal.sh down >/dev/null 2>&1
assert_eq "$?" "0" "down succeeds when iptables returns"
[ -f "$RUN/portal.state" ] && fail "retry after missing iptables leaves no state record" || pass "retry after missing iptables leaves no state record"

# a failed -S listing is also "cannot tell", not an empty ruleset
reset_env
run_script portal.sh arm >/dev/null 2>&1
env IPT_FAIL="-S" "$TEST_SH" "$PORTAL" down >/dev/null 2>&1
assert_eq "$?" "1" "down fails when iptables -S fails"
[ -f "$RUN/portal.state" ] && pass "failed -S keeps the state record" || fail "failed -S cleared the state record"
[ -f "$RUN/portal.pid" ] && pass "failed -S keeps the server pid file" || fail "failed -S stopped the server"
assert_contains "$(cat "$SCGKEG_LOG_FILE" 2>/dev/null)" "could not read iptables to tell whether portal rules remain" "the log says iptables could not be read"
run_script portal.sh down >/dev/null 2>&1
assert_eq "$?" "0" "down succeeds when iptables listing works again"
[ -f "$RUN/portal.state" ] && fail "retry after failed -S leaves no state record" || pass "retry after failed -S leaves no state record"

# --- down with the record gone (the crash case) -----------------------------

reset_env
run_script portal.sh arm >/dev/null 2>&1
rm -f "$RUN/portal.state"
assert_contains "$(ipt_show filter)" "-j SCGKEG_PORTAL" "the gate survives the lost record, as on a crash"
run_script portal.sh down >/dev/null 2>&1
assert_not_contains "$(ipt_show filter)" "SCGKEG_PORTAL" "down removes a gate that no record claims"
assert_not_contains "$(ipt_show nat)" "SCGKEG_PORTAL_NAT" "down removes the unrecorded nat chain too"
assert_eq "$(count_log '-P ')" "0" "the crash-path teardown writes no policy rule"

# --- sweep: the orphan path -------------------------------------------------

reset_env
run_script portal.sh arm >/dev/null 2>&1
rm -f "$RUN/portal.state"
run_script portal.sh sweep >/dev/null 2>&1
assert_eq "$?" "0" "sweep reports that it removed something"
assert_not_contains "$(ipt_show filter)" "SCGKEG_PORTAL" "sweep removes a leftover chain"
assert_not_contains "$(ipt_show nat)" "SCGKEG_PORTAL_NAT" "sweep removes a leftover nat chain"
assert_contains "$(cat "$SCGKEG_LOG_FILE" 2>/dev/null)" "leftover" "sweep says what it removed"

# sweep must not report a failed cleanup as success
reset_env
run_script portal.sh arm >/dev/null 2>&1
rm -f "$RUN/portal.state"
env IPT_FAIL="-X SCGKEG_PORTAL" "$TEST_SH" "$PORTAL" sweep >/dev/null 2>&1
assert_eq "$?" "1" "sweep fails when a leftover chain cannot be removed"
"$BIN/iptables" -S SCGKEG_PORTAL >/dev/null 2>&1
assert_eq "$?" "0" "the leftover chain remains after failed sweep"
assert_contains "$(cat "$SCGKEG_LOG_FILE" 2>/dev/null)" "could not remove all portal rules" "the failed sweep says why"
run_script portal.sh sweep >/dev/null 2>&1
assert_eq "$?" "0" "sweep succeeds once removal works"
assert_not_contains "$(ipt_show filter)" "SCGKEG_PORTAL" "the retry removes the leftover chain"
"$BIN/iptables" -S SCGKEG_PORTAL >/dev/null 2>&1
assert_eq "$?" "1" "the retry removes the leftover chain itself"

# a clean phone is left alone
reset_env
run_script portal.sh sweep >/dev/null 2>&1
assert_eq "$?" "1" "sweep with nothing left to remove returns 1"
assert_not_contains "$(ipt_show filter)" "SCGKEG_PORTAL" "sweep installs nothing on a clean phone"

# --- the hotspot going away takes the gate with it -------------------------

reset_env
run_script portal.sh arm >/dev/null 2>&1
rm -f "$RUN/active_iface"
run_script portal.sh tick >/dev/null 2>&1
assert_not_contains "$(ipt_show filter)" "SCGKEG_PORTAL" "tick takes the gate down when the hotspot interface is gone"
assert_not_contains "$(ipt_show nat)" "SCGKEG_PORTAL_NAT" "tick takes the nat redirect down with it"
assert_contains "$(cat "$SCGKEG_LOG_FILE" 2>/dev/null)" "interface is gone" "the log says why the gate came down"
assert_eq "$(count_log '-P ')" "0" "the hotspot-gone path writes no policy rule"

# --- uninstall --------------------------------------------------------------

reset_env
run_script portal.sh arm >/dev/null 2>&1
run_script portal.sh register aa:bb:cc:dd:ee:01 "phone" >/dev/null 2>&1
assert_contains "$(ipt_show filter)" "-j SCGKEG_PORTAL" "the gate is armed before uninstall"
# uninstall.sh removes the whole state directory on a clean run, and its log
# lives inside it. The log is a symlink to a file outside the state dir so the
# content survives the removal and can be read here.
UNINSTALL_LOG="$TMP/uninstall-portal.log"
rm -f "$UNINSTALL_LOG" "$SCGKEG_LOG_DIR/uninstall.log"
: > "$UNINSTALL_LOG"
ln -s "$UNINSTALL_LOG" "$SCGKEG_LOG_DIR/uninstall.log"
SCGKEG_UNINSTALL_DEADLINE_SECS=1 "$TEST_SH" "$PROJECT_ROOT/uninstall.sh" >/dev/null 2>&1
assert_eq "$?" "0" "uninstall exits 0"
assert_not_contains "$(ipt_show filter)" "SCGKEG_PORTAL" "uninstall removes the gate"
assert_not_contains "$(ipt_show nat)" "SCGKEG_PORTAL_NAT" "uninstall removes the nat redirect"
assert_eq "$(count_log '-P ')" "0" "uninstall writes no policy rule"
assert_contains "$(cat "$UNINSTALL_LOG" 2>/dev/null)" "captive portal gate removed" "the uninstall log records the gate removal"
# The order that matters: the state record names the interface the jump was
# installed on, so the gate has to come down while the record still exists.
portal_line=$(grep -n -e "captive portal gate removed" "$UNINSTALL_LOG" 2>/dev/null | head -n 1 | cut -d: -f1)
start_line=$(grep -n -e "uninstall cleanup started" "$UNINSTALL_LOG" 2>/dev/null | head -n 1 | cut -d: -f1)
[ -n "$portal_line" ] && [ -n "$start_line" ] && [ "$portal_line" -gt "$start_line" ] \
    && pass "the gate removal is logged during the uninstall run" \
    || fail "the gate removal is not in the uninstall log"
down_at=$(grep -n -e '"$PORTAL" down' "$PROJECT_ROOT/uninstall.sh" 2>/dev/null | head -n 1 | cut -d: -f1)
state_at=$(grep -n -e 'rm -rf "$STATE_DIR"' "$PROJECT_ROOT/uninstall.sh" 2>/dev/null | head -n 1 | cut -d: -f1)
[ -n "$down_at" ] && [ -n "$state_at" ] && [ "$down_at" -lt "$state_at" ] \
    && pass "uninstall takes the gate down before it removes the state record" \
    || fail "uninstall removes the state record before taking the gate down"

# uninstall with the portal never armed must not invent rules
reset_env
rm -f "$UNINSTALL_LOG"
SCGKEG_UNINSTALL_DEADLINE_SECS=1 "$TEST_SH" "$PROJECT_ROOT/uninstall.sh" >/dev/null 2>&1
assert_eq "$?" "0" "uninstall exits 0 with no portal armed"
assert_not_contains "$(ipt_show filter)" "SCGKEG_PORTAL" "uninstall installs nothing when no portal was armed"
assert_eq "$(count_log '-P ')" "0" "uninstall with no portal writes no policy rule"

finish
