#!/bin/sh
# PROOF: portal-trial-expiry-removal — an expired trial removes every chain it installed, not just the nat jump
# PROOF: portal-rules-partial — the half-installed gate reads rules=partial in both directions
# PROOF: portal-read-clears-trial — a status read ends an expired trial and the cleared snapshot keeps what was there
# The captive portal: the gate, the arming order, registration, and the
# fail-open path. Every rule assertion is made against the iptables mock's
# recorded state, so a rule that is claimed but not installed fails here.
#
# The fail-open cases are the reason this suite exists: a portal that closes
# the hotspot when its server dies is worse than no portal, so the order
# (gate down, then retry) is asserted, not assumed.
set -u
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

# A server stub that stays up until it is killed, and a fetcher stub the tests
# script through files. The real ones are a busybox applet and a real HTTP
# request; what is under test here is the engine's decisions around them.
cat > "$BIN/portal-httpd-stub" <<'EOF'
#!/bin/sh
while :; do sleep 1; done
EOF
cat > "$BIN/portal-probe-stub" <<'EOF'
#!/bin/sh
[ -f "$PROBE_FAIL" ] && exit 1
[ -f "$PROBE_NOFETCH" ] && exit 2
exit 0
EOF
cat > "$BIN/fast-sleep" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod 0755 "$BIN/portal-httpd-stub" "$BIN/portal-probe-stub" "$BIN/fast-sleep"

# The IPv6 gate is a separate rule set, so it gets its own mock state: the
# same mock binary, pointed at its own directory.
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

export SCGKEG_PORTAL_TEST_FULL_GATE=1
export SCGKEG_HTTPD="$BIN/portal-httpd-stub"
export SCGKEG_PORTAL_PROBE="$BIN/portal-probe-stub"
export SCGKEG_SLEEP="$BIN/fast-sleep"
export PROBE_FAIL="$TMP/probe-fail"
export PROBE_NOFETCH="$TMP/probe-nofetch"

reset_env() {
    rm -f "$PROBE_FAIL" "$PROBE_NOFETCH"
    rm -rf "$IPT_STATE" "$IPT6_STATE"
    mkdir -p "$IPT_STATE" "$IPT6_STATE"
    rm -f "$RUN/portal.state" "$RUN/portal.v6" "$RUN/portal.pid" "$DATA/portal.error"
    rm -f "$RUN/portal.probe" "$RUN/portal.probe.ticks" "$RUN/portal.retry" "$RUN/portal.trial" "$RUN/portal.receipt"
    rm -rf "$DATA/portal"
    : > "$SETTINGS"
    printf 'portal=1\n' >> "$SETTINGS"
    printf '%s\n' "$IFACE" > "$RUN/active_iface"
}

ipt_show() {
    # ipt_show [table] — the rules the mock currently holds
    "$BIN/iptables" -t "${1:-filter}" -S 2>/dev/null
}

count_log() {
    if [ -f "$LOG" ]; then
        grep -c -e "$1" "$LOG" 2>/dev/null || true
    else
        printf '0\n'
    fi
}

ipt6_show() {
    IPT6_STATE="$IPT6_STATE" "$BIN/ip6tables" -S 2>/dev/null
}

line_of() {
    grep -n -e "$1" "$LOG" 2>/dev/null | head -n 1 | cut -d: -f1
}

# --- resolve ----------------------------------------------------------------

reset_env
out=$(SCGKEG_HTTPD="$BIN/nonexistent" run_script portal.sh resolve 2>"$TMP/read.err")
assert_eq "$?" "1" "resolve refuses an override that is not executable"
assert_eq "$out" "" "resolve prints nothing when there is no server"
out=$(run_script portal.sh resolve 2>"$TMP/read.err")
assert_eq "$out" "$SCGKEG_HTTPD" "resolve prints the configured server"

# --- a normal run says nothing on stderr ------------------------------------
# service.sh runs the supervisor every 30 seconds with 2>&1 into scgkeg.log, so
# one stray stderr line is a banner in the log every cycle, and it rides into the
# diagnostic bundle. A syntax check cannot see it: the stray line is a valid
# command that is simply not found, and the script carries on. So the commands
# that are supposed to be quiet are run with their streams kept apart and the
# error stream counted.
stderr_lines() {
    err="$TMP/stderr.probe"
    : > "$err"
    "$TEST_SH" "$PORTAL" "$@" >"$TMP/stdout.probe" 2>"$err" || true
    wc -l < "$err" | tr -d ' '
}

reset_env
run_script portal.sh arm >/dev/null 2>&1 || true
assert_eq "$(stderr_lines status)" "0" "status writes nothing to stderr"
assert_eq "$(stderr_lines list)" "0" "list writes nothing to stderr"
assert_eq "$(stderr_lines pending)" "0" "pending writes nothing to stderr"
assert_eq "$(stderr_lines resolve)" "0" "resolve writes nothing to stderr"
assert_eq "$(stderr_lines tick)" "0" "a supervisor tick writes nothing to stderr"
assert_eq "$(stderr_lines ensure)" "0" "ensure writes nothing to stderr"
assert_eq "$(stderr_lines down)" "0" "down writes nothing to stderr"

# --- arming refuses, in order, and installs nothing -------------------------

reset_env
rm -f "$RUN/active_iface"
run_script portal.sh arm >/dev/null 2>&1
assert_eq "$?" "1" "arm refuses with no active hotspot interface"
assert_contains "$(cat "$DATA/portal.error" 2>/dev/null)" "step=iface" "the failure names the interface step"
assert_eq "$(count_log '-N SCGKEG_PORTAL')" "0" "no chain is created when there is no interface"

reset_env
SCGKEG_HTTPD="$BIN/nonexistent" run_script portal.sh arm >/dev/null 2>&1
assert_eq "$?" "1" "arm refuses with no usable server"
assert_contains "$(cat "$DATA/portal.error" 2>/dev/null)" "step=server" "the failure names the server step"
assert_eq "$(count_log '-N SCGKEG_PORTAL')" "0" "no chain is created when there is no server"

reset_env
: > "$PROBE_FAIL"
run_script portal.sh arm >/dev/null 2>&1
assert_eq "$?" "1" "arm refuses when the page does not answer"
assert_contains "$(cat "$DATA/portal.error" 2>/dev/null)" "step=selftest-index" "the failure names the page self-test"
assert_eq "$(count_log '-N SCGKEG_PORTAL')" "0" "no chain is created when the page self-test fails"
assert_eq "$(ls "$RUN/portal.pid" 2>/dev/null)" "" "the server is stopped when the page self-test fails"

reset_env
cat > "$BIN/portal-probe-cgi-fails" <<'EOF'
#!/bin/sh
case "$1" in
    */cgi-bin/*) exit 1 ;;
esac
exit 0
EOF
chmod 0755 "$BIN/portal-probe-cgi-fails"
SCGKEG_PORTAL_PROBE="$BIN/portal-probe-cgi-fails" run_script portal.sh arm >/dev/null 2>&1
assert_eq "$?" "1" "arm refuses when CGI does not answer"
assert_contains "$(cat "$DATA/portal.error" 2>/dev/null)" "step=selftest-cgi" "the failure names the CGI self-test, not the server"
assert_eq "$(count_log '-N SCGKEG_PORTAL')" "0" "no chain is created when CGI does not answer"

# --- the happy path ---------------------------------------------------------

reset_env
run_script portal.sh arm >/dev/null 2>&1
assert_eq "$?" "0" "arm succeeds with a working server"
assert_contains "$(ipt6_show)" "-A SCGKEG_PORTAL6 -j DROP" "the IPv6 chain is installed with the same shape as the IPv4 one"
assert_contains "$(ipt6_show)" "-i $IFACE -j SCGKEG_PORTAL6" "the IPv6 chain is jumped from FORWARD on the hotspot interface"
assert_eq "$(cat "$RUN/portal.v6" 2>/dev/null)" "enforced" "the state records that the IPv6 gate is enforced"
assert_contains "$(run_script portal.sh status 2>"$TMP/read.err")" "v6=enforced" "status reports the IPv6 gate as enforced"
filter_rules=$(ipt_show filter)
nat_rules=$(ipt_show nat)
assert_contains "$filter_rules" "-A SCGKEG_PORTAL -j DROP" "the gate ends in DROP"
assert_contains "$filter_rules" "-A FORWARD -i $IFACE -j SCGKEG_PORTAL" "the gate is a jump from FORWARD"
# DNS has to answer before a page can be fetched by name, and a client that
# resolves against a resolver other than this phone is otherwise dead.
assert_contains "$filter_rules" "-A SCGKEG_PORTAL -p udp --dport 53 -j ACCEPT" "DNS over UDP is allowed through the gate"
assert_contains "$filter_rules" "-A SCGKEG_PORTAL -p tcp --dport 53 -j ACCEPT" "DNS over TCP is allowed through the gate"
# A silent drop on 443 is a TLS timeout, and a TLS timeout is a client that
# never shows the sign-in prompt. The reset makes it fall back to HTTP.
assert_contains "$filter_rules" "-A SCGKEG_PORTAL -p tcp --dport 443 -j REJECT --reject-with tcp-reset" "TLS is reset instead of silently dropped"
dns_line=$(printf '%s\n' "$filter_rules" | grep -n -- '--dport 53 -j ACCEPT' | cut -d: -f1 | head -1)
tls_line=$(printf '%s\n' "$filter_rules" | grep -n -- '--dport 443 -j REJECT' | cut -d: -f1 | head -1)
drop_line_hp=$(printf '%s\n' "$filter_rules" | grep -n -- '-A SCGKEG_PORTAL -j DROP' | cut -d: -f1 | head -1)
assert_eq "$([ "${dns_line:-0}" -lt "${drop_line_hp:-0}" ] && echo yes || echo no)" "yes" "the DNS accept comes before the DROP"
assert_eq "$([ "${tls_line:-0}" -lt "${drop_line_hp:-0}" ] && echo yes || echo no)" "yes" "the TLS reset comes before the DROP"
assert_contains "$nat_rules" "-j REDIRECT --to-ports 80" "port 80 is redirected to the portal on this phone"
# The rule must not name an address: the gateway is read at arm time and can be
# stale after an interface change or different on another phone, which is the
# whole reason this is REDIRECT and not DNAT.
assert_not_contains "$nat_rules" "$GW" "the redirect rule carries no gateway address"
assert_not_contains "$nat_rules" "--to-destination" "the redirect rule is not a DNAT to a fixed address"
assert_contains "$nat_rules" "-A PREROUTING -i $IFACE -j SCGKEG_PORTAL_NAT" "the redirect is scoped to the hotspot interface"
assert_contains "$(cat "$RUN/portal.state" 2>/dev/null)" "armed|$IFACE|$GW" "the state record names what was armed"
assert_eq "$(cat "$DATA/portal.error" 2>/dev/null)" "" "a successful arm clears the error record"
assert_contains "$(run_script portal.sh status 2>"$TMP/read.err")" "state=armed" "status reports armed"
assert_contains "$(run_script portal.sh status 2>"$TMP/read.err")" "rules=present" "status reads the full gate rules from the kernel"
assert_contains "$(run_script portal.sh status 2>"$TMP/read.err")" "server=alive" "status reports a live server"

# The doctor is what a user runs when the phone says "no internet". It has to
# report the gate itself, not only the module around it.
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "OK   portal: state is armed, the server is running" "doctor reports the armed gate as healthy"

# The gate must never be a policy. This is the defect every surveyed project
# has: `-P FORWARD DROP` with no way back when the portal dies.
assert_eq "$(count_log '-P ')" "0" "arm never writes a policy rule"

# --- no ip6tables: the gate is v4 only, and it says so ----------------------

reset_env
SCGKEG_IP6TABLES="$BIN/nonexistent" run_script portal.sh arm >/dev/null 2>&1
assert_eq "$?" "0" "arm still succeeds when ip6tables is absent"
assert_contains "$(ipt_show filter)" "-j SCGKEG_PORTAL" "the IPv4 gate is up even without ip6tables"
assert_eq "$(cat "$RUN/portal.v6" 2>/dev/null)" "unavailable" "the state records that IPv6 is not held"
assert_contains "$(run_script portal.sh status 2>"$TMP/read.err")" "v6=unavailable" "status says IPv6 is not held instead of implying it is"
assert_contains "$(cat "$SCGKEG_LOG_FILE" 2>/dev/null)" "NOT held" "the log says the IPv6 traffic is not held"
run_script portal.sh down >/dev/null 2>&1

# Back to a clean armed gate for the registration cases below.
reset_env
run_script portal.sh arm >/dev/null 2>&1

# --- registration -----------------------------------------------------------

cat > "$DATA/clients.snapshot" <<'EOF'
192.168.43.5|aa:bb:cc:dd:ee:01|REACHABLE||ipv4
192.168.43.6|aa:bb:cc:dd:ee:02|STALE||ipv4
EOF
assert_eq "$(run_script portal.sh mac-for-ip 192.168.43.5 2>"$TMP/read.err")" "aa:bb:cc:dd:ee:01" "an address resolves to its MAC, not the other way round"
run_script portal.sh register aa:bb:cc:dd:ee:01 "phone" >/dev/null 2>&1
assert_eq "$?" "0" "register accepts a valid MAC"
assert_contains "$(cat "$DATA/portal/clients.tsv" 2>/dev/null)" "aa:bb:cc:dd:ee:01|phone|" "the device is recorded with its label"
assert_contains "$(ipt_show filter)" "-A SCGKEG_PORTAL -m mac --mac-source aa:bb:cc:dd:ee:01 -j ACCEPT" "registration installs the per-MAC ACCEPT"
assert_contains "$(ipt6_show)" "-A SCGKEG_PORTAL6 -m mac --mac-source aa:bb:cc:dd:ee:01 -j ACCEPT" "registration installs the same ACCEPT on the IPv6 chain"
order=$(ipt_show filter | grep -- '-A SCGKEG_PORTAL' | tr '\n' ' ')
case "$order" in
    *"$IFACE"*) : ;;
esac
acc_line=$(ipt_show filter | grep -n -- '--mac-source aa:bb:cc:dd:ee:01 -j ACCEPT' | cut -d: -f1 | head -1)
drop_line=$(ipt_show filter | grep -n -- '-A SCGKEG_PORTAL -j DROP' | cut -d: -f1 | head -1)
assert_eq "$([ "${acc_line:-0}" -lt "${drop_line:-0}" ] && echo yes || echo no)" "yes" "the per-MAC ACCEPT comes before the DROP"
assert_contains "$(ipt_show nat)" "-A SCGKEG_PORTAL_NAT -m mac --mac-source aa:bb:cc:dd:ee:01 -j RETURN" "registration exempts the device from the redirect"
ret_line=$(ipt_show nat | grep -n -- '--mac-source aa:bb:cc:dd:ee:01 -j RETURN' | cut -d: -f1 | head -1)
red_line=$(ipt_show nat | grep -n -- 'REDIRECT --to-ports 80' | cut -d: -f1 | head -1)
assert_eq "$([ "${ret_line:-0}" -lt "${red_line:-0}" ] && echo yes || echo no)" "yes" "the exemption is ahead of the redirect, not behind it"
run_script portal.sh register aa:bb:cc:dd:ee:01 "phone" >/dev/null 2>&1
assert_eq "$(grep -c 'aa:bb:cc:dd:ee:01' "$DATA/portal/clients.tsv" 2>/dev/null)" "1" "registering the same device twice keeps one row"
assert_eq "$(grep -c -- '--mac-source aa:bb:cc:dd:ee:01' <<EOF
$(ipt_show filter)
EOF
)" "1" "registering the same device twice keeps one rule"
run_script portal.sh register "not-a-mac" >/dev/null 2>&1
assert_eq "$?" "2" "register rejects an invalid MAC"
run_script portal.sh unregister aa:bb:cc:dd:ee:01 >/dev/null 2>&1
assert_contains "$(cat "$DATA/portal/clients.tsv" 2>/dev/null)" "|revoked" "unregister revokes the row rather than deleting the history"
assert_not_contains "$(ipt_show filter)" "--mac-source aa:bb:cc:dd:ee:01" "unregister removes the rule"
assert_not_contains "$(ipt6_show)" "--mac-source aa:bb:cc:dd:ee:01" "unregister removes the IPv6 rule too"

# --- a device registered before arming is exempt from the redirect ----------
# The exemption is installed from the client store at arm time, and that is
# what a reboot or a re-arm relies on: without it a device that signed in
# before the restart is captured by the redirect again and sees the page.
reset_env
run_script portal.sh register aa:bb:cc:dd:ee:09 "laptop" >/dev/null 2>&1
assert_eq "$?" "0" "a device can be recorded while the gate is down"
run_script portal.sh arm >/dev/null 2>&1
assert_eq "$?" "0" "the gate arms with a device already registered"
assert_contains "$(ipt_show nat)" "-A SCGKEG_PORTAL_NAT -m mac --mac-source aa:bb:cc:dd:ee:09 -j RETURN" "arming exempts a device that was registered before it"
pre_line=$(ipt_show nat | grep -n -- '--mac-source aa:bb:cc:dd:ee:09 -j RETURN' | cut -d: -f1 | head -1)
pre_red=$(ipt_show nat | grep -n -- 'REDIRECT --to-ports 80' | cut -d: -f1 | head -1)
assert_eq "$([ -n "${pre_line:-}" ] && [ "$pre_line" -lt "${pre_red:-0}" ] && echo yes || echo no)" "yes" "the pre-registered exemption is ahead of the redirect"
# Registration inserts ahead of the redirect by counting the chain, which is
# only correct while the redirect is its last rule. Assert that here, so a
# rule added after the redirect fails by name instead of quietly capturing a
# device that has already signed in.
nat_last=$(ipt_show nat | grep -- '-A SCGKEG_PORTAL_NAT' | tail -n 1)
case "$nat_last" in
    *"REDIRECT --to-ports 80") pass "the redirect is the last rule in the NAT chain, so the insert position holds" ;;
    *) fail "the redirect is the last rule in the NAT chain, so the insert position holds (last: $nat_last)" ;;
esac

# --- connected but not registered -------------------------------------------

reset_env
run_script portal.sh arm >/dev/null 2>&1
run_script portal.sh register aa:bb:cc:dd:ee:01 "phone" >/dev/null 2>&1
# The neighbour snapshot is what device_manager writes each cycle: ip|mac|
# state|...|family. ee:01 is registered, ee:02 is not, ee:03 never resolved.
printf '%s\n' \
    "192.168.43.5|aa:bb:cc:dd:ee:01|REACHABLE|0|ipv4" \
    "192.168.43.6|aa:bb:cc:dd:ee:02|STALE|0|ipv4" \
    "192.168.43.7|aa:bb:cc:dd:ee:03|FAILED|0|ipv4" \
    "192.168.43.8|aa:bb:cc:dd:ee:02|DELAY|0|ipv4" \
    > "$DATA/clients.snapshot"
out=$(run_script portal.sh pending 2>"$TMP/read.err")
assert_eq "$out" "aa:bb:cc:dd:ee:02|192.168.43.6|STALE" "pending lists the connected device that has not registered, once"
assert_not_contains "$out" "aa:bb:cc:dd:ee:01" "pending leaves a registered device out"
assert_not_contains "$out" "aa:bb:cc:dd:ee:03" "pending leaves an unresolved neighbour out"
rm -f "$DATA/clients.snapshot"
out=$(run_script portal.sh pending 2>"$TMP/read.err")
assert_eq "$out" "" "pending prints nothing with no neighbour snapshot"

# --- fail open --------------------------------------------------------------

reset_env
run_script portal.sh arm >/dev/null 2>&1
kill -KILL "$(cat "$RUN/portal.pid" 2>/dev/null)" 2>/dev/null || true
rm -f "$RUN/portal.pid"
# The one state that blocks every device while every other check passes: the
# record says armed and nothing is listening. The doctor must fail on it.
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "FAIL portal: state is armed but the local portal server is not running" "doctor fails when the gate says armed and its server is gone"
: > "$LOG"
run_script portal.sh tick >/dev/null 2>&1
down_line=$(line_of '-D FORWARD -i')
up_line=$(line_of '-I FORWARD 1')
assert_contains "$(ipt_show filter)" "-j SCGKEG_PORTAL" "a successful restart re-arms the gate"
[ -n "$down_line" ] && pass "the gate removal is recorded in the iptables log" || fail "the gate removal is not in the iptables log"
[ -n "$up_line" ] && pass "a restart was attempted after the gate came down" || fail "no restart was attempted"
if [ -n "$down_line" ] && [ -n "$up_line" ] && [ "$down_line" -lt "$up_line" ]; then
    pass "the gate is removed before the restart is attempted (fail open)"
else
    fail "the restart was attempted before the gate came down"
fi
assert_contains "$(cat "$RUN/portal.state" 2>/dev/null)" "armed|$IFACE|$GW" "a successful restart leaves an armed record, not a degraded one"
assert_contains "$(cat "$SCGKEG_LOG_FILE" 2>/dev/null)" "removing the gate first" "the log says the gate came down first"

# A second consecutive failure gives up until the next hotspot cycle, and
# still leaves the hotspot open.
reset_env
run_script portal.sh arm >/dev/null 2>&1
kill -KILL "$(cat "$RUN/portal.pid" 2>/dev/null)" 2>/dev/null || true
rm -f "$RUN/portal.pid"
SCGKEG_HTTPD="$BIN/nonexistent" run_script portal.sh tick >/dev/null 2>&1
assert_contains "$(cat "$RUN/portal.state" 2>/dev/null)" "degraded" "a failed restart leaves a degraded record, not a silent one"
SCGKEG_HTTPD="$BIN/nonexistent" run_script portal.sh tick >/dev/null 2>&1
assert_not_contains "$(ipt_show filter)" "-j SCGKEG_PORTAL" "two failed restarts leave the gate off"
assert_contains "$(cat "$SCGKEG_LOG_FILE" 2>/dev/null)" "two failed restarts" "the log says it stopped retrying"
assert_eq "$(count_log '-P ')" "0" "the fail-open path never writes a policy rule either"

# --- the orphan sweep -------------------------------------------------------

reset_env
"$BIN/iptables" -N SCGKEG_PORTAL >/dev/null 2>&1
"$BIN/iptables" -A SCGKEG_PORTAL -j DROP >/dev/null 2>&1
"$BIN/iptables" -I FORWARD 1 -i "$IFACE" -j SCGKEG_PORTAL >/dev/null 2>&1
run_script portal.sh tick >/dev/null 2>&1
assert_contains "$(cat "$SCGKEG_LOG_FILE" 2>/dev/null)" "leftover SCGKEG_PORTAL" "a chain with no state record is recognised as our own crash"
assert_contains "$(ipt_show filter)" "-A SCGKEG_PORTAL -j DROP" "the sweep is followed by a clean arm"
assert_eq "$(count_log '-X SCGKEG_PORTAL$')" "1" "the leftover chain is deleted once, then re-created"

# --- down is idempotent -----------------------------------------------------

reset_env
run_script portal.sh arm >/dev/null 2>&1
run_script portal.sh down >/dev/null 2>&1
assert_eq "$?" "0" "down succeeds on an armed portal"
assert_not_contains "$(ipt_show filter)" "SCGKEG_PORTAL" "down removes the filter chain and the jump"
assert_not_contains "$(ipt_show nat)" "SCGKEG_PORTAL_NAT" "down removes the nat chain and the jump"
assert_not_contains "$(ipt6_show)" "SCGKEG_PORTAL6" "down removes the IPv6 gate as well"
[ -f "$RUN/portal.v6" ] && fail "down clears the IPv6 record" || pass "down clears the IPv6 record"
assert_eq "$(cat "$RUN/portal.state" 2>/dev/null)" "" "down clears the state record"
run_script portal.sh down >/dev/null 2>&1
assert_eq "$?" "0" "down succeeds again when nothing is armed"
assert_eq "$(count_log '-P ')" "0" "down never writes a policy rule"

# --- disabled in settings ---------------------------------------------------

reset_env
printf 'portal=0\n' > "$SETTINGS"
run_script portal.sh tick >/dev/null 2>&1
assert_eq "$(count_log '-N SCGKEG_PORTAL')" "0" "a disabled portal installs nothing"
assert_eq "$(run_script portal.sh ensure 2>"$TMP/read.err"; echo rc=$?)" "rc=0" "ensure is a no-op when disabled"
printf 'portal=1\n' > "$SETTINGS"
run_script portal.sh arm >/dev/null 2>&1
printf 'portal=0\n' > "$SETTINGS"
run_script portal.sh tick >/dev/null 2>&1
assert_not_contains "$(ipt_show filter)" "-j SCGKEG_PORTAL" "disabling the portal takes an armed gate down"
assert_contains "$(cat "$SCGKEG_LOG_FILE" 2>/dev/null)" "portal is disabled" "disabling is logged"

# An orphan redirect must not survive the disabled path, even without
# an IPv4 filter chain or a state record.
reset_env
printf 'portal=0\n' > "$SETTINGS"
"$BIN/iptables" -t nat -N SCGKEG_PORTAL_NAT
"$BIN/iptables" -t nat -A PREROUTING -i "$IFACE" -j SCGKEG_PORTAL_NAT
run_script portal.sh tick >/dev/null 2>&1
assert_not_contains "$(ipt_show nat)" '-j SCGKEG_PORTAL_NAT' 'disabled portal removes a standalone orphan NAT jump'

# --- liveness: a live pid is not a live page --------------------------------
# A hung httpd can have a live PID. The first failed page check must
# drop the jumps before any restart, even while the old PID is alive.
reset_env
run_script portal.sh arm >/dev/null 2>&1
assert_eq "$?" "0" "the portal arms before the liveness tests"
assert_contains "$(run_script portal.sh status 2>"$TMP/read.err")" "probe=ok" "status reports a healthy probe"
: > "$PROBE_FAIL"
: > "$LOG"
: > "$SCGKEG_LOG_FILE"
run_script portal.sh tick >/dev/null 2>&1
assert_not_contains "$(ipt_show filter)" "-j SCGKEG_PORTAL" "the first failed HTTP check removes the IPv4 gate"
assert_not_contains "$(ipt_show nat)" "-j SCGKEG_PORTAL_NAT" "the first failed HTTP check removes interception"
assert_not_contains "$(ipt6_show)" "-j SCGKEG_PORTAL6" "the first failed HTTP check removes the IPv6 gate"
assert_contains "$(cat "$SCGKEG_LOG_FILE" 2>/dev/null)" "page health check failed" "the log explains why the gate came down"
probe_line=$(grep -n 'page health check failed' "$SCGKEG_LOG_FILE" 2>/dev/null | head -n 1 | cut -d: -f1)
arm_line=$(grep -n 'arm refused at step' "$SCGKEG_LOG_FILE" 2>/dev/null | head -n 1 | cut -d: -f1)
if [ -n "$probe_line" ] && [ -n "$arm_line" ] && [ "$probe_line" -lt "$arm_line" ]; then
    pass "the restart is attempted only after the probe failure is recorded"
else
    fail "the probe path attempted the restart before recording the failure"
fi

# A page that answers again puts the gate back.
rm -f "$PROBE_FAIL"
printf '0\n' > "$RUN/portal.retry"
SCGKEG_PORTAL_PROBE_EVERY=1 run_script portal.sh tick >/dev/null 2>&1
assert_contains "$(ipt_show filter)" "-j SCGKEG_PORTAL" "the gate comes back when the page answers again"
assert_contains "$(run_script portal.sh status 2>"$TMP/read.err")" "probe=ok" "status returns to probe=ok"

# The restart after a probe failure succeeds here, so the order is observable:
# the gate comes down before the arming attempts go out. The stub fails exactly
# the first runtime probe request (call 3), then recovers.
reset_env
cat > "$BIN/portal-probe-burst" <<'EOF2'
#!/bin/sh
n=0
[ -f "$PROBE_BURST" ] && n=$(cat "$PROBE_BURST")
n=$((n + 1))
printf '%s\n' "$n" > "$PROBE_BURST"
if [ "$n" -eq 3 ]; then exit 1; fi
exit 0
EOF2
chmod 0755 "$BIN/portal-probe-burst"
export PROBE_BURST="$TMP/probe-burst"
rm -f "$PROBE_BURST"
SCGKEG_PORTAL_PROBE="$BIN/portal-probe-burst" SCGKEG_PORTAL_PROBE_EVERY=1 run_script portal.sh arm >/dev/null 2>&1
assert_eq "$?" "0" "the portal arms with the burst probe"
SCGKEG_PORTAL_PROBE="$BIN/portal-probe-burst" SCGKEG_PORTAL_PROBE_EVERY=1 run_script portal.sh tick >/dev/null 2>&1
SCGKEG_PORTAL_PROBE="$BIN/portal-probe-burst" SCGKEG_PORTAL_PROBE_EVERY=1 run_script portal.sh tick >/dev/null 2>&1
assert_contains "$(ipt_show filter)" "-j SCGKEG_PORTAL" "the gate is back after a restart that worked"
# The last removal against the last insertion, not the first of each: the
# original arm is in the same log, and comparing firsts would compare the
# re-arm against its own predecessor.
p_down=$(grep -n -- '-D FORWARD -i' "$LOG" 2>/dev/null | tail -n 1 | cut -d: -f1)
p_up=$(grep -n -- '-I FORWARD 1' "$LOG" 2>/dev/null | tail -n 1 | cut -d: -f1)
if [ -n "$p_down" ] && [ -n "$p_up" ] && [ "$p_down" -lt "$p_up" ]; then
    pass "the gate comes down before the restart is attempted (probe path)"
else
    fail "the probe path attempted the restart before the gate came down"
fi
assert_contains "$(cat "$SCGKEG_LOG_FILE" 2>/dev/null)" "page health check failed" "the probe path says why the gate came down"
unset PROBE_BURST
export SCGKEG_PORTAL_PROBE="$BIN/portal-probe-stub"

# --- the pause after two failed restarts is real ----------------------------
# The log line used to promise the gate stays off until the next hotspot cycle
# while the tick retried every 30 seconds. The pause is timed now, and a tick
# inside it does not arm.

reset_env
SCGKEG_PORTAL_RETRY_PAUSE=600 run_script portal.sh arm >/dev/null 2>&1
kill -KILL "$(cat "$RUN/portal.pid" 2>/dev/null)" 2>/dev/null || true
rm -f "$RUN/portal.pid"
SCGKEG_HTTPD="$BIN/nonexistent" SCGKEG_PORTAL_RETRY_PAUSE=600 run_script portal.sh tick >/dev/null 2>&1
SCGKEG_HTTPD="$BIN/nonexistent" SCGKEG_PORTAL_RETRY_PAUSE=600 run_script portal.sh tick >/dev/null 2>&1
assert_contains "$(cat "$SCGKEG_LOG_FILE" 2>/dev/null)" "next restart attempt is 10 minute" "the log names how long the pause is"
refused_before=$(grep -c "arm refused" "$SCGKEG_LOG_FILE" 2>/dev/null || true)
SCGKEG_PORTAL_RETRY_PAUSE=600 run_script portal.sh tick >/dev/null 2>&1
refused_after=$(grep -c "arm refused" "$SCGKEG_LOG_FILE" 2>/dev/null || true)
assert_eq "$refused_after" "$refused_before" "a tick inside the pause makes no arming attempt"
assert_not_contains "$(ipt_show filter)" "-j SCGKEG_PORTAL" "the gate stays off through the pause"

# When the pause ends the tick tries again, so a fixed server recovers.
printf '0\n' > "$RUN/portal.retry"
SCGKEG_PORTAL_RETRY_PAUSE=600 run_script portal.sh tick >/dev/null 2>&1
assert_contains "$(ipt_show filter)" "-j SCGKEG_PORTAL" "the tick arms again once the pause has ended"

# --- The staged device run cannot drop normal browsing --------------------
reset_env
SCGKEG_PORTAL_TEST_FULL_GATE=0 run_script portal.sh tick >/dev/null 2>&1
assert_contains "$(run_script portal.sh status)" 'state=preview' 'an enabled shipped build defaults to preview'
assert_contains "$(run_script portal.sh status)" 'rules=absent' 'the preview status confirms the full gate remains absent'
assert_not_contains "$(ipt_show nat)" 'SCGKEG_PORTAL_NAT' 'preview does not install interception'
assert_not_contains "$(ipt_show filter)" 'SCGKEG_PORTAL' 'preview never filters IPv4 forwarding'
assert_not_contains "$(ipt6_show)" 'SCGKEG_PORTAL6' 'preview never filters IPv6 forwarding'
run_script portal.sh trial aa:bb:cc:dd:ee:01 >/dev/null 2>&1
assert_eq "$?" 1 'cannot start interception without a real client receipt'
run_script portal.sh client-request "$GW" "$GW"
run_script portal.sh trial aa:bb:cc:dd:ee:01 >/dev/null 2>&1
assert_eq "$?" 1 'a self-probe does not authorize interception'
run_script portal.sh client-request 192.168.43.5 "$GW"
run_script portal.sh trial aa:bb:cc:dd:ee:02 >/dev/null 2>&1
assert_eq "$?" 1 'cannot target a different device from the observed client'
run_script portal.sh trial aa:bb:cc:dd:ee:01 >/dev/null 2>&1
assert_eq "$?" 0 'trial starts after a real client opens the gateway'
assert_contains "$(ipt_show nat)" '-m mac --mac-source aa:bb:cc:dd:ee:01 -d 192.0.2.1 -p tcp --dport 80 -j SCGKEG_PORTAL_NAT' 'only one MAC and the documentation address are intercepted'
nat_rules=$(ipt_show nat)
ctl_rule=$(printf '%s\n' "$nat_rules" | grep -- '-A PREROUTING' | grep -- '-j SCGKEG_TRIAL_CTL' | head -n 1)
ctl_line=$(printf '%s\n' "$nat_rules" | grep -n -- '-A PREROUTING' | grep -- '-j SCGKEG_TRIAL_CTL' | cut -d: -f1 | head -n 1)
probe_line=$(printf '%s\n' "$nat_rules" | grep -n -- '-A PREROUTING' | grep -- '-j SCGKEG_TRIAL_PROBE' | cut -d: -f1 | head -n 1)
nat_line=$(printf '%s\n' "$nat_rules" | grep -n -- '-A PREROUTING' | grep -- '-j SCGKEG_PORTAL_NAT' | cut -d: -f1 | head -n 1)
assert_contains "$ctl_rule" "-i $IFACE" 'the control jump is scoped to the hotspot interface'
assert_not_contains "$ctl_rule" 'mac-source' 'the control jump matches no MAC'
assert_not_contains "$ctl_rule" '192.0.2.1' 'the control jump matches no destination'
assert_contains "$nat_rules" '-A SCGKEG_TRIAL_CTL -j RETURN' 'the control chain returns without changing the packet path'
assert_eq "$([ "${ctl_line:-0}" -lt "${probe_line:-0}" ] && [ "${probe_line:-0}" -lt "${nat_line:-0}" ] && printf yes || printf no)" 'yes' 'the control counter runs before the probe and redirect jumps'
assert_not_contains "$(ipt_show filter)" '-j SCGKEG_PORTAL' 'even the active trial installs no forwarding DROP'
assert_not_contains "$(ipt6_show)" '-j SCGKEG_PORTAL6' 'even the active trial installs no IPv6 DROP'
assert_contains "$(run_script portal.sh status)" 'trial=yes' 'status reports a trial active only while its live rules are present'
assert_contains "$(run_script portal.sh status)" 'rules=absent' 'a limited preview trial does not appear as a partially installed full gate'
# The report is the evidence a failed trial leaves behind: which device it
# armed against, whether that is still the receipt, whether the rule is there,
# and what the counters and log say. Without it a failure is unreadable.
report=$(run_script portal.sh trial-report)
assert_contains "$report" 'trial_armed=yes' 'the trial report says a trial is armed'
assert_contains "$report" 'trial_mac=aa:bb:cc:dd:ee:01' 'the trial report names the armed MAC'
assert_contains "$report" 'receipt_mac=aa:bb:cc:dd:ee:01' 'the trial report names the receipt MAC'
assert_contains "$report" 'trial_mac_matches_receipt=yes' 'the report proves the trial armed against the device that hit the page'
assert_contains "$report" 'trial_rule=present' 'the report finds the live interception path installed'
assert_contains "$report" 'trial_control_rule=present' 'the report separately verifies the live PREROUTING control jump'
assert_contains "$report" 'trial_nat_rule=present' 'the report separately verifies the scoped interception jump'
assert_contains "$report" 'trial_target_rule=present' 'the report separately verifies the terminal target rule'
assert_contains "$report" 'trial_raw=unavailable' 'the mock prints no raw counters and the report says so instead of inventing them'
assert_contains "$report" 'trial_nat=unavailable' 'the mock prints no nat counters and the report says so'
assert_contains "$report" 'trial_redirect=unavailable' 'the mock prints no redirect counters and the report says so'
assert_contains "$report" 'trial_control=unavailable' 'the report names the control counter when the mock has no measurements'
assert_contains "$report" 'trial_evidence=' 'the report points at the evidence snapshot it wrote'
assert_not_contains "$report" 'trial_evidence=none' 'arming wrote the snapshot, so it is not missing'
# A stale trial file cannot keep the UI in Stop mode if the control counter
# jump or scoped interception jump disappears, or if its terminal target is lost.
"$BIN/iptables" -t nat -D PREROUTING -i "$IFACE" -p tcp --dport 80 -j SCGKEG_TRIAL_CTL
assert_contains "$(run_script portal.sh status)" 'trial=no' 'status stops claiming armed when the live control jump is missing'
report=$(run_script portal.sh trial-report)
assert_contains "$report" 'trial_armed=no' 'the report does not call a file-only trial armed'
assert_contains "$report" 'trial_control_rule=absent' 'the report identifies the missing control jump'
"$BIN/iptables" -t nat -I PREROUTING 1 -i "$IFACE" -p tcp --dport 80 -j SCGKEG_TRIAL_CTL
"$BIN/iptables" -t nat -D PREROUTING -i "$IFACE" -m mac --mac-source aa:bb:cc:dd:ee:01 -d 192.0.2.1 -p tcp --dport 80 -j SCGKEG_PORTAL_NAT
assert_contains "$(run_script portal.sh status)" 'trial=no' 'status also requires the scoped interception jump'
report=$(run_script portal.sh trial-report)
assert_contains "$report" 'trial_control_rule=present' 'the control jump remains independently visible'
assert_contains "$report" 'trial_nat_rule=absent' 'the report identifies the missing scoped interception jump'
"$BIN/iptables" -t nat -I PREROUTING 3 -i "$IFACE" -m mac --mac-source aa:bb:cc:dd:ee:01 -d 192.0.2.1 -p tcp --dport 80 -j SCGKEG_PORTAL_NAT
"$BIN/iptables" -t nat -D SCGKEG_PORTAL_NAT -p tcp --dport 80 -j REDIRECT --to-ports 80
assert_contains "$(run_script portal.sh status)" 'trial=no' 'status also requires the live terminal target rule'
report=$(run_script portal.sh trial-report)
assert_contains "$report" 'trial_control_rule=present' 'the control jump remains independently visible'
assert_contains "$report" 'trial_nat_rule=present' 'the scoped interception jump remains independently visible'
assert_contains "$report" 'trial_target_rule=absent' 'the report identifies the missing target rule'
"$BIN/iptables" -t nat -A SCGKEG_PORTAL_NAT -p tcp --dport 80 -j REDIRECT --to-ports 80
# Manual trial: no racing any clock. A page hit never moves the deadline,
# and the only deadline is the generous labelled safety cap.
deadline_before=$(cut -d'|' -f1 "$RUN/portal.trial")
sleep 1
run_script portal.sh client-request 192.168.43.5 "$GW"
deadline_after=$(cut -d'|' -f1 "$RUN/portal.trial")
if [ "$deadline_after" = "$deadline_before" ]; then
    pass "a page hit does not move the manual trial deadline"
else
    fail "a page hit moved the manual trial deadline ($deadline_before -> $deadline_after)"
fi
if [ "$deadline_before" -gt "$(( $(date +%s) + 3000 ))" ] && [ "$deadline_before" -le "$(( $(date +%s) + 3600 ))" ]; then
    pass "the manual trial deadline is only the one-hour safety cap"
else
    fail "the manual trial deadline is not the one-hour safety cap ($deadline_before)"
fi
assert_contains "$(run_script portal.sh trial-report)" 'trial_safety_cap_seconds=3600' 'the executed safety cap is reported explicitly'
cap_report=$(SCGKEG_PORTAL_TRIAL_MAX=120 run_script portal.sh trial-report)
assert_contains "$cap_report" 'trial_safety_cap_seconds=120' 'a configured cap below one hour is honoured, not silently replaced'
cap_report=$(SCGKEG_PORTAL_TRIAL_MAX=5 run_script portal.sh trial-report)
assert_contains "$cap_report" 'trial_safety_cap_seconds=3600' 'an unusable cap falls back to one hour and says so explicitly'
# A hit from a different device must not extend it.
deadline_armed=$(cut -d'|' -f1 "$RUN/portal.trial")
sleep 1
run_script portal.sh client-request 192.168.43.9 "$GW"
assert_eq "$(cut -d'|' -f1 "$RUN/portal.trial")" "$deadline_armed" 'another device hitting the page does not move the deadline'

ev=$(run_script portal.sh trial-evidence)
assert_contains "$ev" 'phase=armed' 'the snapshot records the arming phase'
assert_contains "$ev" 'trial_mac=aa:bb:cc:dd:ee:01' 'the snapshot records the armed MAC'
assert_contains "$ev" 'receipt_mac=aa:bb:cc:dd:ee:01' 'the snapshot records the receipt it armed against'
assert_contains "$ev" 'neighbour=' 'the snapshot records the neighbour state at arm time'
assert_contains "$ev" 'PREROUTING' 'the snapshot keeps the rule listings'
assert_contains "$report" 'trial_address=192.0.2.1' 'the report names the trial address it armed for'
# A trial left armed against a MAC that is no longer the receipt is the case
# that fails silently on a phone: the rule is installed and nothing matches.
printf '1|aa:bb:cc:dd:ee:01|redirect|200\n' > "$RUN/portal.trial"
report=$(run_script portal.sh trial-report)
# The record is closed by the read itself now, so the report cannot show a
# negative time and cannot call the trial active; the expired file is gone.
assert_not_contains "$report" 'trial_seconds_left=-' 'an expired file never reports a negative remaining time'
assert_contains "$report" 'trial_armed=no' 'live rules do not make an expired trial active'
if [ -f "$RUN/portal.trial" ]; then fail "an expired trial record survived the report that read it"; else pass "the expired trial record is closed by the read"; fi
printf '%s|aa:bb:cc:dd:ee:09\n' "$(( $(date +%s) + 100 ))" > "$RUN/portal.trial"
report=$(run_script portal.sh trial-report)
assert_contains "$report" 'trial_mac_matches_receipt=no' 'the report catches a trial armed against a MAC that is not the receipt'
assert_contains "$report" 'trial_rule=absent' 'and finds no rule for that MAC, which is why nothing would match'
printf '1|aa:bb:cc:dd:ee:01\n' > "$RUN/portal.trial"
# The next tick sweeps the trial when the deadline elapses.
printf '1|aa:bb:cc:dd:ee:01\n' > "$RUN/portal.trial"
SCGKEG_PORTAL_TEST_FULL_GATE=0 run_script portal.sh tick >/dev/null 2>&1
assert_not_contains "$(ipt_show nat)" '-j SCGKEG_PORTAL_NAT' 'after the deadline the SCGKEG_PORTAL_NAT jump is absent'
assert_not_contains "$(ipt_show nat)" 'SCGKEG_PORTAL_NAT' 'after the deadline the SCGKEG_PORTAL_NAT chain is gone too, not just its jump'
assert_contains "$(run_script portal.sh status)" 'state=preview' 'the page keeps running without interception'
report=$(run_script portal.sh trial-report)
assert_contains "$report" 'trial_armed=no' 'after the deadline the report shows no armed trial'
assert_contains "$report" 'trial_rule=unknown' 'after the deadline the report marks the trial rule status unknown'

# The safety cap written at arm time is the only automatic end.
reset_env
SCGKEG_PORTAL_TEST_FULL_GATE=0 run_script portal.sh tick >/dev/null 2>&1
run_script portal.sh client-request 192.168.43.5 "$GW"
run_script portal.sh trial aa:bb:cc:dd:ee:01 >/dev/null 2>&1
absolute=$(cut -d'|' -f5 "$RUN/portal.trial")
if [ -n "$absolute" ] && [ "$absolute" -gt 0 ] 2>/dev/null; then
    pass "arming writes an absolute end that a page hit cannot move"
else
    fail "arming did not write an absolute end (got '${absolute:-empty}')"
fi
printf '%s|aa:bb:cc:dd:ee:01|redirect|200|%s\n' "$(( absolute - 3 ))" "$absolute" > "$RUN/portal.trial"
run_script portal.sh client-request 192.168.43.5 "$GW" >/dev/null 2>&1
deadline_after=$(cut -d'|' -f1 "$RUN/portal.trial")
if [ -n "$deadline_after" ] && [ "$deadline_after" -le "$absolute" ] 2>/dev/null; then
    pass "a page hit cannot push the deadline past the absolute end"
else
    fail "a page hit pushed the deadline past the absolute end ($deadline_after > $absolute)"
fi
# Expiry does not wait for the supervisor: any entry point closes it.
printf '1|aa:bb:cc:dd:ee:01|redirect|200|%s\n' "$(( $(date +%s) + 600 ))" > "$RUN/portal.trial"
run_script portal.sh status >/dev/null 2>&1
assert_not_contains "$(ipt_show nat)" 'SCGKEG_PORTAL_NAT' 'an expired trial is removed by a status read, without a supervisor tick'
if [ -f "$RUN/portal.trial" ]; then fail "the expired trial record survived a status read"; else pass "the expired trial record is gone after a status read"; fi
ev=$(run_script portal.sh trial-evidence)
assert_contains "$ev" 'phase=cleared' 'the snapshot survives the clear and says the trial was cleared'
assert_contains "$ev" 'trial_mac=aa:bb:cc:dd:ee:01' 'the cleared snapshot still names the MAC the trial armed against'
# A trial must not run while the full portal is armed: the trial flushes the
# nat chain the portal is using, so a trial there would tear the portal down.
printf 'armed|%s|%s|0\n' "$IFACE" "$GW" > "$RUN/portal.state"
run_script portal.sh trial aa:bb:cc:dd:ee:01 >/dev/null 2>&1
assert_eq "$?" 1 'the trial refuses to start while the full portal is armed'
assert_contains "$(cat "$SCGKEG_LOG_FILE" 2>/dev/null)" 'trial refused' 'and says why in the log'

# --- a refused trial says why, and an armed trial proves its rule ----------
# On the device the trial simply never armed (trial_armed=no, no rule) and
# every guard refused silently, so the interception looked broken when it
# had never been switched on. Each refusal must now name its reason on
# stderr, and a successful arm must confirm the rule is present.
reset_env
SCGKEG_PORTAL_TEST_FULL_GATE=0 run_script portal.sh tick >/dev/null 2>&1
out=$(run_script portal.sh trial aa:bb:cc:dd:ee:01 2>"$TMP/trial.err")
assert_eq "$?" 1 'a trial with no page receipt still refuses'
assert_contains "$(cat "$TMP/trial.err")" 'trial refused: no page receipt for aa:bb:cc:dd:ee:01' 'and names the missing receipt on stderr instead of failing silently'
run_script portal.sh client-request 192.168.43.5 "$GW"
printf 'portal=0\n' > "$SETTINGS"
out=$(run_script portal.sh trial aa:bb:cc:dd:ee:01 2>"$TMP/trial.err")
assert_eq "$?" 1 'a trial while the portal is switched off refuses'
assert_contains "$(cat "$TMP/trial.err")" 'trial refused: the portal is switched off' 'and says the portal is off instead of failing silently'
printf 'portal=1\n' > "$SETTINGS"
out=$(run_script portal.sh trial aa:bb:cc:dd:ee:01 2>/dev/null)
assert_eq "$?" 0 'the trial arms once the receipt and the switch are right'
assert_contains "$out" 'trial armed for aa:bb:cc:dd:ee:01' 'and confirms the arm to the caller'
assert_contains "$out" 'method redirect; the interception rule is present' 'after reading the rule back from the kernel'

# --- a failed probe clears the trial, its chains and its story --------------
# portal_down used to remove the trial file and leave both probe jumps
# installed, so a failed probe left rules nobody knew about and evidence that
# still claimed a live trial.
reset_env
SCGKEG_PORTAL_TEST_FULL_GATE=0 run_script portal.sh tick >/dev/null 2>&1
run_script portal.sh client-request 192.168.43.5 "$GW"
run_script portal.sh trial aa:bb:cc:dd:ee:01 >/dev/null 2>&1
assert_eq "$?" 0 'the trial arms in a clean preview state'
assert_contains "$(ipt_show nat)" 'SCGKEG_TRIAL_PROBE' 'arming installs the nat probe jump'
assert_contains "$(ipt_show raw)" 'SCGKEG_TRIAL_RAW' 'arming installs the raw probe jump'
: > "$PROBE_FAIL"
SCGKEG_PORTAL_TEST_FULL_GATE=0 run_script portal.sh tick >/dev/null 2>&1
assert_not_contains "$(ipt_show nat)" 'SCGKEG_TRIAL' 'a failed probe leaves no trial jump in the nat table'
assert_not_contains "$(ipt_show raw)" 'SCGKEG_TRIAL' 'a failed probe leaves no trial jump in the raw table'
assert_not_contains "$(ipt_show filter)" 'SCGKEG_TRIAL' 'a failed probe leaves no trial rule in the filter table'
ev=$(run_script portal.sh trial-evidence)
assert_contains "$ev" 'phase=cleared' 'the evidence says the failed trial was cleared'
# The snapshot has to hold the trial itself, not just the word "cleared": the
# failed probe is the case most likely to run on his phone, and a snapshot
# written after the rules were removed is a snapshot of nothing.
assert_contains "$ev" 'trial_mac=aa:bb:cc:dd:ee:01' 'the failed-probe snapshot still names the armed MAC'
assert_contains "$ev" 'SCGKEG_TRIAL_RAW' 'the failed-probe snapshot keeps the raw probe rule text'
assert_contains "$ev" 'SCGKEG_TRIAL_PROBE' 'the failed-probe snapshot keeps the nat probe rule text'
assert_contains "$ev" 'PREROUTING' 'the failed-probe snapshot keeps the hook it armed on'
rm -f "$PROBE_FAIL"

# --- a disable or an uninstall leaves no trial chain behind -----------------
reset_env
SCGKEG_PORTAL_TEST_FULL_GATE=0 run_script portal.sh tick >/dev/null 2>&1
run_script portal.sh client-request 192.168.43.5 "$GW"
run_script portal.sh trial aa:bb:cc:dd:ee:01 >/dev/null 2>&1
run_script portal.sh disable >/dev/null 2>&1
assert_not_contains "$(ipt_show nat)" 'SCGKEG_TRIAL' 'a disable leaves no trial jump in the nat table'
assert_not_contains "$(ipt_show raw)" 'SCGKEG_TRIAL' 'a disable leaves no trial jump in the raw table'
# And the sweep finds them when there is no state record at all.
reset_env
SCGKEG_PORTAL_TEST_FULL_GATE=0 run_script portal.sh tick >/dev/null 2>&1
run_script portal.sh client-request 192.168.43.5 "$GW"
run_script portal.sh trial aa:bb:cc:dd:ee:01 >/dev/null 2>&1
rm -f "$RUN/portal.state" "$RUN/portal.trial"
run_script portal.sh sweep >/dev/null 2>&1
assert_not_contains "$(ipt_show nat)" 'SCGKEG_TRIAL' 'the sweep finds a trial jump with no state record'
assert_not_contains "$(ipt_show raw)" 'SCGKEG_TRIAL' 'the sweep finds the raw trial jump too'

# An armed record from an earlier build must not carry a gate into preview.
reset_env
run_script portal.sh arm >/dev/null 2>&1
SCGKEG_PORTAL_TEST_FULL_GATE=0 run_script portal.sh tick >/dev/null 2>&1
assert_contains "$(run_script portal.sh status)" 'state=preview' 'a legacy armed state migrates to preview without needing a reboot'
assert_not_contains "$(ipt_show filter)" '-j SCGKEG_PORTAL' 'legacy IPv4 forwarding gate is removed during migration'
assert_not_contains "$(ipt6_show)" '-j SCGKEG_PORTAL6' 'legacy IPv6 forwarding gate is removed during migration'

# --- a script that will not parse cannot arm a gate ------------------------
# An arming that half-runs leaves rules installed by code nobody can read, so
# the parse check runs before anything is started or installed.
reset_env
modcopy="$TMP/modbroken"
rm -rf "$modcopy"
mkdir -p "$modcopy"
cp -r "$PROJECT_ROOT/scripts" "$PROJECT_ROOT/webroot-portal" "$modcopy/" 2>/dev/null || true
printf 'if then fi\n' >> "$modcopy/scripts/common.sh"
out=$(SCGKEG_ROOT="$modcopy" "$TEST_SH" "$modcopy/scripts/portal.sh" arm 2>&1)
assert_eq "$?" 1 'arming is refused when a script does not parse'
# portal_fail writes to the log and to portal.error, not to stdout: the refusal
# has to be readable on a phone with no shell.
assert_contains "$(cat "$DATA/portal.error" 2>/dev/null)" 'syntax' 'the error file names the syntax step'
assert_contains "$(cat "$DATA/portal.error" 2>/dev/null)" 'does not parse' 'and says which file will not parse'
assert_not_contains "$(ipt_show nat)" 'SCGKEG_PORTAL_NAT' 'nothing was installed by a tree that will not parse'
assert_not_contains "$(ipt_show filter)" 'SCGKEG_PORTAL' 'no gate was armed by a tree that will not parse'

# --- the gateway address changing under an armed gate ----------------------
# The server binds to the address read at arm time, and the redirect rewrites
# to whatever the interface carries at packet time: a changed gateway leaves
# the page bound to an address that no longer exists, and the gate has to come
# back on the new one instead of waiting for a failed health check to say so.
reset_env
run_script portal.sh arm >/dev/null 2>&1
assert_eq "$?" "0" "the gate arms before the gateway change"
sed -i 's/192\.168\.43\.1/192.168.44.1/' "$FIXTURE/addrs"
: > "$SCGKEG_LOG_FILE"
run_script portal.sh tick >/dev/null 2>&1
assert_contains "$(cat "$SCGKEG_LOG_FILE" 2>/dev/null)" "gateway address changed" "the tick notices a changed gateway address"
assert_contains "$(run_script portal.sh status 2>"$TMP/read.err")" "gateway=192.168.44.1" "the gate re-arms on the new gateway address"
assert_contains "$(ipt_show nat)" "-j SCGKEG_PORTAL_NAT" "interception is back on the new address"
sed -i 's/192\.168\.44\.1/192.168.43.1/' "$FIXTURE/addrs"

# --- the trial switches interception methods, loudly and one device only ---
# Each method is the same trial (one MAC, two minutes, no FORWARD DROP, full
# gate off) with a different terminal rule, so the device test can prove
# which mechanism this ROM honours. An unknown method refuses by name and
# installs nothing; the armed method is recorded in the trial file, so
# flipping the setting mid-trial cannot rewrite what the report says.
export SCGKEG_PORTAL_PROBE_IPS='203.0.113.7'
for _m in redirect dnat-gateway dnat-loopback redirect-altport redirect-all probe probe-ips; do
    reset_env
    SCGKEG_PORTAL_TEST_FULL_GATE=0 run_script portal.sh tick >/dev/null 2>&1
    run_script portal.sh client-request 192.168.43.5 "$GW"
    out=$(run_script portal.sh trial aa:bb:cc:dd:ee:01 "$_m" 2>/dev/null)
    assert_eq "$?" 0 "the $_m trial arms"
    assert_contains "$out" "method $_m; the interception rule is present" "the $_m trial confirms its own rule"
    assert_not_contains "$(ipt_show filter)" '-j SCGKEG_PORTAL ' "the $_m trial installs no forwarding gate"
    assert_not_contains "$(ipt6_show)" '-j SCGKEG_PORTAL6' "the $_m trial installs no IPv6 gate"
    report=$(run_script portal.sh trial-report)
    assert_contains "$report" "trial_method=$_m" "the report names the armed $_m method"
    assert_contains "$report" 'trial_rule=present' "the report finds the $_m rule"
    case "$_m" in
        redirect) assert_contains "$(ipt_show nat)" '-j REDIRECT --to-ports 80' 'redirect rewrites to the local page' ;;
        dnat-gateway) assert_contains "$(ipt_show nat)" "-j DNAT --to-destination $GW:80" 'dnat-gateway names the gateway' ;;
        dnat-loopback) assert_contains "$(ipt_show nat)" '-j DNAT --to-destination 127.0.0.1:80' 'dnat-loopback names loopback' ;;
        redirect-altport) assert_contains "$(ipt_show nat)" '-j REDIRECT --to-ports 8080' 'redirect-altport names the second server port' ;;
        probe-ips) assert_contains "$(ipt_show nat)" '-d 203.0.113.7' 'probe-ips narrows to the resolved probe address' ;;
        redirect-all) assert_not_contains "$(ipt_show nat)" '192.0.2.1' 'redirect-all matches every destination' ;;
        probe)
            assert_contains "$(ipt_show filter)" 'SCGKEG_TRIAL_FWD' 'probe installs its one-device forward chain'
            assert_contains "$(ipt_show filter)" '--dport 443 -j REJECT --reject-with tcp-reset' 'probe resets HTTPS at once'
            ;;
    esac
    run_script portal.sh trial-stop >/dev/null 2>&1
    assert_not_contains "$(ipt_show nat)" 'SCGKEG_TRIAL' "stopping the $_m trial leaves no nat jump"
    assert_not_contains "$(ipt_show raw)" 'SCGKEG_TRIAL' "stopping the $_m trial leaves no raw jump"
    assert_not_contains "$(ipt_show filter)" 'SCGKEG_TRIAL' "stopping the $_m trial leaves no filter jump"
done

# The saved setting is the default, an explicit argument wins over it, and an
# unknown method is a loud refusal that installs nothing.
reset_env
SCGKEG_PORTAL_TEST_FULL_GATE=0 run_script portal.sh tick >/dev/null 2>&1
run_script portal.sh client-request 192.168.43.5 "$GW"
run_script portal.sh method-set dnat-gateway >/dev/null 2>&1
assert_eq "$?" 0 'method-set saves a known method'
assert_eq "$(run_script portal.sh method)" 'dnat-gateway' 'method prints the saved method'
assert_contains "$(run_script portal.sh status)" 'method=dnat-gateway' 'status shows the selected method'
out=$(run_script portal.sh trial aa:bb:cc:dd:ee:01 2>/dev/null)
assert_contains "$out" 'method dnat-gateway' 'a trial with no method argument uses the saved one'
run_script portal.sh method-set probe >/dev/null 2>&1
report=$(run_script portal.sh trial-report)
assert_contains "$report" 'trial_method=dnat-gateway' 'flipping the setting mid-trial does not rewrite the armed method'
assert_contains "$report" 'selected_method=probe' 'and the report shows the new selection separately'
run_script portal.sh trial-stop >/dev/null 2>&1
out=$(run_script portal.sh trial aa:bb:cc:dd:ee:01 bogus-method 2>"$TMP/trial.err")
assert_eq "$?" 2 'an unknown method refuses'
assert_contains "$(cat "$TMP/trial.err")" 'trial refused: unknown interception method: bogus-method' 'and names the unknown method on stderr'
assert_not_contains "$(ipt_show nat)" 'SCGKEG_TRIAL' 'an unknown method installs nothing'
out=$(run_script portal.sh method-set bogus-method 2>"$TMP/trial.err")
assert_eq "$?" 2 'method-set refuses an unknown method'
assert_contains "$(cat "$TMP/trial.err")" 'unknown interception method: bogus-method' 'and says so instead of saving it'

# arm preview must stay preview: the dispatch used to discard the argument,
# so the documented preview command armed the full gate.
reset_env
run_script portal.sh arm preview >/dev/null 2>&1
assert_eq "$?" 0 'arm preview runs'
assert_contains "$(run_script portal.sh status)" 'state=preview' 'arm preview arms preview, not the gate'
assert_not_contains "$(ipt_show filter)" '-j SCGKEG_PORTAL ' 'arm preview installs no forwarding gate'

# manual arm must not bypass the preview guard: without the full-gate switch
# plain arm serves preview and installs no gate.
reset_env
(unset SCGKEG_PORTAL_TEST_FULL_GATE; run_script portal.sh arm >/dev/null 2>&1)
assert_eq "$?" 0 'arm without the full-gate switch still starts the server'
assert_contains "$(run_script portal.sh status)" 'state=preview' 'arm without the full-gate switch stays preview'
assert_not_contains "$(ipt_show filter)" '-j SCGKEG_PORTAL ' 'arm without the full-gate switch installs no forwarding gate'


# --- all-http-redirect: the discovery bundle --------------------------------
# Every plain-HTTP request from the one trial device is redirected, DNS is
# left honest and counted, :443 is reset, registered devices are exempt
# ahead of the redirect, and nothing is dropped.

reset_env
SCGKEG_PORTAL_TEST_FULL_GATE=0 run_script portal.sh tick >/dev/null 2>&1
run_script portal.sh register aa:bb:cc:dd:ee:09 "laptop" >/dev/null 2>&1
run_script portal.sh client-request 192.168.43.5 "$GW"
out=$(run_script portal.sh trial aa:bb:cc:dd:ee:01 all-http-redirect 2>"$TMP/trial.err")
assert_eq "$?" 0 'all-http-redirect trial arms'
assert_contains "$out" 'method all-http-redirect' 'arming names the method'
assert_contains "$(ipt_show nat)" '-i wlan1 -m mac --mac-source aa:bb:cc:dd:ee:01 -p tcp --dport 80 -j SCGKEG_PORTAL_NAT' 'all HTTP from the trial device jumps to the nat chain, no destination named'
assert_not_contains "$(ipt_show nat)" '192.0.2.1' 'the discovery bundle names no documentation address'
assert_contains "$(ipt_show nat)" '-A SCGKEG_PORTAL_NAT -m mac --mac-source aa:bb:cc:dd:ee:09 -j RETURN' 'a registered device is exempt ahead of the redirect'
assert_contains "$(ipt_show nat)" '-A SCGKEG_PORTAL_NAT -p tcp --dport 80 -j REDIRECT --to-ports 80' 'the terminal rule redirects to the local page'
assert_contains "$(ipt_show raw)" '--dport 53 -j SCGKEG_TRIAL_RAW' 'DNS from the trial device is counted at the raw hook'
assert_contains "$(ipt_show filter)" '-A SCGKEG_TRIAL_FWD -p udp --dport 53 -j ACCEPT' 'DNS udp is allowed through, never blocked'
assert_contains "$(ipt_show filter)" '-A SCGKEG_TRIAL_FWD -p tcp --dport 53 -j ACCEPT' 'DNS tcp is allowed through, never blocked'
assert_contains "$(ipt_show filter)" '-A SCGKEG_TRIAL_FWD -p tcp --dport 443 -j REJECT --reject-with tcp-reset' 'HTTPS is reset so the probes agree'
assert_not_contains "$(ipt_show filter)" '-j DROP' 'the discovery bundle drops nothing'
assert_not_contains "$(ipt_show filter)" '-j SCGKEG_PORTAL ' 'the full gate stays off during the discovery trial'
report=$(run_script portal.sh trial-report)
assert_contains "$report" 'trial_method=all-http-redirect' 'the report names the armed method'
assert_contains "$report" 'trial_reply=200' 'the report names the probe reply style'
assert_contains "$report" 'trial_device_registered=unregistered' 'the report says the trial device is not registered'
assert_contains "$report" 'trial_dns=' 'the report carries the DNS counter line'
assert_contains "$report" 'trial_https=' 'the report carries the HTTPS counter line'
assert_contains "$report" 'trial_rule=present' 'the report finds the bundle installed'
# Exercise counter parsing against realistic `iptables -L -v -n -x` rows. The
# registered-device RETURN counter must not be mistaken for redirected traffic.
printf '%s\n' \
    'nat|SCGKEG_PORTAL_NAT|-m mac --mac-source aa:bb:cc:dd:ee:09 -j RETURN|7|700' \
    'nat|SCGKEG_PORTAL_NAT|-p tcp --dport 80 -j REDIRECT --to-ports 80|5|500' \
    'nat|PREROUTING|-i wlan1 -m mac --mac-source aa:bb:cc:dd:ee:01 -p tcp --dport 80 -j SCGKEG_PORTAL_NAT|0|0' \
    > "$IPT_STATE/counters"
report=$(run_script portal.sh trial-report)
assert_contains "$report" 'trial_nat=0 0' 'a zero counter remains a measured zero'
assert_contains "$report" 'trial_redirect=5 500' 'the target counter ignores the preceding registered-device RETURN'
assert_contains "$report" 'trial_control=0 0' 'the control counter also preserves a measured zero'
assert_contains "$report" 'trial_raw=0 0' 'the broad-method raw counter follows its live probe-chain jump'
run_script portal.sh trial-stop >/dev/null 2>&1
assert_not_contains "$(ipt_show nat)" 'SCGKEG_PORTAL_NAT' 'trial-stop removes the nat chain'
assert_not_contains "$(ipt_show nat)" 'SCGKEG_TRIAL_CTL' 'trial-stop removes the control-counter chain'
assert_not_contains "$(ipt_show filter)" 'SCGKEG_TRIAL_FWD' 'trial-stop removes the forward companion chain'
assert_not_contains "$(ipt_show raw)" 'SCGKEG_TRIAL_RAW' 'trial-stop removes the raw counter chain'

# The reply style is a persisted switch, validated like the method.
out=$(run_script portal.sh reply-set 302)
assert_eq "$out" 'portal_reply=302' 'reply-set saves the 302 style'
assert_eq "$(run_script portal.sh reply)" '302' 'reply reads the saved style back'
assert_contains "$(run_script portal.sh status)" 'reply=302' 'status carries the reply style for the WebUI selector'
out=$(run_script portal.sh reply-set bogus 2>"$TMP/trial.err")
assert_eq "$?" 2 'reply-set refuses an unknown style'
assert_contains "$(cat "$TMP/trial.err")" 'unknown probe reply style: bogus' 'and says so instead of saving it'
run_script portal.sh reply-set 200 >/dev/null 2>&1
out=$(run_script portal.sh method-set all-http-redirect)
assert_eq "$out" 'portal_method=all-http-redirect' 'method-set accepts the discovery bundle'

# --- real registration: name, MAC, cookie, expiry, delete -------------------

reset_env
cookie=$(run_script portal.sh register aa:bb:cc:dd:ee:01 "Ahmed Phone")
assert_eq "$?" 0 'register with a name succeeds'
case "$cookie" in
    '' | *[!A-Za-z0-9_-]*) fail "register prints the bound cookie id (got: $cookie)" ;;
    *) pass 'register prints the bound cookie id' ;;
esac
assert_contains "$(cat "$DATA/portal/clients.tsv")" "aa:bb:cc:dd:ee:01|Ahmed Phone|" 'the row binds the name to the MAC'
assert_contains "$(cat "$DATA/portal/clients.tsv")" "|active|$cookie|" 'the row binds the cookie id'
who=$(run_script portal.sh whoami aa:bb:cc:dd:ee:01 "$cookie")
assert_contains "$who" 'registered|Ahmed Phone|' 'whoami recognises the device by MAC and name'
assert_contains "$who" '|yes' 'whoami reports the re-read cookie matches'
who=$(run_script portal.sh whoami aa:bb:cc:dd:ee:01 "wrong-cookie-1")
assert_contains "$who" 'registered|Ahmed Phone|' 'a wrong cookie does not unregister the MAC'
assert_contains "$who" '|no' 'whoami reports the cookie mismatch honestly'
who=$(run_script portal.sh whoami aa:bb:cc:dd:ee:07 "")
assert_eq "$who" 'unregistered||0|no' 'an unknown device is unregistered'
# A name can never break the row format.
run_script portal.sh register aa:bb:cc:dd:ee:02 'Bad|Name' >/dev/null 2>&1
assert_contains "$(cat "$DATA/portal/clients.tsv")" 'aa:bb:cc:dd:ee:02|BadName|' 'the field separator is stripped from names'
# Expiry: a row past its grace period reads expired and stops counting.
printf 'aa:bb:cc:dd:ee:03|Old|1|1|active|oldcookie1|1\n' >> "$DATA/portal/clients.tsv"
who=$(run_script portal.sh whoami aa:bb:cc:dd:ee:03 "oldcookie1")
assert_contains "$who" 'expired|Old|' 'a registration past its grace period reads expired'
assert_contains "$(run_script portal.sh status)" 'clients=2' 'expired registrations do not count as registered'
# Delete removes the row entirely: the retest path.
out=$(run_script portal.sh delete aa:bb:cc:dd:ee:01)
assert_eq "$out" 'deleted aa:bb:cc:dd:ee:01' 'delete reports what it removed'
assert_not_contains "$(cat "$DATA/portal/clients.tsv")" 'aa:bb:cc:dd:ee:01' 'delete removes the row, not just the state'
who=$(run_script portal.sh whoami aa:bb:cc:dd:ee:01 "$cookie")
assert_eq "$who" 'unregistered||0|no' 'after delete the device registers from zero'
out=$(run_script portal.sh delete not-a-mac 2>"$TMP/trial.err")
assert_eq "$?" 2 'delete refuses an invalid MAC'

# The CGI: form with a name field, POST binds name+cookie, reopening shows
# the registered state, and a probe is answered in the saved style.
reset_env
SCGKEG_PORTAL_TEST_FULL_GATE=0 run_script portal.sh tick >/dev/null 2>&1
printf '192.168.43.5|aa:bb:cc:dd:ee:01|REACHABLE|wlan1|ipv4\n' > "$DATA/clients.snapshot"
cgi() {
    SCGKEG_ROOT="$PROJECT_ROOT" SCGKEG_STATE_DIR="$SCGKEG_STATE_DIR" \
    REMOTE_ADDR=192.168.43.5 HTTP_HOST="$GW" REQUEST_METHOD="${1:-GET}" \
    REQUEST_URI="${2:-/cgi-bin/register}" HTTP_COOKIE="${3:-}" \
    HTTP_USER_AGENT='Mozilla/5.0 (Linux; Android 14; SM-S918B Build/UP1A)' \
    CONTENT_LENGTH="${4:-0}" sh "$PROJECT_ROOT/webroot-portal/cgi-bin/register"
}
page=$(cgi GET /cgi-bin/register)
assert_contains "$page" 'name="name"' 'the register page asks for a name'
assert_contains "$page" 'SM-S918B' 'the device model is suggested from the User-Agent'
body='name=Ahmed+Phone'
page=$(printf '%s' "$body" | cgi POST /cgi-bin/register "" "${#body}")
assert_contains "$page" 'تم التسجيل يا Ahmed Phone' 'posting the name registers and greets by name'
assert_contains "$page" 'Set-Cookie: scgkeg_id=' 'registration sets the per-device cookie'
bound=$(printf '%s' "$page" | sed -n 's/.*scgkeg_id=\([A-Za-z0-9_-]*\).*/\1/p' | head -n 1)
page=$(cgi GET /cgi-bin/register "scgkeg_id=$bound")
assert_contains "$page" 'جهازك مسجل يا Ahmed Phone' 'reopening the page shows the registered state and name'
# In production the probe paths are static files and the E404 page, so a
# probe never reaches this CGI with a probe URI; these assertions still hold
# the CGI's own arms directly. The refresh a client actually follows from the
# static page is the ?from=probe one, asserted last.
page=$(cgi GET /generate_204 "scgkeg_id=$bound")
assert_contains "$page" '204 No Content' 'a registered device probe gets a clean 204'
page=$(cgi GET /check_network_status.txt "scgkeg_id=$bound")
case "$page" in *'Status: 200 OK'*'NetworkManager is online'*) pass 'the Android network-status probe returns HTTP 200 with the online message' ;; *) fail 'the Android network-status probe returns HTTP 200 with the online message' ;; esac
page=$(cgi GET /wifiredirect.html "scgkeg_id=$bound")
assert_contains "$page" '204 No Content' 'the Wi-Fi redirect probe gets a clean 204'
page=$(cgi GET '/cgi-bin/register?from=probe' "scgkeg_id=$bound")
assert_contains "$page" '204 No Content' 'a registered probe refresh still gets a clean 204'
run_script portal.sh delete aa:bb:cc:dd:ee:01 >/dev/null 2>&1

# The unregistered arms of the same CGI, on the path a client actually takes:
# the static probe page refreshes to ?from=probe, and the saved reply style
# decides whether the device gets the form in place or a redirect to the
# portal page. Without these the two reply-set arms had no test at all.
page=$(cgi GET '/cgi-bin/register?from=probe')
assert_contains "$page" 'name="name"' 'an unregistered probe refresh is answered with the page in place by default'
run_script portal.sh reply-set 302 >/dev/null 2>&1
page=$(cgi GET '/cgi-bin/register?from=probe')
assert_contains "$page" '302 Found' 'with the 302 style an unregistered probe refresh is redirected'
assert_contains "$page" "Location: http://$GW/cgi-bin/register" 'the redirect names the gateway portal page'
run_script portal.sh reply-set 200 >/dev/null 2>&1


# --- an expired trial takes every chain it installed with it ---------------
# The expiry path is the one a user actually hits: the window closes while the
# supervisor may not be running, and the next entry point takes the trial down.
# Only the nat jump was asserted there, so a leak of the control, raw or
# forwarding chains on that path would have left the suite green. The probe
# method is the one that installs all of them, so it is the one armed here: a
# raw jump, a control chain, a probe chain, the scoped nat chain and a
# forwarding chain that rejects 443.
reset_env
SCGKEG_PORTAL_TEST_FULL_GATE=0 run_script portal.sh tick >/dev/null 2>&1
run_script portal.sh client-request 192.168.43.5 "$GW"
run_script portal.sh trial aa:bb:cc:dd:ee:01 probe >/dev/null 2>&1
assert_eq "$?" 0 'a probe-method trial arms, so the expiry path has every chain to remove'
assert_contains "$(ipt_show nat)" 'SCGKEG_TRIAL_CTL' 'the armed trial holds the control chain'
assert_contains "$(ipt_show nat)" 'SCGKEG_TRIAL_PROBE' 'the armed trial holds the probe chain'
assert_contains "$(ipt_show nat)" 'SCGKEG_PORTAL_NAT' 'the armed trial holds the scoped interception chain'
assert_contains "$(ipt_show raw)" 'SCGKEG_TRIAL_RAW' 'the armed trial holds the raw jump'
assert_contains "$(ipt_show filter)" 'SCGKEG_TRIAL_FWD' 'the armed trial holds the forwarding chain'
assert_contains "$(ipt_show filter)" 'tcp-reset' 'the armed trial rejects 443 for that device'
# A record whose window has closed, then a status read: that is the expiry
# path, and no supervisor tick runs between the arm and the read.
printf '1|aa:bb:cc:dd:ee:01|probe|200\n' > "$RUN/portal.trial"
run_script portal.sh status >/dev/null 2>&1
assert_not_contains "$(ipt_show nat)" 'SCGKEG_TRIAL_CTL' 'expiry removes the control chain and its jump'
assert_not_contains "$(ipt_show nat)" 'SCGKEG_TRIAL_PROBE' 'expiry removes the probe chain and its jump'
assert_not_contains "$(ipt_show nat)" 'SCGKEG_PORTAL_NAT' 'expiry removes the scoped interception chain and its jump'
assert_not_contains "$(ipt_show raw)" 'SCGKEG_TRIAL_RAW' 'expiry removes the raw chain and its jump'
assert_not_contains "$(ipt_show filter)" 'SCGKEG_TRIAL_FWD' 'expiry removes the forwarding chain and its jump'
assert_not_contains "$(ipt_show filter)" 'tcp-reset' 'expiry removes the 443 rejection'
if [ -f "$RUN/portal.trial" ]; then fail "the expired record survived the expiry path"; else pass "the expired record is gone after the expiry path"; fi

# --- rules=partial has a test ----------------------------------------------
# portal_live_rules answers present, absent, partial or unknown, and the WebUI
# shows it as the "full portal rules" row. The partial branch had no test at
# all, so a half-installed gate could answer anything and the suite would stay
# green. This builds the state that branch names: the forwarding gate without
# its nat jump, and then the nat jump without the forwarding gate.
reset_env
run_script portal.sh arm >/dev/null 2>&1
assert_eq "$?" 0 'the full gate arms, so there is a present state to break'
assert_contains "$(run_script portal.sh status)" 'rules=present' 'both jumps installed reads as present'
"$BIN/iptables" -t nat -D PREROUTING -i "$IFACE" -j SCGKEG_PORTAL_NAT
assert_contains "$(run_script portal.sh status)" 'rules=partial' 'the forwarding gate without its nat jump reads as partial'
"$BIN/iptables" -t nat -I PREROUTING 1 -i "$IFACE" -j SCGKEG_PORTAL_NAT
"$BIN/iptables" -D FORWARD -i "$IFACE" -j SCGKEG_PORTAL
assert_contains "$(run_script portal.sh status)" 'rules=partial' 'the nat jump without the forwarding gate reads as partial'
assert_not_contains "$(run_script portal.sh status)" 'rules=unknown' 'a readable iptables is never reported as unknown'

# --- a read closes an expired trial, and the snapshot says what it found ----
# Expiry must not wait for the supervisor, so the read entry points take an
# expired trial down before they answer: status and trial-report are not pure
# reads. That is deliberate rather than an accident, and this pins the chosen
# behaviour together with its escape hatch - the clear writes its evidence
# first, so what was left behind is still readable after the rules are gone.
reset_env
SCGKEG_PORTAL_TEST_FULL_GATE=0 run_script portal.sh tick >/dev/null 2>&1
run_script portal.sh client-request 192.168.43.5 "$GW"
run_script portal.sh trial aa:bb:cc:dd:ee:01 probe >/dev/null 2>&1
printf '1|aa:bb:cc:dd:ee:01|probe|200\n' > "$RUN/portal.trial"
# The engine's log, not the mock's: count_log counts iptables commands.
tick_free_hits() { grep -c -e 'outside the supervisor tick' "$SCGKEG_LOG_FILE" 2>/dev/null || true; }
before=$(tick_free_hits)
run_script portal.sh status >/dev/null 2>&1
after=$(tick_free_hits)
assert_eq "$after" "$((before + 1))" 'the status read is what ended the expired trial, and it says so in the log'
if [ -f "$RUN/portal.trial" ]; then fail "the expired record survived the status read"; else pass "the expired record is gone after the status read"; fi
ev=$(run_script portal.sh trial-evidence)
assert_contains "$ev" 'phase=cleared' 'the snapshot records that the trial was cleared, not that it vanished'
assert_contains "$ev" 'SCGKEG_TRIAL_CTL' 'the cleared snapshot still shows the control chain that was installed when the read arrived'
assert_contains "$ev" 'SCGKEG_PORTAL_NAT' 'the cleared snapshot still shows the interception chain the read removed'
report=$(run_script portal.sh trial-report)
assert_contains "$report" 'trial_armed=no' 'the report after the read does not claim an armed trial'
assert_not_contains "$report" 'trial_seconds_left=-' 'and never prints a negative remaining time'

# --- the webroot ------------------------------------------------------------

for f in index.html probe.html generate_204 gen_204 hotspot-detect.html \
    ncsi.txt connecttest.txt canonical.html success.txt \
    cgi-bin/register cgi-bin/ping; do
    if [ -f "$PROJECT_ROOT/webroot-portal/$f" ]; then
        pass "webroot-portal/$f exists"
    else
        fail "webroot-portal/$f is missing"
    fi
done
# The checkout may store the CGI at 0644 (build.sh sets 0755 at packaging),
# so check the packaged build output, not the checkout exec bit.
if (cd "$PROJECT_ROOT" && sh ./build.sh >/dev/null 2>&1); then
    _zip=$(ls "$PROJECT_ROOT"/dist/*.zip 2>/dev/null | head -1)
    _mode=$(zipinfo "$_zip" webroot-portal/cgi-bin/register 2>/dev/null | awk '{print $1}')
    case "$_mode" in
        -rwxr-xr-x) pass "the packaged CGI entry point is executable" ;;
        *) fail "the packaged CGI entry point is not executable (mode: ${_mode:-unknown})" ;;
    esac
else
    fail "packaged build failed, cannot verify CGI exec bit"
fi
assert_not_contains "$(cat "$PROJECT_ROOT/webroot-portal/cgi-bin/register" 2>/dev/null)" 'REMOTE_ADDR}' "the CGI never trusts the address as the identity"

# BusyBox httpd serves its E404 target as a static file and never runs it
# as CGI, so the target must be the static probe page (no leading slash,
# or httpd cannot find it), meta-refreshing to the register CGI.
assert_contains "$(cat "$PROJECT_ROOT/scripts/portal.sh")" "E404:probe.html" 'the E404 target is the static probe page'
assert_not_contains "$(cat "$PROJECT_ROOT/scripts/portal.sh")" "E404:/cgi-bin/register" 'the E404 target is never the CGI itself'
assert_contains "$(cat "$PROJECT_ROOT/webroot-portal/probe.html" 2>/dev/null)" 'url=/cgi-bin/register?from=probe' 'the probe page refreshes to the register CGI'
page=$(cgi GET '/cgi-bin/register?from=probe')
assert_contains "$page" 'name="name"' 'an unregistered probe refresh lands on the name form'

finish
