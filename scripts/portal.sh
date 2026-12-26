#!/system/bin/sh
# SCGKEG — captive portal engine
# Author: GEKA (@GEKA_EP)
# Channel: https://t.me/SCGKEG
#
# A client that connects to the hotspot gets a page and presses one button.
# The device is then known by its MAC address, which is the only key that
# survives the address it was handed changing (an IP-keyed portal logs the
# client out on the next DHCP renewal). The MAC comes from the neighbour
# table, never from the request: an address is not an identity.
#
# Commands:
#   arm [preview]         start the server and verify it; install the gate only
#                         with SCGKEG_PORTAL_TEST_FULL_GATE=1 (tests only)
#   down                  remove the gate, stop the server (idempotent)
#   ensure                arm when the hotspot is up and the portal is enabled
#   tick                  one supervisor cycle: fail open first, then retry
#   register MAC [LABEL]  let one device through the gate
#   unregister MAC        take one device out of the gate
#   list                  print the registered devices
#   status                one line: state, interface, gateway, clients, server
#   resolve               print the HTTP server that would be used, or nothing
#   sweep                 remove our chains when no state record exists
#   mac-for-ip IP         print the MAC that address resolves to
#   pending               devices connected but not registered: mac|ip|state
#
# The gate is a jump, never a policy. `iptables -P FORWARD DROP` is what every
# Android portal project in the survey does, and it is how a portal turns into
# a hotspot with no internet that nobody can sign in to. This script never
# writes a policy rule: it adds one jump, and removing that jump restores
# exactly the state the module found.
#
# Fail-open invariant: rules exist only while a proven-working server is
# listening. If the server cannot be resolved, started, probed or read back,
# no rules are installed. If a live portal's server dies, the gate comes down
# first and the restart is attempted second.

case "$0" in
    */*) MODDIR=${0%/*} ;;
    *) MODDIR=. ;;
esac
SCRIPTDIR="$MODDIR"
[ -f "$SCRIPTDIR/common.sh" ] || SCRIPTDIR="${MODDIR%/scripts}/scripts"
ROOTDIR=${SCRIPTDIR%/scripts}
[ -n "$ROOTDIR" ] || ROOTDIR=.

# shellcheck disable=SC1091
. "$SCRIPTDIR/common.sh" || { printf 'portal.sh: common.sh is missing\n' >&2; exit 1; }

KSU_BUSYBOX="/data/adb/ksu/bin/busybox"

PORTAL_DIR="$SCGKEG_DATA_DIR/portal"
CLIENTS_FILE="$PORTAL_DIR/clients.tsv"
SNAPSHOT_FILE="$SCGKEG_DATA_DIR/clients.snapshot"
STATE_FILE="$SCGKEG_RUN_DIR/portal.state"
TRIAL_FILE="$SCGKEG_RUN_DIR/portal.trial"
RECEIPT_FILE="$SCGKEG_RUN_DIR/portal.receipt"
TRIAL_ADDRESS=192.0.2.1
# A page hit may extend the window, but never past this: without a hard
# end the two-minute trial is really "two minutes since the last hit", and a
# device that keeps reloading the page keeps the gate open indefinitely.
TRIAL_MAX_SECONDS=${SCGKEG_PORTAL_TRIAL_MAX:-600}
# A value that is not a whole number, or is shorter than the window it
# bounds, would make the arithmetic below meaningless; fall back rather
# than arm a trial with a deadline that cannot be computed.
case "$TRIAL_MAX_SECONDS" in
    '' | *[!0-9]*) TRIAL_MAX_SECONDS=600 ;;
esac
if ! [ "$TRIAL_MAX_SECONDS" -ge 120 ] 2>/dev/null; then TRIAL_MAX_SECONDS=600; fi
# The trial writes its own evidence before anything clears it: a failed
# trial has three causes that look identical from the client, and the rule
# and its counters are gone within a minute of the window closing.
TRIAL_EVIDENCE="$SCGKEG_RUN_DIR/portal.trial.evidence"
TRIAL_RAW_CHAIN="SCGKEG_TRIAL_RAW"
TRIAL_PROBE_CHAIN="SCGKEG_TRIAL_PROBE"
TRIAL_FWD_CHAIN="SCGKEG_TRIAL_FWD"
TRIAL_CTL_CHAIN="SCGKEG_TRIAL_CTL"
ERROR_FILE="$SCGKEG_DATA_DIR/portal.error"
PID_FILE="$SCGKEG_RUN_DIR/portal.pid"
SERVER_LOG="$SCGKEG_LOG_DIR/portal-httpd.log"
WEBROOT="$ROOTDIR/webroot-portal"
HTTPD_CONF="$SCGKEG_CONFIG_DIR/portal-httpd.conf"
IFACE_FILE="$SCGKEG_RUN_DIR/active_iface"

CHAIN="SCGKEG_PORTAL"
NAT_CHAIN="SCGKEG_PORTAL_NAT"
# The gate has to hold IPv6 too. iptables and ip6tables are separate rule sets,
# so a v4-only gate is a gate an IPv6 client walks around: it never sees the
# page and never registers. Same shape as the v4 chain, no NAT (there is
# nothing to redirect an IPv6 client to; the page is served over v4).
CHAIN6="SCGKEG_PORTAL6"
V6_FILE="$SCGKEG_RUN_DIR/portal.v6"
# Liveness is not the pid. A hung httpd is a live process with a dead page:
# the gate stays up, clients are blocked and nobody can register. So the two
# requests arming already makes are repeated each supervisor cycle.
# The first failed local probe takes interception down until a fresh arm.
PROBE_FILE="$SCGKEG_RUN_DIR/portal.probe"
PROBE_TICKS="$SCGKEG_RUN_DIR/portal.probe.ticks"
PROBE_EVERY=${SCGKEG_PORTAL_PROBE_EVERY:-1}
RETRY_FILE="$SCGKEG_RUN_DIR/portal.retry"
RETRY_PAUSE=${SCGKEG_PORTAL_RETRY_PAUSE:-300}
SETTINGS="$SCGKEG_CONFIG_DIR/settings.conf"

usage() {
    "$SCGKEG_CAT" <<'EOF'
portal.sh — SCGKEG captive portal

  arm [preview]         start the server and verify it; install the gate only
                        with the preview argument absent AND
                        SCGKEG_PORTAL_TEST_FULL_GATE=1, which no shipped path
                        sets - an enabled build arms into preview and
                        intercepts nothing
  down                  remove whatever was installed, stop the server
  ensure                arm when the hotspot is up and the portal is enabled
  tick                  one supervisor cycle
  preview-mode          print the recorded state word (preview, armed, down)
  register MAC [LABEL]  let one device through
  unregister MAC        take one device out
  list                  print the registered devices
  status                one line of state
  resolve               print the HTTP server that would be used
  sweep                 remove our chains when no state record exists
  mac-for-ip IP         print the MAC that address resolves to
  client-request IP HOST
                        record a CGI request: the receipt a trial needs
  trial MAC [METHOD]    arm the one-device trial for two minutes from the
                        last page hit; METHOD is one of redirect (default),
                        dnat-gateway, dnat-loopback, redirect-altport,
                        redirect-all, probe, probe-ips, all-http-redirect.
                        Without METHOD the saved portal_method setting is used
  method                print the saved trial interception method
  method-set METHOD     save the trial interception method (validated)
  reply                 print the saved probe reply style (200 or 302)
  reply-set STYLE       save the probe reply style (200 in place, 302 redirect)
  delete MAC            remove one registration entirely (retest from zero)
  whoami MAC [COOKIE]   registered|name|expires|cookie_match for one device
  trial-stop            remove the trial and its chains
  trial-report          what the trial armed against, and whether the rule,
                        the counters and the log saw anything
  trial-evidence        the snapshot the trial wrote before it was cleared
  diagnose              the portal's rules, counters, neighbours and CGI log
  enable | disable      write the portal setting and let the tick apply it
EOF
}

# --- config -----------------------------------------------------------------

portal_enabled() {
    [ "$(scgkeg_get_config "$SETTINGS" portal 2>/dev/null)" = "1" ]
}

# The interception methods the one-device trial can switch between, so a
# device test can tell which mechanism this ROM actually honours instead of
# guessing. Every method is trial-scoped: one MAC, two minutes, no FORWARD
# DROP, and the full gate stays off. redirect is the shipped default and the
# only method the full gate uses; the others exist to be proven or ruled out
# on the device, one at a time, from the WebUI selector.
#   redirect         documentation address -> REDIRECT to local :80
#   dnat-gateway     documentation address -> DNAT to <gateway>:80
#   dnat-loopback    documentation address -> DNAT to 127.0.0.1:80
#   redirect-altport documentation address -> REDIRECT to a second page
#                    server on :8080 (is port 80 itself the problem?)
#   probe-ips        only Android's own probe addresses, plus the :443 reset
#   redirect-all     every plain-HTTP request from the device -> local :80
#   probe            redirect-all plus an immediate TCP reset on :443, the
#                    shape that makes Android raise its sign-in prompt
#   all-http-redirect
#                    the discovery recipe the nine-project comparison found
#                    repeated wherever a portal actually answers a probe,
#                    bundled in one trial: every plain-HTTP request from the
#                    device is REDIRECTed to the page with registered-MAC
#                    RETURN exemptions first, DNS is left honest (port 53
#                    allowed through, never blocked, counted), and :443 is
#                    reset so the HTTP and HTTPS probes agree the network
#                    is a portal. One device, two minutes, own chains only.
portal_trial_method_valid() {
    case "${1:-}" in
        redirect | dnat-gateway | dnat-loopback | redirect-altport | redirect-all | probe | probe-ips | all-http-redirect) return 0 ;;
        *) return 1 ;;
    esac
}

portal_trial_method() {
    _ptm_method=$(scgkeg_get_config "$SETTINGS" portal_method 2>/dev/null)
    [ -n "${_ptm_method:-}" ] || _ptm_method=redirect
    printf '%s\n' "$_ptm_method"
}

# Methods that match every destination, not only the documentation address.
portal_trial_method_all() {
    case "${1:-}" in
        redirect-all | probe | probe-ips | all-http-redirect) return 0 ;;
        *) return 1 ;;
    esac
}

# How the page answers a captive-portal probe that was redirected to it:
# 200 serves the register page in place of the probe reply (6lj, rupta1),
# 302 sends the client to the portal page (devoajit). Which one makes a
# given client raise its sign-in prompt is a device question, so it is a
# switch, persisted like the method and read at trial arm time.
portal_reply_valid() {
    case "${1:-}" in
        200 | 302) return 0 ;;
        *) return 1 ;;
    esac
}

portal_reply_style() {
    _prs_style=$(scgkeg_get_config "$SETTINGS" portal_reply 2>/dev/null)
    portal_reply_valid "${_prs_style:-}" || _prs_style=200
    printf '%s\n' "$_prs_style"
}

portal_log() {
    scgkeg_log "portal: $*"
}

# Every failure names the step that failed, in the log and in portal.error,
# so "the portal did not arm" is never a mystery on a phone with no shell.
portal_fail() {
    _step="$1"
    _why="$2"
    portal_log "arm refused at step '$_step': $_why"
    scgkeg_atomic_write "$ERROR_FILE" "step=$_step why=$_why" 2>/dev/null || true
    return 1
}

# --- what the module currently looks like -----------------------------------

portal_iface() {
    [ -f "$IFACE_FILE" ] || return 1
    _iface=$(scgkeg_trim "$("$SCGKEG_CAT" "$IFACE_FILE" 2>/dev/null)")
    scgkeg_valid_iface "$_iface" || return 1
    printf '%s\n' "$_iface"
}

portal_gateway() {
    _pg_iface="$1"
    # -o keeps the interface name, the "inet" token and the address on one
    # line, which is the only form that parses the same on Android and in the
    # test double.
    "$SCGKEG_IP" -o -4 addr show dev "$_pg_iface" 2>/dev/null \
        | "$SCGKEG_AWK" '
            {
                for (i = 1; i < NF; i++) {
                    if ($i == "inet") { cidr = $(i + 1); sub(/\/.*/, "", cidr); print cidr; exit }
                }
            }'
}

portal_state_field() {
    _field="$1"
    [ -f "$STATE_FILE" ] || return 1
    "$SCGKEG_AWK" -F'|' -v f="$_field" '
        $1 == "armed" || $1 == "degraded" || $1 == "preview" { if (f == "state") print $1; else if (f == "iface") print $2; else if (f == "gw") print $3; else if (f == "fails") print $4 }
    ' "$STATE_FILE" 2>/dev/null | "$SCGKEG_SED" -n '1p'
}

portal_armed() {
    [ "$(portal_state_field state 2>/dev/null)" = "armed" ]
}

portal_write_state() {
    _st="$1"
    _si="$2"
    _sg="$3"
    _sf="$4"
    scgkeg_atomic_write "$STATE_FILE" "$_st|$_si|$_sg|${_sf:-0}"
}

portal_clear_state() {
    "$SCGKEG_RM" -f "$STATE_FILE" 2>/dev/null || true
}

# --- binaries ---------------------------------------------------------------

# Resolved once per process, in the module's usual order: an explicit
# override for tests, the ROM's binary, the KernelSU BusyBox applet, PATH.
portal_iptables_resolve() {
    if [ -n "${SCGKEG_IPTABLES:-}" ]; then
        scgkeg_cmd_usable "$SCGKEG_IPTABLES" && { printf '%s\n' "$SCGKEG_IPTABLES"; return 0; }
        return 1
    fi
    for _ipt in /system/bin/iptables /system/xbin/iptables; do
        [ -x "$_ipt" ] && { printf '%s\n' "$_ipt"; return 0; }
    done
    if [ -x "$KSU_BUSYBOX" ] && "$KSU_BUSYBOX" --list 2>/dev/null | "$SCGKEG_GREP" -qx 'iptables'; then
        printf '%s iptables\n' "$KSU_BUSYBOX"
        return 0
    fi
    if command -v iptables >/dev/null 2>&1; then
        command -v iptables
        return 0
    fi
    return 1
}

portal_sha256() {
    if [ -x "$KSU_BUSYBOX" ] && "$KSU_BUSYBOX" --list 2>/dev/null | "$SCGKEG_GREP" -qx 'sha256sum'; then
        "$KSU_BUSYBOX" sha256sum "$1" 2>/dev/null | "$SCGKEG_AWK" '{ print $1; exit }'
        return 0
    fi
    command -v sha256sum >/dev/null 2>&1 || return 1
    sha256sum "$1" 2>/dev/null | "$SCGKEG_AWK" '{ print $1; exit }'
}

# A bundled binary is only trusted with a checksum record (bin/README.md):
# an unverified binary is refused, never run.
portal_ip6tables_resolve() {
    if [ -n "${SCGKEG_IP6TABLES:-}" ]; then
        scgkeg_cmd_usable "$SCGKEG_IP6TABLES" && { printf '%s\n' "$SCGKEG_IP6TABLES"; return 0; }
        return 1
    fi
    for _ip6 in /system/bin/ip6tables /system/xbin/ip6tables; do
        [ -x "$_ip6" ] && { printf '%s\n' "$_ip6"; return 0; }
    done
    if [ -x "$KSU_BUSYBOX" ] && "$KSU_BUSYBOX" --list 2>/dev/null | "$SCGKEG_GREP" -qx 'ip6tables'; then
        printf '%s ip6tables\n' "$KSU_BUSYBOX"
        return 0
    fi
    if command -v ip6tables >/dev/null 2>&1; then
        command -v ip6tables
        return 0
    fi
    return 1
}

# Registration rows: mac|name|first|last|state|cookie|expires. Rows written
# before the cookie/expiry fields existed have five fields; an empty expiry
# is read as "no expiry recorded" and stays active, so an update never logs
# a registered device out. New registrations always carry both.
portal_row_active() {
    [ "${1:-}" = "active" ] || return 1
    case "${2:-}" in
        '' | 0) return 0 ;;
        *[!0-9]*) return 1 ;;
    esac
    _pra_now=$(scgkeg_now) || return 0
    [ "$2" -gt "$_pra_now" ]
}

portal_registration_days() {
    _prd_days=$(scgkeg_get_config "$SETTINGS" portal_registration_days 2>/dev/null)
    case "${_prd_days:-}" in
        '' | *[!0-9]* | 0) _prd_days=30 ;;
    esac
    [ "$_prd_days" -le 3650 ] || _prd_days=3650
    printf '%s\n' "$_prd_days"
}

portal_valid_cookie() {
    case "${1:-}" in
        '' | *[!A-Za-z0-9_-]*) return 1 ;;
    esac
    [ "${#1}" -ge 8 ] && [ "${#1}" -le 64 ]
}

portal_new_cookie() {
    _pnc_hex=""
    if [ -r /dev/urandom ]; then
        _pnc_hex=$("$SCGKEG_HEAD" -c 64 /dev/urandom 2>/dev/null | "$SCGKEG_TR" -cd 'a-zA-Z0-9' | "$SCGKEG_HEAD" -c 24)
    fi
    if portal_valid_cookie "${_pnc_hex:-}"; then
        printf '%s\n' "$_pnc_hex"
        return 0
    fi
    printf 'scgkeg-%s-%s\n' "$(scgkeg_now)" "$$"
}

# A name is display text, never a key: strip the field separator and control
# characters and cap the length, so a name can never break the row format.
portal_sanitize_name() {
    printf '%s' "${1:-}" | "$SCGKEG_TR" -d '|\000-\037\177' | "$SCGKEG_SED" -n '1p' | "$SCGKEG_CUT" -c 1-64
}

# The IPv6 gate: registered MACs accepted, everything else dropped, jumped from
# FORWARD on the hotspot interface. A missing ip6tables is not a silent pass:
# the caller records it and the status says so.
portal_install_rules6() {
    _i6="$1"
    [ -n "${IPT6:-}" ] || return 1
    # shellcheck disable=SC2086
    $IPT6 -N "$CHAIN6" 2>/dev/null || true
    # shellcheck disable=SC2086
    $IPT6 -F "$CHAIN6" 2>/dev/null || true
    if [ -f "$CLIENTS_FILE" ]; then
        while IFS='|' read -r _m6 _l6 _f6 _la6 _s6 _c6 _e6; do
            [ -n "$_m6" ] || continue
            portal_row_active "$_s6" "${_e6:-}" || continue
            # shellcheck disable=SC2086
            $IPT6 -A "$CHAIN6" -m mac --mac-source "$_m6" -j ACCEPT 2>/dev/null || true
        done < "$CLIENTS_FILE"
    fi
    # shellcheck disable=SC2086
    $IPT6 -A "$CHAIN6" -j DROP || return 1
    # shellcheck disable=SC2086
    if ! $IPT6 -C FORWARD -i "$_i6" -j "$CHAIN6" 2>/dev/null; then
        # shellcheck disable=SC2086
        $IPT6 -I FORWARD 1 -i "$_i6" -j "$CHAIN6" || return 1
    fi
    return 0
}

portal_readback6() {
    _ri6="$1"
    # shellcheck disable=SC2086
    $IPT6 -S "$CHAIN6" 2>/dev/null | "$SCGKEG_GREP" -q -- "-j DROP" || return 1
    # shellcheck disable=SC2086
    $IPT6 -S FORWARD 2>/dev/null | "$SCGKEG_GREP" -q -- "-i $_ri6 -j $CHAIN6" || return 1
    return 0
}

portal_bundled_httpd() {
    _bh="$ROOTDIR/bin/httpd"
    [ -x "$_bh" ] || return 1
    if [ ! -f "$ROOTDIR/bin/httpd.sha256" ]; then
        portal_log "bundled bin/httpd has no bin/httpd.sha256; refusing to run it"
        return 1
    fi
    _want=$(scgkeg_trim "$("$SCGKEG_AWK" '{ print tolower($1); exit }' "$ROOTDIR/bin/httpd.sha256" 2>/dev/null)")
    _got=$(portal_sha256 "$_bh")
    if [ -z "$_want" ] || [ "$_want" != "$_got" ]; then
        portal_log "bundled bin/httpd checksum mismatch (want ${_want:-none}, got ${_got:-none}); refusing to run it"
        return 1
    fi
    printf '%s\n' "$_bh"
}

# Server resolution: override, KernelSU BusyBox httpd, verified bundled
# binary, nothing. "Nothing" is a real answer and the caller must refuse to
# arm on it.
portal_httpd_resolve() {
    if [ -n "${SCGKEG_HTTPD:-}" ]; then
        scgkeg_cmd_usable "$SCGKEG_HTTPD" && { printf '%s\n' "$SCGKEG_HTTPD"; return 0; }
        portal_log "SCGKEG_HTTPD=$SCGKEG_HTTPD is not usable"
        return 1
    fi
    if [ -x "$KSU_BUSYBOX" ] && "$KSU_BUSYBOX" --list 2>/dev/null | "$SCGKEG_GREP" -qx 'httpd'; then
        printf '%s httpd\n' "$KSU_BUSYBOX"
        return 0
    fi
    portal_bundled_httpd && return 0
    return 1
}

# The self-test fetcher. 0 = the body arrived, non-zero = it did not,
# 2 = inconclusive because nothing on this phone can fetch.
portal_fetch() {
    _url="$1"
    if [ -n "${SCGKEG_PORTAL_PROBE:-}" ]; then
        $SCGKEG_PORTAL_PROBE "$_url" >/dev/null 2>&1
        return $?
    fi
    if [ -x "$KSU_BUSYBOX" ] && "$KSU_BUSYBOX" --list 2>/dev/null | "$SCGKEG_GREP" -qx 'wget'; then
        "$KSU_BUSYBOX" wget -q -T 5 -O /dev/null "$_url" >/dev/null 2>&1
        return $?
    fi
    if command -v wget >/dev/null 2>&1; then
        wget -q -T 5 -O /dev/null "$_url" >/dev/null 2>&1
        return $?
    fi
    return 2
}

# --- the server -------------------------------------------------------------

portal_write_conf() {
    "$SCGKEG_MKDIR" -p "$SCGKEG_CONFIG_DIR" 2>/dev/null || true
    {
        printf 'H:%s\n' "$WEBROOT"
        printf 'I:index.html\n'
        # Unknown paths are the probe: /generate_204 and friends must not
        # get a bare 404 the client may read as "no internet". BusyBox
        # httpd serves the E404 target as a static file and never executes
        # it as CGI (CGI only runs under /cgi-bin/), so the target is the
        # static probe page, which meta-refreshes to the register CGI.
        # The name carries no leading slash: with one, httpd does not
        # find the file and falls back to its built-in 404 body.
        printf 'E404:probe.html\n'
    } > "$HTTPD_CONF" 2>/dev/null || return 1
    "$SCGKEG_CHMOD" 0600 "$HTTPD_CONF" 2>/dev/null || true
    return 0
}

portal_server_pid() {
    [ -f "$PID_FILE" ] || return 1
    _pid=$(scgkeg_trim "$("$SCGKEG_CAT" "$PID_FILE" 2>/dev/null)")
    case "$_pid" in
        '' | *[!0-9]*) return 1 ;;
    esac
    kill -0 "$_pid" 2>/dev/null || return 1
    printf '%s\n' "$_pid"
}

# busybox httpd parses -p as a port when the whole argument is numeric and
# as an address (on port 80) otherwise. Passing the gateway address binds the
# portal to the hotspot address only, never to the mobile-data interface.
portal_start_server() {
    _httpd="$1"
    _gw="$2"
    _pid=$(portal_server_pid) && return 0
    # shellcheck disable=SC2086 # the resolved server may be "busybox httpd"
    SCGKEG_ROOT="$ROOTDIR" SCGKEG_STATE_DIR="$SCGKEG_STATE_DIR" \
        $_httpd -f -p "$_gw" -h "$WEBROOT" -c "$HTTPD_CONF" \
        >> "$SERVER_LOG" 2>&1 &
    _new=$!
    printf '%s\n' "$_new" > "$PID_FILE" 2>/dev/null || true
    "$SCGKEG_CHMOD" 0600 "$PID_FILE" 2>/dev/null || true
    # The server is given a moment to bind before it is probed; the probe
    # itself is the authority, not this sleep.
    scgkeg_sleep 1
    kill -0 "$_new" 2>/dev/null
}

# A killed process can linger as a zombie until its new parent reaps it, and
# `kill -0` still succeeds on a zombie. Reading the state out of /proc keeps a
# teardown from claiming the server is alive when it is already gone.
portal_pid_alive() {
    case "$1" in
        '' | *[!0-9]*) return 1 ;;
    esac
    kill -0 "$1" 2>/dev/null || return 1
    if [ -r "/proc/$1/stat" ]; then
        _pal_state=$("$SCGKEG_SED" -n 's/^.*) \([A-Za-z]\).*/\1/p' "/proc/$1/stat" 2>/dev/null || true)
        [ "$_pal_state" = "Z" ] && return 1
    fi
    return 0
}

portal_stop_server() {
    _pid=$(portal_server_pid) || _pid=""
    if [ -n "$_pid" ]; then
        kill -TERM "$_pid" 2>/dev/null || true
        _waited=0
        while [ "$_waited" -lt 5 ] && portal_pid_alive "$_pid"; do
            scgkeg_sleep 1
            _waited=$((_waited + 1))
        done
        if portal_pid_alive "$_pid"; then
            kill -KILL "$_pid" 2>/dev/null || true
            _waited=0
            while [ "$_waited" -lt 5 ] && portal_pid_alive "$_pid"; do
                scgkeg_sleep 1
                _waited=$((_waited + 1))
            done
        fi
        portal_pid_alive "$_pid" && portal_log "server pid $_pid did not exit after KILL"
    fi
    "$SCGKEG_RM" -f "$PID_FILE" 2>/dev/null || true
    return 0
}

# --- rules ------------------------------------------------------------------

# Every rule this script adds, and nothing else. The interface is passed in
# so a removed or renamed interface is cleaned up by name, not guessed.
portal_install_rules() {
    _iface="$1"
    _gw="$2"
    # shellcheck disable=SC2086
    $IPT -t nat -N "$NAT_CHAIN" 2>/dev/null
    # shellcheck disable=SC2086
    $IPT -t nat -F "$NAT_CHAIN" 2>/dev/null
    # REDIRECT, not DNAT: the packet is sent to port 80 on this phone, so the
    # rule never carries an address. The gateway address is read at arm time and
    # can be stale after an interface change or simply different on another
    # phone; a rule that names it is one more thing that can be wrong, and this
    # rule does not need it. The server binds to that same address, which is the
    # address a redirected packet is rewritten to, so the packet lands on the
    # socket that is already listening.
    # PREROUTING is decided before FORWARD, so an ACCEPT in the gate never
    # saves a registered device from the redirect: without a RETURN here a
    # signed-in device's plain HTTP still lands on the portal page.
    portal_append_nat_exempts || return 1
    # shellcheck disable=SC2086
    $IPT -t nat -A "$NAT_CHAIN" -p tcp --dport 80 -j REDIRECT --to-ports 80 || return 1
    # shellcheck disable=SC2086
    if ! $IPT -t nat -C PREROUTING -i "$_iface" -j "$NAT_CHAIN" 2>/dev/null; then
        # shellcheck disable=SC2086
        $IPT -t nat -I PREROUTING 1 -i "$_iface" -j "$NAT_CHAIN" || return 1
    fi

    # shellcheck disable=SC2086
    $IPT -N "$CHAIN" 2>/dev/null
    # shellcheck disable=SC2086
    $IPT -F "$CHAIN" 2>/dev/null
    portal_append_clients || return 1
    # A page cannot be reached by name until DNS answers, and a client whose
    # resolver is not this phone is otherwise blocked from resolving anything
    # at all: it sees "no internet" and never asks for the page.
    # shellcheck disable=SC2086
    $IPT -A "$CHAIN" -p udp --dport 53 -j ACCEPT || return 1
    # shellcheck disable=SC2086
    $IPT -A "$CHAIN" -p tcp --dport 53 -j ACCEPT || return 1
    # A silent drop on 443 leaves a modern client in a long TLS timeout, which
    # is how a hotspot ends up "connected, no internet" with no sign-in prompt.
    # A reset fails the handshake at once so the client falls back to plain
    # HTTP and meets the page. Best effort: a phone without the REJECT target
    # must still arm, and 443 then stays dropped.
    # shellcheck disable=SC2086
    if ! $IPT -A "$CHAIN" -p tcp --dport 443 -j REJECT --reject-with tcp-reset 2>/dev/null; then
        portal_log "the TLS reset rule could not be installed; 443 stays dropped"
    fi
    # shellcheck disable=SC2086
    $IPT -A "$CHAIN" -j DROP || return 1
    # shellcheck disable=SC2086
    if ! $IPT -C FORWARD -i "$_iface" -j "$CHAIN" 2>/dev/null; then
        # shellcheck disable=SC2086
        $IPT -I FORWARD 1 -i "$_iface" -j "$CHAIN" || return 1
    fi
    return 0
}

# One RETURN per registered MAC, ahead of the REDIRECT. A registered device
# is exempt from the capture, not only from the DROP.
portal_append_nat_exempts() {
    [ -f "$CLIENTS_FILE" ] || return 0
    while IFS='|' read -r _nem_mac _nem_label _nem_first _nem_last _nem_state _nem_cookie _nem_expires; do
        [ -n "$_nem_mac" ] || continue
        portal_row_active "$_nem_state" "${_nem_expires:-}" || continue
        scgkeg_valid_mac "$_nem_mac" || continue
        # shellcheck disable=SC2086
        $IPT -t nat -A "$NAT_CHAIN" -m mac --mac-source "$_nem_mac" -j RETURN || return 1
    done < "$CLIENTS_FILE"
    return 0
}

# One ACCEPT per registered MAC, ahead of the DROP. MAC matching is what
# survives an address change; the alternative (an ACCEPT per source IP) is
# what every surveyed project does and it is why they log people out.
portal_append_clients() {
    [ -f "$CLIENTS_FILE" ] || return 0
    while IFS='|' read -r _mac _label _first _last _cstate _ccookie _cexpires; do
        [ -n "$_mac" ] || continue
        portal_row_active "$_cstate" "${_cexpires:-}" || continue
        scgkeg_valid_mac "$_mac" || continue
        # shellcheck disable=SC2086
        $IPT -A "$CHAIN" -m mac --mac-source "$_mac" -j ACCEPT || return 1
    done < "$CLIENTS_FILE"
    return 0
}

# portal_drop_jumps <chain> <parent> [table]
# Delete every rule in <parent> whose target is <chain>, using the rule spec
# the listing returns, so an interface this run does not know about still gets
# its jump removed.
portal_drop_jumps() {
    _dj_chain="$1"
    _dj_parent="$2"
    _dj_table="${3:-}"
    if [ -n "$_dj_table" ]; then
        # shellcheck disable=SC2086
        _dj_list=$($IPT -t "$_dj_table" -S "$_dj_parent" 2>/dev/null) || return 1
    else
        # shellcheck disable=SC2086
        _dj_list=$($IPT -S "$_dj_parent" 2>/dev/null) || return 1
    fi
    [ -n "$_dj_list" ] || return 0
    _dj_rules=$(printf '%s\n' "$_dj_list" | "$SCGKEG_GREP" -F -- "-j $_dj_chain" || true)
    [ -n "$_dj_rules" ] || return 0
    _dj_rc=0
    _dj_old_ifs=$IFS
    IFS='
'
    for _dj_rule in $_dj_rules; do
        IFS=$_dj_old_ifs
        _dj_spec=${_dj_rule#-A }
        [ -n "$_dj_spec" ] || continue
        # shellcheck disable=SC2086 # the spec is a rule, split on purpose
        if [ -n "$_dj_table" ]; then
            $IPT -t "$_dj_table" -D $_dj_spec 2>/dev/null || _dj_rc=1
        else
            $IPT -D $_dj_spec 2>/dev/null || _dj_rc=1
        fi
    done
    IFS=$_dj_old_ifs
    return "$_dj_rc"
}

# portal_rules_state answers three ways: 0 = one of our chains or jumps is
# present, 1 = verified absent, 2 = cannot tell (iptables is unavailable or a
# listing failed). Only 1 permits teardown to forget the state record.
portal_rules_state() {
    if [ -z "${IPT:-}" ]; then
        return 2
    fi
    # Full-table listings prove the binary and tables can be read. Without
    # them an empty answer is not evidence of absence.
    # shellcheck disable=SC2086
    _rs_filter=$($IPT -S 2>/dev/null) || return 2
    # shellcheck disable=SC2086
    _rs_nat=$($IPT -t nat -S 2>/dev/null) || return 2
    # shellcheck disable=SC2086
    _rs_raw=$($IPT -t raw -S 2>/dev/null) || return 2
    printf '%s\n' "$_rs_filter" | "$SCGKEG_GREP" -Eq -- "^-N ($CHAIN|$TRIAL_FWD_CHAIN)$" && return 0
    printf '%s\n' "$_rs_nat" | "$SCGKEG_GREP" -Eq -- "^-N ($NAT_CHAIN|$TRIAL_PROBE_CHAIN|$TRIAL_CTL_CHAIN)$" && return 0
    printf '%s\n' "$_rs_raw" | "$SCGKEG_GREP" -Eq -- "^-N $TRIAL_RAW_CHAIN$" && return 0
    # The test mock's full listing only names chains that have rules; a
    # targeted listing also sees a chain left empty by a partial removal.
    for _rs_chain in "$CHAIN" "$TRIAL_FWD_CHAIN"; do
        # shellcheck disable=SC2086
        $IPT -S "$_rs_chain" >/dev/null 2>&1 && return 0
    done
    for _rs_chain in "$NAT_CHAIN" "$TRIAL_PROBE_CHAIN" "$TRIAL_CTL_CHAIN"; do
        # shellcheck disable=SC2086
        $IPT -t nat -S "$_rs_chain" >/dev/null 2>&1 && return 0
    done
    # shellcheck disable=SC2086
    $IPT -t raw -S "$TRIAL_RAW_CHAIN" >/dev/null 2>&1 && return 0
    printf '%s\n' "$_rs_filter" | "$SCGKEG_GREP" -Eq -- "-j ($CHAIN|$TRIAL_FWD_CHAIN)( |$)" && return 0
    printf '%s\n' "$_rs_nat" | "$SCGKEG_GREP" -Eq -- "-j ($NAT_CHAIN|$TRIAL_PROBE_CHAIN|$TRIAL_CTL_CHAIN)( |$)" && return 0
    printf '%s\n' "$_rs_raw" | "$SCGKEG_GREP" -Eq -- "-j $TRIAL_RAW_CHAIN( |$)" && return 0
    if [ -n "${IPT6:-}" ]; then
        # shellcheck disable=SC2086
        _rs_filter6=$($IPT6 -S 2>/dev/null) || return 2
        printf '%s\n' "$_rs_filter6" | "$SCGKEG_GREP" -Eq -- "^-N $CHAIN6$" && return 0
        # shellcheck disable=SC2086
        $IPT6 -S "$CHAIN6" >/dev/null 2>&1 && return 0
        printf '%s\n' "$_rs_filter6" | "$SCGKEG_GREP" -Eq -- "-j $CHAIN6( |$)" && return 0
    elif [ -f "$V6_FILE" ] && [ "$("$SCGKEG_CAT" "$V6_FILE" 2>/dev/null)" = enforced ]; then
        # IPv6 was enforced earlier and ip6tables cannot be read now.
        return 2
    fi
    return 1
}

portal_remove_rules() {
    _iface="$1"
    _rr_rc=0
    if [ -n "${IPT:-}" ]; then
        # The jump is removed by interface, then bare: a leftover from a
        # crash may have been installed on an interface that no longer
        # exists, and a jump left behind is what makes a later `-X` fail.
        if [ -n "$_iface" ]; then
            # shellcheck disable=SC2086
            $IPT -D FORWARD -i "$_iface" -j "$CHAIN" 2>/dev/null || true
            # shellcheck disable=SC2086
            $IPT -t nat -D PREROUTING -i "$_iface" -j "$NAT_CHAIN" 2>/dev/null || true
        fi
        # shellcheck disable=SC2086
        $IPT -D FORWARD -j "$CHAIN" 2>/dev/null || true
        # shellcheck disable=SC2086
        $IPT -t nat -D PREROUTING -j "$NAT_CHAIN" 2>/dev/null || true
        # With the state record gone the interface is unknown, and a jump
        # installed with `-i <iface>` does not match a delete without it. The
        # chain then cannot be deleted (the kernel refuses while it is still
        # referenced) and the gate keeps blocking every client. So every jump
        # that names our chain is removed by its own rule spec, whatever
        # interface it was installed on.
        portal_drop_jumps "$CHAIN" FORWARD || _rr_rc=1
        portal_drop_jumps "$NAT_CHAIN" PREROUTING nat || _rr_rc=1
        # The trial's own chains are ours too: a disable or an uninstall must
        # not leave a jump nobody knows about sitting on the phone.
        portal_drop_jumps "$TRIAL_RAW_CHAIN" PREROUTING raw || _rr_rc=1
        portal_drop_jumps "$TRIAL_PROBE_CHAIN" PREROUTING nat || _rr_rc=1
        portal_drop_jumps "$TRIAL_CTL_CHAIN" PREROUTING nat || _rr_rc=1
        portal_drop_jumps "$TRIAL_FWD_CHAIN" FORWARD || _rr_rc=1
        # shellcheck disable=SC2086
        $IPT -F "$CHAIN" 2>/dev/null || true
        # shellcheck disable=SC2086
        $IPT -X "$CHAIN" 2>/dev/null || true
        # shellcheck disable=SC2086
        $IPT -t nat -F "$NAT_CHAIN" 2>/dev/null || true
        # shellcheck disable=SC2086
        $IPT -t nat -X "$NAT_CHAIN" 2>/dev/null || true
        # shellcheck disable=SC2086
        $IPT -t raw -F "$TRIAL_RAW_CHAIN" 2>/dev/null || true
        # shellcheck disable=SC2086
        $IPT -t raw -X "$TRIAL_RAW_CHAIN" 2>/dev/null || true
        # shellcheck disable=SC2086
        $IPT -t nat -F "$TRIAL_PROBE_CHAIN" 2>/dev/null || true
        # shellcheck disable=SC2086
        $IPT -t nat -X "$TRIAL_PROBE_CHAIN" 2>/dev/null || true
        # shellcheck disable=SC2086
        $IPT -t nat -F "$TRIAL_CTL_CHAIN" 2>/dev/null || true
        # shellcheck disable=SC2086
        $IPT -t nat -X "$TRIAL_CTL_CHAIN" 2>/dev/null || true
        # shellcheck disable=SC2086
        $IPT -F "$TRIAL_FWD_CHAIN" 2>/dev/null || true
        # shellcheck disable=SC2086
        $IPT -X "$TRIAL_FWD_CHAIN" 2>/dev/null || true
    fi
    IPT6=$(portal_ip6tables_resolve) || IPT6=""
    if [ -n "${IPT6:-}" ]; then
        # shellcheck disable=SC2086
        $IPT6 -D FORWARD -i "$_iface" -j "$CHAIN6" 2>/dev/null || true
        # shellcheck disable=SC2086
        $IPT6 -D FORWARD -j "$CHAIN6" 2>/dev/null || true
        portal_drop_jumps "$CHAIN6" FORWARD || _rr_rc=1
        # shellcheck disable=SC2086
        $IPT6 -F "$CHAIN6" 2>/dev/null || true
        # shellcheck disable=SC2086
        $IPT6 -X "$CHAIN6" 2>/dev/null || true
    fi
    if [ -z "${IPT:-}" ]; then
        portal_log "iptables is unavailable; cannot tell whether portal rules remain on ${_iface:-unknown}; keeping the state record for retry"
        return 1
    fi
    portal_rules_state
    _rr_state=$?
    if [ "$_rr_state" -eq 0 ]; then
        portal_log "could not remove all portal rules on ${_iface:-unknown}; keeping the state record for retry"
        return 1
    fi
    if [ "$_rr_state" -eq 2 ]; then
        portal_log "could not read iptables to tell whether portal rules remain on ${_iface:-unknown}; keeping the state record for retry"
        return 1
    fi
    if [ "$_rr_rc" -ne 0 ]; then
        portal_log "some rule deletes failed on ${_iface:-unknown}, but iptables verifies no portal rules remain"
    fi
    return 0
}

# Read-back: the portal is armed only when the kernel agrees it is. A rule
# that cannot be read back is a failure, never a success.
portal_readback() {
    _iface="$1"
    _gw="$2"
    # shellcheck disable=SC2086
    $IPT -S "$CHAIN" 2>/dev/null | "$SCGKEG_GREP" -q -- "-j DROP" || return 1
    # shellcheck disable=SC2086
    $IPT -S FORWARD 2>/dev/null | "$SCGKEG_GREP" -q -- "-i $_iface -j $CHAIN" || return 1
    # The readback asserts the redirect exists and that it names no address:
    # an address in this rule is the thing the design just removed, so a future
    # edit that puts one back fails arming instead of passing quietly.
    _rb_nat=$($IPT -t nat -S "$NAT_CHAIN" 2>/dev/null) || return 1
    printf '%s\n' "$_rb_nat" | "$SCGKEG_GREP" -q -- "-j REDIRECT --to-ports 80" || return 1
    if printf '%s\n' "$_rb_nat" | "$SCGKEG_GREP" -Eq -- '([0-9]{1,3}\.){3}[0-9]{1,3}'; then
        return 1
    fi
    # shellcheck disable=SC2086
    $IPT -t nat -S PREROUTING 2>/dev/null | "$SCGKEG_GREP" -q -- "-i $_iface -j $NAT_CHAIN" || return 1
    return 0
}

# A chain named SCGKEG_PORTAL with no state record is our own crash, not a
# foreign rule: the names are ours by construction. It is removed at boot so
# a leftover DROP cannot survive a reboot with no server behind it.
portal_sweep() {
    IPT=$(portal_iptables_resolve) || IPT=""
    _sw_iface=$(portal_state_field iface 2>/dev/null) || _sw_iface=""
    [ -n "$_sw_iface" ] || _sw_iface=$(portal_iface 2>/dev/null) || _sw_iface=""
    IPT6=$(portal_ip6tables_resolve) || IPT6=""
    portal_rules_state
    _sw_state=$?
    if [ "$_sw_state" -eq 0 ]; then
        portal_log "found leftover SCGKEG_PORTAL rules with no state record; removing them"
        portal_remove_rules "$_sw_iface" || return 1
        return 0
    fi
    if [ "$_sw_state" -eq 2 ]; then
        portal_log "cannot tell whether leftover portal rules remain with no state record; iptables is unavailable or unreadable"
        return 1
    fi
    return 1
}

# --- the operations ---------------------------------------------------------

# A script that will not parse must never be able to arm a gate: an arming that
# half-runs leaves rules installed by code nobody can read, and the phone ends
# up with a portal nobody can explain. Four files, one parse each.
portal_syntax_check() {
    for _psc_f in "$ROOTDIR/scripts/portal.sh" "$ROOTDIR/scripts/common.sh" \
        "$ROOTDIR/webroot-portal/cgi-bin/register" "$ROOTDIR/webroot-portal/cgi-bin/ping"; do
        [ -f "$_psc_f" ] || {
            portal_fail syntax "missing file: ${_psc_f#$ROOTDIR/}"
            return 1
        }
        if ! "$SCGKEG_SH" -n "$_psc_f" 2>/dev/null; then
            portal_fail syntax "${_psc_f#$ROOTDIR/} does not parse under $SCGKEG_SH"
            return 1
        fi
    done
    return 0
}

portal_arm() {
    # Only an explicit full-gate switch may install interception. A manual
    # arm (or any caller without the switch) gets the non-blocking preview
    # path, so it can never turn the gate on by accident.
    if [ "${1:-}" != preview ] && [ "${SCGKEG_PORTAL_TEST_FULL_GATE:-0}" != 1 ]; then
        set -- preview
    fi
    portal_syntax_check || return 1
    _arm_iface=$(portal_iface) || {
        portal_fail iface "no active hotspot interface ($IFACE_FILE)"
        return 1
    }
    _arm_gw=$(portal_gateway "$_arm_iface")
    [ -n "$_arm_gw" ] || {
        portal_fail gateway "no IPv4 address on $_arm_iface"
        return 1
    }
    _arm_httpd=$(portal_httpd_resolve) || {
        portal_fail server "no usable HTTP server (no busybox httpd applet, no verified bundled binary)"
        return 1
    }
    IPT=$(portal_iptables_resolve) || IPT=""
    if [ "${1:-}" != preview ] && [ -z "$IPT" ]; then
        portal_fail iptables "no iptables binary on this phone"
        return 1
    fi
    portal_write_conf || {
        portal_fail config "could not write $HTTPD_CONF"
        return 1
    }
    portal_start_server "$_arm_httpd" "$_arm_gw" || {
        portal_fail start "the server did not stay up"
        return 1
    }
    portal_fetch "http://$_arm_gw/"
    _rc=$?
    if [ "$_rc" -ne 0 ]; then
        portal_stop_server
        portal_fail selftest-index "the page did not answer on http://$_arm_gw/ (fetch rc=$_rc)"
        return 1
    fi
    portal_fetch "http://$_arm_gw/cgi-bin/ping"
    _rc=$?
    if [ "$_rc" -ne 0 ]; then
        portal_stop_server
        portal_fail selftest-cgi "CGI did not answer on http://$_arm_gw/cgi-bin/ping (fetch rc=$_rc); this build of httpd has no CGI support"
        return 1
    fi
    if [ "${1:-}" = preview ]; then
        portal_write_state preview "$_arm_iface" "$_arm_gw" 0 || { portal_stop_server; return 1; }
        portal_retry_clear
        "$SCGKEG_RM" -f "$ERROR_FILE" 2>/dev/null || true
        portal_log "preview serving the hotspot gateway; no forward or interception rules installed"
        return 0
    fi
    if ! portal_install_rules "$_arm_iface" "$_arm_gw"; then
        portal_remove_rules "$_arm_iface"
        portal_stop_server
        portal_fail rules "a rule could not be installed on $_arm_iface"
        return 1
    fi
    if ! portal_readback "$_arm_iface" "$_arm_gw"; then
        portal_remove_rules "$_arm_iface"
        portal_stop_server
        portal_fail readback "the kernel does not show the rules that were just installed"
        return 1
    fi
    IPT6=$(portal_ip6tables_resolve) || IPT6=""
    if [ -n "${IPT6:-}" ]; then
        if ! portal_install_rules6 "$_arm_iface" || ! portal_readback6 "$_arm_iface"; then
            portal_remove_rules "$_arm_iface"
            portal_stop_server
            portal_fail rules6 "the IPv6 gate could not be installed or read back on $_arm_iface"
            return 1
        fi
        printf 'enforced\n' > "$V6_FILE" 2>/dev/null || true
    else
        printf 'unavailable\n' > "$V6_FILE" 2>/dev/null || true
        portal_log "ip6tables is not available: the gate is IPv4 only and IPv6 traffic is NOT held (declared in status)"
    fi
    portal_log "port 80 on $_arm_iface is redirected to the local page (page address $_arm_gw, not in the rule)"
    portal_write_state armed "$_arm_iface" "$_arm_gw" 0
    portal_retry_clear
    printf '0\n' > "$PROBE_FILE" 2>/dev/null || true
    printf '0\n' > "$PROBE_TICKS" 2>/dev/null || true
    "$SCGKEG_RM" -f "$ERROR_FILE" 2>/dev/null || true
    portal_log "armed on $_arm_iface ($_arm_gw); $(portal_client_count) device(s) registered"
    return 0
}

portal_down() {
    IPT=$(portal_iptables_resolve) || IPT=""
    _down_iface=$(portal_state_field iface 2>/dev/null) || _down_iface=""
    [ -n "$_down_iface" ] || _down_iface=$(portal_iface) || _down_iface=""
    _down_state=$(portal_state_field state 2>/dev/null) || _down_state=""
    # The trial is cleared first, through its own path: it snapshots the rules
    # and the counters before they are removed. Doing this after remove_rules
    # wrote a snapshot of nothing, which is the one thing the next failed test
    # needs to read.
    portal_trial_clear
    # A preview installs no gate, so with no iptables to read there is nothing
    # to verify and its teardown must not hang forever on an absent binary.
    if [ -z "$IPT" ] && [ "$_down_state" = preview ]; then
        portal_log "iptables is unavailable; preview installed no rules, clearing the preview record"
    elif ! portal_remove_rules "$_down_iface"; then
        portal_log "portal_down is keeping the state record and server for retry"
        return 1
    fi
    portal_stop_server
    "$SCGKEG_RM" -f "$V6_FILE" "$RECEIPT_FILE" 2>/dev/null || true
    portal_clear_state
    return 0
}

# Record only actual CGI requests, without URLs, form values or cookies.
# The clock starts at the page hit, not at the button press. A person who has
# to read an address and type it on another device should not be racing a
# timer that started while they were still reading: every hit from the device
# the trial is armed for restarts the window.
portal_trial_touch() {
    [ -f "$TRIAL_FILE" ] || return 0
    _ptt_deadline=""
    _ptt_mac=""
    _ptt_method=""
    _ptt_reply=""
    _ptt_absolute=""
    IFS='|' read -r _ptt_deadline _ptt_mac _ptt_method _ptt_reply _ptt_absolute < "$TRIAL_FILE" || return 0
    [ "${_ptt_mac:-}" = "$1" ] || return 0
    _ptt_now=$(scgkeg_now) || return 0
    scgkeg_valid_uint "$_ptt_now" && [ "$_ptt_now" -gt 0 ] || return 0
    portal_trial_method_valid "${_ptt_method:-}" || _ptt_method=redirect
    portal_reply_valid "${_ptt_reply:-}" || _ptt_reply=$(portal_reply_style)
    # A file written before the absolute end existed has no fifth field: its
    # own deadline becomes the end, so it can be extended no further than what
    # was already promised. A trial cannot gain time by being old.
    if ! scgkeg_valid_uint "${_ptt_absolute:-}"; then
        _ptt_absolute=$_ptt_deadline
    fi
    if ! scgkeg_valid_uint "${_ptt_absolute:-}" || [ "$_ptt_now" -ge "$_ptt_absolute" ]; then
        portal_log "trial window closed at its absolute end; the page hit from $1 does not reopen it"
        return 0
    fi
    _ptt_next=$((_ptt_now + 120))
    [ "$_ptt_next" -le "$_ptt_absolute" ] || _ptt_next=$_ptt_absolute
    scgkeg_atomic_write "$TRIAL_FILE" "$_ptt_next|$1|$_ptt_method|$_ptt_reply|$_ptt_absolute" || return 0
    portal_log "trial clock restarted at the page hit from $1 (absolute end $_ptt_absolute)"
}

portal_client_receipt() {
    scgkeg_valid_ipv4 "$1" || return 1
    _pcr_gw=$(portal_state_field gw)
    [ -n "$_pcr_gw" ] && [ "$1" != "$_pcr_gw" ] || return 0
    portal_log "request reached CGI from $1"
    [ "$(portal_state_field state)" = preview ] || return 0
    # BusyBox copies the request host into the CGI environment. Record the
    # two diagnostic destinations only; do not retain arbitrary headers.
    case "$2" in
        "$_pcr_gw" | "$_pcr_gw:80")
            # A local self-probe cannot authorize interception.
            _pcr_mac=$(portal_trial_mac "$1") || return 0
            scgkeg_atomic_write "$RECEIPT_FILE" "$_pcr_mac" || return 1
            portal_log "direct gateway page reached from client $1"
            portal_trial_touch "$_pcr_mac"
            ;;
        "$TRIAL_ADDRESS" | "$TRIAL_ADDRESS:80")
            portal_log "trial destination reached CGI from client $1"
            _pcr_mac=$(portal_trial_mac "$1") || _pcr_mac=""
            [ -n "$_pcr_mac" ] && portal_trial_touch "$_pcr_mac"
            ;;
    esac
}

portal_trial_mac() {
    _ptm_if=$(portal_state_field iface)
    scgkeg_valid_iface "$_ptm_if" || return 1
    _ptm_mac=$("$SCGKEG_IP" neigh show dev "$_ptm_if" 2>/dev/null | "$SCGKEG_AWK" -v addr="$1" '
        $1 == addr && $NF != "FAILED" && $NF != "INCOMPLETE" {
            for (i = 2; i < NF; i++) if ($i == "lladdr") { print tolower($(i+1)); exit }
        }')
    scgkeg_valid_mac "$_ptm_mac" || return 1
    printf '%s\n' "$_ptm_mac"
}

# A trial that fails silently is worse than no trial: on the device the
# trial simply never armed (trial_armed=no, no rule) and nothing anywhere
# said which guard refused it, so the interception looked broken when it
# had never been switched on. Every refusal below goes through here, so
# the log and the caller both carry the exact reason and the values that
# caused it.
portal_trial_refuse() {
    portal_log "trial refused: $2"
    printf 'portal.sh: trial refused: %s\n' "$2" >&2
    return "$1"
}

# The trial affects one MAC and one documentation-only address, never a
# real site's traffic. This path never installs a FORWARD or IPv6 rule.
portal_trial() {
    _ptr_state=$(portal_state_field state) || _ptr_state="none"
    # The trial and the full portal share the nat chain, and the trial's own
    # cleanup flushes it, so a trial started while the portal is armed would
    # tear the portal down. Refuse rather than share.
    if [ "$_ptr_state" != preview ]; then
        portal_trial_refuse 1 "state is $_ptr_state, and the trial only runs in preview (it flushes the nat chain the full portal uses)"
        return 1
    fi
    if ! portal_enabled; then
        portal_trial_refuse 1 "the portal is switched off in settings; switch it on first"
        return 1
    fi
    if ! scgkeg_valid_mac "$1"; then
        portal_trial_refuse 2 "invalid MAC: $1"
        return 2
    fi
    _ptr_method="${2:-}"
    [ -n "$_ptr_method" ] || _ptr_method=$(portal_trial_method)
    if ! portal_trial_method_valid "$_ptr_method"; then
        portal_trial_refuse 2 "unknown interception method: $_ptr_method (valid: redirect dnat-gateway dnat-loopback redirect-altport redirect-all probe probe-ips all-http-redirect)"
        return 2
    fi
    _ptr_receipt=$("$SCGKEG_CAT" "$RECEIPT_FILE" 2>/dev/null)
    if [ "$_ptr_receipt" != "$1" ]; then
        portal_trial_refuse 1 "no page receipt for $1 (receipt is ${_ptr_receipt:-none}); open the register page on that device first"
        return 1
    fi
    _ptr_iface=$(portal_state_field iface)
    _ptr_gw=$(portal_state_field gw)
    if ! scgkeg_valid_iface "$_ptr_iface" || ! scgkeg_valid_ipv4 "$_ptr_gw"; then
        portal_trial_refuse 1 "the preview state has no valid interface or gateway (iface=${_ptr_iface:-none} gw=${_ptr_gw:-none})"
        return 1
    fi
    _ptr_live_iface=$(portal_iface)
    _ptr_live_gw=$(portal_gateway "$_ptr_iface")
    if [ "$_ptr_iface" != "$_ptr_live_iface" ] || [ "$_ptr_gw" != "$_ptr_live_gw" ]; then
        portal_trial_refuse 1 "the hotspot moved since the preview started (preview $_ptr_iface/$_ptr_gw, live ${_ptr_live_iface:-none}/${_ptr_live_gw:-none}); refresh the portal preview first"
        return 1
    fi
    if ! portal_probe_run; then
        portal_down
        portal_trial_refuse 1 "the portal page did not answer the probe; the preview was taken down"
        return 1
    fi
    IPT=$(portal_iptables_resolve)
    if [ -z "${IPT:-}" ]; then
        portal_trial_refuse 1 "no iptables binary could be resolved"
        return 1
    fi
    _ptr_now=$(scgkeg_now)
    if ! scgkeg_valid_uint "${_ptr_now:-}" || [ "$_ptr_now" -le 0 ]; then
        portal_trial_refuse 1 "the clock could not be read (now=${_ptr_now:-none})"
        return 1
    fi
    _ptr_reply=$(portal_reply_style)
    portal_trial_clear
    # deadline|mac|method|reply|absolute-end. The absolute end is written once,
    # at arm time, and never rewritten: it is the part a page hit cannot move.
    if ! scgkeg_atomic_write "$TRIAL_FILE" \
        "$((_ptr_now + 120))|$1|$_ptr_method|$_ptr_reply|$((_ptr_now + TRIAL_MAX_SECONDS))"; then
        portal_trial_refuse 1 "the trial file could not be written"
        return 1
    fi
    # Three counters, one run. The nat jump counts packets that reach the nat
    # PREROUTING hook and match this device and address; the raw jump counts
    # the same packets one hook earlier; the redirect rule counts what it
    # rewrote. Neither moving means the packet never entered the IP stack, raw
    # silent with nat moving means a hook or table was skipped, and both moving
    # means the path is fine and the fault is after the redirect. The probe
    # chains hold only a RETURN, so they count without changing the path.
    # The destination match is the method's scope: documentation-address
    # methods name it, redirect-all and probe match every plain-HTTP
    # destination from this one device. The target rule is the method itself.
    _ptr_dst=""
    portal_trial_method_all "$_ptr_method" || _ptr_dst="-d $TRIAL_ADDRESS"
    # shellcheck disable=SC2086
    if ! { $IPT -t raw -N "$TRIAL_RAW_CHAIN" &&
           $IPT -t raw -A "$TRIAL_RAW_CHAIN" -j RETURN &&
           $IPT -t raw -I PREROUTING 1 -i "$_ptr_iface" -m mac --mac-source "$1" $_ptr_dst -p tcp --dport 80 -j "$TRIAL_RAW_CHAIN" &&
           $IPT -t nat -N "$TRIAL_CTL_CHAIN" &&
           $IPT -t nat -A "$TRIAL_CTL_CHAIN" -j RETURN &&
           $IPT -t nat -N "$TRIAL_PROBE_CHAIN" &&
           $IPT -t nat -A "$TRIAL_PROBE_CHAIN" -j RETURN &&
           $IPT -t nat -I PREROUTING 1 -i "$_ptr_iface" -m mac --mac-source "$1" $_ptr_dst -p tcp --dport 80 -j "$TRIAL_PROBE_CHAIN" &&
           $IPT -t nat -N "$NAT_CHAIN" &&
           { [ "$_ptr_method" != "all-http-redirect" ] || portal_append_nat_exempts; } &&
           portal_trial_append_target "$_ptr_method" "$_ptr_gw" &&
           $IPT -t nat -I PREROUTING 2 -i "$_ptr_iface" -m mac --mac-source "$1" $_ptr_dst -p tcp --dport 80 -j "$NAT_CHAIN" &&
           portal_trial_install_extra "$_ptr_method" "$_ptr_iface" "$1" &&
           $IPT -t nat -I PREROUTING 1 -i "$_ptr_iface" -p tcp --dport 80 -j "$TRIAL_CTL_CHAIN"; }; then
        portal_trial_clear
        portal_trial_refuse 1 "the interception rules could not be installed (method $_ptr_method)"
        return 1
    fi
    # Installed is not the same as present. trial_armed=yes must mean the
    # redirect jump is really in the kernel, so read it back before
    # declaring success; a rule that vanished between install and check
    # is a failed trial, and it is cleared rather than left half-armed.
    # shellcheck disable=SC2086
    if ! $IPT -t nat -C PREROUTING -i "$_ptr_iface" -m mac --mac-source "$1" \
            $_ptr_dst -p tcp --dport 80 -j "$NAT_CHAIN" 2>/dev/null ||
       ! $IPT -t nat -C PREROUTING -i "$_ptr_iface" -p tcp --dport 80 -j "$TRIAL_CTL_CHAIN" 2>/dev/null ||
       ! portal_trial_target_present "$_ptr_method" "$_ptr_gw" ||
       ! portal_trial_extra_present "$_ptr_method" "$_ptr_iface" "$1"; then
        portal_trial_clear
        portal_trial_refuse 1 "the rules were installed but the $_ptr_method rule is not present; the trial was removed"
        return 1
    fi
    portal_trial_evidence "armed"
    portal_log "one-client trial activated (method $_ptr_method)"
    printf 'trial armed for %s until %s; method %s; the interception rule is present; reply %s\n' "$1" "$((_ptr_now + 120))" "$_ptr_method" "$_ptr_reply"
}

# The method's terminal rule inside the nat chain. REDIRECT names no address;
# the DNAT methods name one on purpose, so the device test can prove whether
# this ROM honours a rewritten destination that is the gateway, or loopback.
portal_trial_append_target() {
    # shellcheck disable=SC2086
    case "$1" in
        dnat-gateway) $IPT -t nat -A "$NAT_CHAIN" -p tcp --dport 80 -j DNAT --to-destination "$2:80" ;;
        dnat-loopback) $IPT -t nat -A "$NAT_CHAIN" -p tcp --dport 80 -j DNAT --to-destination 127.0.0.1:80 ;;
        redirect-altport) $IPT -t nat -A "$NAT_CHAIN" -p tcp --dport 80 -j REDIRECT --to-ports 8080 ;;
        probe-ips)
            _pta_ips=$(portal_trial_probe_ips) || return 1
            [ -n "$_pta_ips" ] || return 1
            for _pta_ip in $_pta_ips; do
                # shellcheck disable=SC2086
                $IPT -t nat -A "$NAT_CHAIN" -p tcp -d "$_pta_ip" --dport 80 -j REDIRECT --to-ports 80 || return 1
            done
            ;;
        *) $IPT -t nat -A "$NAT_CHAIN" -p tcp --dport 80 -j REDIRECT --to-ports 80 ;;
    esac
}

portal_trial_target_present() {
    # shellcheck disable=SC2086
    case "$1" in
        dnat-gateway) $IPT -t nat -C "$NAT_CHAIN" -p tcp --dport 80 -j DNAT --to-destination "$2:80" 2>/dev/null ;;
        dnat-loopback) $IPT -t nat -C "$NAT_CHAIN" -p tcp --dport 80 -j DNAT --to-destination 127.0.0.1:80 2>/dev/null ;;
        redirect-altport) $IPT -t nat -C "$NAT_CHAIN" -p tcp --dport 80 -j REDIRECT --to-ports 8080 2>/dev/null ;;
        probe-ips) $IPT -t nat -S "$NAT_CHAIN" 2>/dev/null | "$SCGKEG_GREP" -q -- "-j REDIRECT --to-ports 80" ;;
        *) $IPT -t nat -C "$NAT_CHAIN" -p tcp --dport 80 -j REDIRECT --to-ports 80 2>/dev/null ;;
    esac
}

# Android's own probe names, resolved on this phone at arm time. The list
# moves, which is exactly why probe-ips is a trial and not the product: a
# name that resolves to nothing here is skipped, and no addresses at all is
# a loud refusal, never an empty chain declared armed.
portal_trial_probe_ips() {
    if [ -n "${SCGKEG_PORTAL_PROBE_IPS:-}" ]; then
        printf '%s\n' "$SCGKEG_PORTAL_PROBE_IPS"
        return 0
    fi
    _ptp_out=""
    for _ptp_name in connectivitycheck.gstatic.com connectivitycheck.android.com www.google.com play.googleapis.com; do
        _ptp_ips=$(portal_resolve_name "$_ptp_name" 2>/dev/null)
        for _ptp_ip in $_ptp_ips; do
            scgkeg_valid_ipv4 "$_ptp_ip" && _ptp_out="$_ptp_out $_ptp_ip"
        done
    done
    [ -n "$_ptp_out" ] || return 1
    printf '%s\n' "$_ptp_out"
}

portal_resolve_name() {
    if [ -x "$KSU_BUSYBOX" ] && "$KSU_BUSYBOX" --list 2>/dev/null | "$SCGKEG_GREP" -qx 'nslookup'; then
        "$KSU_BUSYBOX" nslookup "$1" 2>/dev/null | "$SCGKEG_AWK" '/^Address[^:]*: / { print $NF }' | "$SCGKEG_SED" -n '2,$p'
        return 0
    fi
    if command -v nslookup >/dev/null 2>&1; then
        nslookup "$1" 2>/dev/null | "$SCGKEG_AWK" '/^Address: / { print $2 }'
        return 0
    fi
    return 1
}

# A second copy of the page on :8080, for the altport trial only. It is
# probed before any rule names it, and stopped by every clear, so a leftover
# listener on 8080 cannot outlive the trial that started it.
TRIAL_PID_FILE="$SCGKEG_RUN_DIR/portal.trial.pid"
portal_trial_altport_start() {
    _pts_httpd=$(portal_httpd_resolve) || return 1
    portal_write_conf || return 1
    # shellcheck disable=SC2086
    SCGKEG_ROOT="$ROOTDIR" SCGKEG_STATE_DIR="$SCGKEG_STATE_DIR" \
        $_pts_httpd -f -p "$1:8080" -h "$WEBROOT" -c "$HTTPD_CONF" \
        >> "$SERVER_LOG" 2>&1 &
    _pts_pid=$!
    printf '%s\n' "$_pts_pid" > "$TRIAL_PID_FILE" 2>/dev/null || true
    scgkeg_sleep 1
    kill -0 "$_pts_pid" 2>/dev/null || return 1
    portal_fetch "http://$1:8080/cgi-bin/ping"
}

portal_trial_altport_stop() {
    [ -f "$TRIAL_PID_FILE" ] || return 0
    _pts_pid=$(scgkeg_trim "$("$SCGKEG_CAT" "$TRIAL_PID_FILE" 2>/dev/null)")
    case "${_pts_pid:-}" in
        '' | *[!0-9]*) ;;
        *) kill "$_pts_pid" 2>/dev/null || true ;;
    esac
    "$SCGKEG_RM" -f "$TRIAL_PID_FILE" 2>/dev/null || true
}

# What a method adds beyond the nat chain. probe and probe-ips reset :443
# for this one device so the client falls back to plain HTTP and meets the
# page; it is a reset, not a drop, and it touches no other device and no
# other port. redirect-altport needs its second server proven first.
portal_trial_install_extra() {
    case "$1" in
        redirect-altport)
            portal_trial_altport_start "$(portal_state_field gw)"
            ;;
        all-http-redirect)
            # The companions, in our own chains, for this one device: DNS
            # counted at the raw hook and allowed through FORWARD (honest
            # resolution is what lets the client send the HTTP probe at
            # all), :443 reset so the probes agree. Nothing is dropped:
            # every other packet RETURNs to the system's own rules.
            # shellcheck disable=SC2086
            $IPT -t raw -I PREROUTING 1 -i "$2" -m mac --mac-source "$3" -p udp --dport 53 -j "$TRIAL_RAW_CHAIN" &&
            $IPT -t raw -I PREROUTING 1 -i "$2" -m mac --mac-source "$3" -p tcp --dport 53 -j "$TRIAL_RAW_CHAIN" &&
            $IPT -N "$TRIAL_FWD_CHAIN" &&
            $IPT -A "$TRIAL_FWD_CHAIN" -p udp --dport 53 -j ACCEPT &&
            $IPT -A "$TRIAL_FWD_CHAIN" -p tcp --dport 53 -j ACCEPT &&
            $IPT -A "$TRIAL_FWD_CHAIN" -p tcp --dport 443 -j REJECT --reject-with tcp-reset &&
            $IPT -A "$TRIAL_FWD_CHAIN" -j RETURN &&
            $IPT -I FORWARD 1 -i "$2" -m mac --mac-source "$3" -j "$TRIAL_FWD_CHAIN"
            ;;
        probe | probe-ips)
            # shellcheck disable=SC2086
            $IPT -N "$TRIAL_FWD_CHAIN" &&
            $IPT -A "$TRIAL_FWD_CHAIN" -p tcp --dport 443 -j REJECT --reject-with tcp-reset &&
            $IPT -I FORWARD 1 -i "$2" -m mac --mac-source "$3" -j "$TRIAL_FWD_CHAIN"
            ;;
        *) return 0 ;;
    esac
}

# Read-back for what a method adds beyond the nat chain. A trial is not
# reported armed if its method-specific companion rules are missing.
portal_trial_extra_present() {
    _pte_method="$1"
    _pte_iface="$2"
    _pte_mac="$3"
    # shellcheck disable=SC2086
    case "$_pte_method" in
        redirect-altport)
            [ -f "$TRIAL_PID_FILE" ] || return 1
            _pte_pid=$(scgkeg_trim "$("$SCGKEG_CAT" "$TRIAL_PID_FILE" 2>/dev/null)")
            case "$_pte_pid" in '' | *[!0-9]*) return 1 ;; esac
            kill -0 "$_pte_pid" 2>/dev/null
            ;;
        probe | probe-ips)
            $IPT -C FORWARD -i "$_pte_iface" -m mac --mac-source "$_pte_mac" -j "$TRIAL_FWD_CHAIN" 2>/dev/null &&
            $IPT -C "$TRIAL_FWD_CHAIN" -p tcp --dport 443 -j REJECT --reject-with tcp-reset 2>/dev/null
            ;;
        all-http-redirect)
            $IPT -t raw -C PREROUTING -i "$_pte_iface" -m mac --mac-source "$_pte_mac" -p udp --dport 53 -j "$TRIAL_RAW_CHAIN" 2>/dev/null &&
            $IPT -t raw -C PREROUTING -i "$_pte_iface" -m mac --mac-source "$_pte_mac" -p tcp --dport 53 -j "$TRIAL_RAW_CHAIN" 2>/dev/null &&
            $IPT -C FORWARD -i "$_pte_iface" -m mac --mac-source "$_pte_mac" -j "$TRIAL_FWD_CHAIN" 2>/dev/null &&
            $IPT -C "$TRIAL_FWD_CHAIN" -p udp --dport 53 -j ACCEPT 2>/dev/null &&
            $IPT -C "$TRIAL_FWD_CHAIN" -p tcp --dport 53 -j ACCEPT 2>/dev/null &&
            $IPT -C "$TRIAL_FWD_CHAIN" -p tcp --dport 443 -j REJECT --reject-with tcp-reset 2>/dev/null &&
            $IPT -C "$TRIAL_FWD_CHAIN" -j RETURN 2>/dev/null
            ;;
        *) return 0 ;;
    esac
}

# The absolute end written at arm time, or nothing when the record has none.
portal_trial_absolute() {
    [ -f "$TRIAL_FILE" ] || return 0
    _pta_deadline=""
    _pta_mac=""
    _pta_method=""
    _pta_reply=""
    _pta_absolute=""
    IFS='|' read -r _pta_deadline _pta_mac _pta_method _pta_reply _pta_absolute < "$TRIAL_FILE" || return 0
    if scgkeg_valid_uint "${_pta_absolute:-}"; then
        printf '%s\n' "$_pta_absolute"
    elif scgkeg_valid_uint "${_pta_deadline:-}"; then
        printf '%s\n' "$_pta_deadline"
    fi
}

# Expiry must not depend on the supervisor coming back. Every entry point that
# can be reached from the page - a probe, a registration, a status read - takes
# an expired trial down before it answers, so the rules cannot outlive their
# window just because the tick is not running.
portal_trial_expire_if_due() {
    [ -f "$TRIAL_FILE" ] || return 0
    _pte_deadline=""
    _pte_mac=""
    _pte_method=""
    _pte_reply=""
    _pte_absolute=""
    IFS='|' read -r _pte_deadline _pte_mac _pte_method _pte_reply _pte_absolute < "$TRIAL_FILE" || return 0
    _pte_now=$(scgkeg_now) || return 0
    scgkeg_valid_uint "${_pte_now:-}" && [ "$_pte_now" -gt 0 ] || return 0
    if ! scgkeg_valid_uint "${_pte_deadline:-}" || [ "$_pte_now" -ge "$_pte_deadline" ]; then
        IPT=$(portal_iptables_resolve 2>/dev/null) || IPT=""
        portal_trial_clear
        portal_log "trial window ended; its rules were removed outside the supervisor tick"
    fi
}

portal_trial_clear() {
    # Snapshot before anything is removed: after this runs there is no rule, no
    # counter and no deadline left to read.
    if [ -f "$TRIAL_FILE" ]; then
        portal_trial_evidence "cleared"
    fi
    if [ -n "${IPT:-}" ]; then
        portal_drop_jumps "$TRIAL_RAW_CHAIN" PREROUTING raw
        portal_drop_jumps "$TRIAL_PROBE_CHAIN" PREROUTING nat
        portal_drop_jumps "$TRIAL_CTL_CHAIN" PREROUTING nat
        portal_drop_jumps "$TRIAL_FWD_CHAIN" FORWARD
        # shellcheck disable=SC2086
        { $IPT -t raw -F "$TRIAL_RAW_CHAIN" 2>/dev/null
          $IPT -t raw -X "$TRIAL_RAW_CHAIN" 2>/dev/null
          $IPT -t nat -F "$TRIAL_PROBE_CHAIN" 2>/dev/null
          $IPT -t nat -X "$TRIAL_PROBE_CHAIN" 2>/dev/null
          $IPT -t nat -F "$TRIAL_CTL_CHAIN" 2>/dev/null
          $IPT -t nat -X "$TRIAL_CTL_CHAIN" 2>/dev/null
          $IPT -F "$TRIAL_FWD_CHAIN" 2>/dev/null
          $IPT -X "$TRIAL_FWD_CHAIN" 2>/dev/null; } || true
        portal_drop_jumps "$NAT_CHAIN" PREROUTING nat
        # shellcheck disable=SC2086
        $IPT -t nat -F "$NAT_CHAIN" 2>/dev/null || true
        # shellcheck disable=SC2086
        $IPT -t nat -X "$NAT_CHAIN" 2>/dev/null || true
    fi
    portal_trial_altport_stop
    "$SCGKEG_RM" -f "$TRIAL_FILE" 2>/dev/null || true
}

# --- the trial's own evidence -----------------------------------------------
# A failed trial has three causes that look identical from the client: it was
# never armed against this device, it was armed and the deadline passed before
# the client opened the address, or it was armed and the packet never matched
# the rule. This prints what tells them apart. Read only: it installs nothing
# and removes nothing.
portal_trial_log_count() {
    _rtl_n=0
    if [ -f "$SCGKEG_LOG_FILE" ]; then
        _rtl_n=$("$SCGKEG_GREP" -c -F "$1" "$SCGKEG_LOG_FILE" 2>/dev/null)
        [ -n "$_rtl_n" ] || _rtl_n=0
    fi
    printf '%s\n' "$_rtl_n"
}

# Packet and byte counters for every rule in one chain that matches a literal
# string. iptables prints a chain heading before its rules, so parse numeric
# rule rows and sum them instead of trusting the first line of `-L` output.
portal_rule_counters() {
    _prc_table="$1"
    _prc_chain="$2"
    _prc_match="${3:-}"
    [ -n "${IPT:-}" ] || { printf 'unavailable\n'; return 0; }
    # shellcheck disable=SC2086
    $IPT -t "$_prc_table" -L "$_prc_chain" -v -n -x 2>/dev/null | "$SCGKEG_AWK" -v needle="$_prc_match" '
        NF >= 3 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && (needle == "" || index($0, needle) > 0) {
            packets += $1; bytes += $2; found = 1
        }
        END { if (found) print packets " " bytes; else print "unavailable" }
    '
}

# Written on arming and again before anything is cleared. The rule, its
# counters and the neighbour entry are gone within a minute of the window
# closing, so without this the next failure is unreadable.
# Sum of packet/byte counters over every rule in a chain matching a string
# (the DNS companion is two rules, udp and tcp; one number is the evidence).
portal_rule_counters_sum() {
    [ -n "${IPT:-}" ] || { printf 'unavailable\n'; return 0; }
    # shellcheck disable=SC2086
    $IPT -t "$1" -L "$2" -v -n -x 2>/dev/null | "$SCGKEG_AWK" -v needle="$3" '
        NF >= 3 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && index($0, needle) > 0 { p += $1; b += $2; found = 1 }
        END { if (found) print p " " b; else print "unavailable" }
    '
}

portal_trial_evidence() {
    _tev_phase="$1"
    _tev_iface=$(portal_state_field iface) || _tev_iface=""
    _tev_gw=$(portal_state_field gw) || _tev_gw=""
    _tev_deadline=""
    _tev_mac=""
    _tev_method=""
    if [ -f "$TRIAL_FILE" ]; then
        IFS='|' read -r _tev_deadline _tev_mac _tev_method _tev_reply < "$TRIAL_FILE" || true
    fi
    portal_trial_method_valid "${_tev_method:-}" || _tev_method=redirect
    _tev_receipt=$("$SCGKEG_CAT" "$RECEIPT_FILE" 2>/dev/null)
    _tev_now=$(scgkeg_now) || _tev_now=0
    _tev_neigh="unknown"
    if [ -n "${_tev_mac:-}" ] && [ -n "${SCGKEG_IP:-}" ]; then
        _tev_n=$("$SCGKEG_IP" neigh show 2>/dev/null | "$SCGKEG_GREP" -i -F "$_tev_mac" | "$SCGKEG_SED" -n '1p')
        [ -n "$_tev_n" ] && _tev_neigh="$_tev_n"
    fi
    _tev_tmp="$TRIAL_EVIDENCE.new"
    {
        printf 'phase=%s\n' "$_tev_phase"
        printf 'when=%s\n' "$_tev_now"
        printf 'iface=%s\n' "${_tev_iface:-none}"
        printf 'gateway=%s\n' "${_tev_gw:-none}"
        printf 'trial_address=%s\n' "$TRIAL_ADDRESS"
        printf 'trial_mac=%s\n' "${_tev_mac:-none}"
        printf 'trial_method=%s\n' "$_tev_method"
        printf 'trial_reply=%s\n' "${_tev_reply:-200}"
        printf 'receipt_mac=%s\n' "${_tev_receipt:-none}"
        printf 'deadline=%s\n' "${_tev_deadline:-0}"
        printf 'neighbour=%s\n' "$_tev_neigh"
        for _tev_pair in "raw:PREROUTING" "nat:PREROUTING" "nat:$TRIAL_CTL_CHAIN" "nat:$NAT_CHAIN" "filter:FORWARD" "filter:$TRIAL_FWD_CHAIN"; do
            _tev_table=${_tev_pair%%:*}
            _tev_chain=${_tev_pair#*:}
            printf '\n--- iptables -t %s -S %s\n' "$_tev_table" "$_tev_chain"
            if [ -n "${IPT:-}" ]; then
                # shellcheck disable=SC2086
                $IPT -t "$_tev_table" -S "$_tev_chain" 2>&1 | "$SCGKEG_SED" -n '1,40p'
                printf '%s\n' "--- iptables -t $_tev_table -L $_tev_chain -vnx"
                # shellcheck disable=SC2086
                $IPT -t "$_tev_table" -L "$_tev_chain" -v -n -x 2>&1 | "$SCGKEG_SED" -n '1,40p'
            else
                printf 'iptables unavailable\n'
            fi
        done
    } > "$_tev_tmp" 2>/dev/null && mv "$_tev_tmp" "$TRIAL_EVIDENCE" 2>/dev/null
    [ -f "$TRIAL_EVIDENCE" ] || portal_log "could not write the trial evidence snapshot"
}

portal_trial_evidence_show() {
    if [ -f "$TRIAL_EVIDENCE" ]; then
        "$SCGKEG_CAT" "$TRIAL_EVIDENCE"
    else
        printf 'no trial evidence recorded\n'
    fi
}

portal_trial_inspect() {
    PORTAL_TRIAL_ARMED=no
    PORTAL_TRIAL_CONTROL=absent
    PORTAL_TRIAL_NAT=absent
    PORTAL_TRIAL_TARGET=absent
    PORTAL_TRIAL_RULE=absent
    PORTAL_TRIAL_MAC=none
    PORTAL_TRIAL_METHOD=none
    PORTAL_TRIAL_REPLY=none
    PORTAL_TRIAL_DEADLINE=0
    PORTAL_TRIAL_SECONDS=none
    PORTAL_TRIAL_MAC_MATCHES=none
    IPT=$(portal_iptables_resolve) || IPT=""
    _pti_iface=$(portal_state_field iface 2>/dev/null) || _pti_iface=""
    _pti_gw=$(portal_state_field gw 2>/dev/null) || _pti_gw=""

    [ -f "$TRIAL_FILE" ] || {
        if [ -z "$IPT" ]; then
            PORTAL_TRIAL_CONTROL=unknown
            PORTAL_TRIAL_NAT=unknown
            PORTAL_TRIAL_TARGET=unknown
            PORTAL_TRIAL_RULE=unknown
        else PORTAL_TRIAL_CONTROL=unknown PORTAL_TRIAL_NAT=unknown PORTAL_TRIAL_TARGET=unknown PORTAL_TRIAL_RULE=unknown
        fi
        return 0
    }

    _pti_deadline=""
    _pti_mac=""
    _pti_method=""
    _pti_reply=""
    IFS='|' read -r _pti_deadline _pti_mac _pti_method _pti_reply < "$TRIAL_FILE" || true
    PORTAL_TRIAL_MAC=${_pti_mac:-none}
    PORTAL_TRIAL_DEADLINE=${_pti_deadline:-0}
    PORTAL_TRIAL_REPLY=200
    portal_trial_method_valid "${_pti_method:-}" && PORTAL_TRIAL_METHOD="$_pti_method"
    portal_reply_valid "${_pti_reply:-}" && PORTAL_TRIAL_REPLY="$_pti_reply"
    if [ -n "${_pti_mac:-}" ] && [ "$_pti_mac" = "$("$SCGKEG_CAT" "$RECEIPT_FILE" 2>/dev/null)" ]; then
        PORTAL_TRIAL_MAC_MATCHES=yes
    elif [ -n "${_pti_mac:-}" ]; then
        PORTAL_TRIAL_MAC_MATCHES=no
    fi

    _pti_now=$(scgkeg_now) || _pti_now=0
    _pti_time_valid=no
    if scgkeg_valid_uint "${_pti_deadline:-}" && scgkeg_valid_uint "${_pti_now:-}" && [ "$_pti_now" -gt 0 ]; then
        _pti_time_valid=yes
        if [ "$_pti_now" -lt "$_pti_deadline" ]; then
            PORTAL_TRIAL_SECONDS=$((_pti_deadline - _pti_now))
        else
            PORTAL_TRIAL_SECONDS=0
        fi
    else
        PORTAL_TRIAL_SECONDS=unknown
    fi

    if [ -z "$IPT" ]; then
        PORTAL_TRIAL_CONTROL=unknown
        PORTAL_TRIAL_NAT=unknown
        PORTAL_TRIAL_TARGET=unknown
        PORTAL_TRIAL_RULE=unknown
        return 0
    fi
    if ! scgkeg_valid_mac "${_pti_mac:-}" || ! portal_trial_method_valid "${_pti_method:-}" ||
       ! scgkeg_valid_iface "${_pti_iface:-}" || ! scgkeg_valid_ipv4 "${_pti_gw:-}"; then
        return 0
    fi

    _pti_dst="-d $TRIAL_ADDRESS"
    portal_trial_method_all "$_pti_method" && _pti_dst=""
    # shellcheck disable=SC2086
    if $IPT -t nat -C PREROUTING -i "$_pti_iface" -p tcp --dport 80 -j "$TRIAL_CTL_CHAIN" 2>/dev/null; then
        PORTAL_TRIAL_CONTROL=present
    fi
    # shellcheck disable=SC2086
    if $IPT -t nat -C PREROUTING -i "$_pti_iface" -m mac --mac-source "$_pti_mac" \
        $_pti_dst -p tcp --dport 80 -j "$NAT_CHAIN" 2>/dev/null; then
        PORTAL_TRIAL_NAT=present
    fi
    portal_trial_target_present "$_pti_method" "$_pti_gw" && PORTAL_TRIAL_TARGET=present
    if [ "$PORTAL_TRIAL_CONTROL" = present ] && [ "$PORTAL_TRIAL_NAT" = present ] &&
       [ "$PORTAL_TRIAL_TARGET" = present ] &&
       portal_trial_extra_present "$_pti_method" "$_pti_iface" "$_pti_mac"; then
        PORTAL_TRIAL_RULE=present
        if [ "$_pti_time_valid" = yes ] && [ "$_pti_now" -lt "$_pti_deadline" ]; then
            PORTAL_TRIAL_ARMED=yes
        fi
    fi
}

portal_trial_report() {
    _rtr_state=$(portal_state_field state) || _rtr_state="none"
    _rtr_iface=$(portal_state_field iface) || _rtr_iface=""
    _rtr_gw=$(portal_state_field gw) || _rtr_gw=""
    _rtr_receipt=$("$SCGKEG_CAT" "$RECEIPT_FILE" 2>/dev/null)
    portal_trial_inspect
    printf 'state=%s\n' "$_rtr_state"
    printf 'iface=%s\n' "${_rtr_iface:-none}"
    printf 'gateway=%s\n' "${_rtr_gw:-none}"
    printf 'receipt_mac=%s\n' "${_rtr_receipt:-none}"
    printf 'trial_address=%s\n' "$TRIAL_ADDRESS"
    printf 'selected_method=%s\n' "$(portal_trial_method)"
    printf 'trial_armed=%s\n' "$PORTAL_TRIAL_ARMED"
    printf 'trial_method=%s\n' "$PORTAL_TRIAL_METHOD"
    printf 'trial_reply=%s\n' "$PORTAL_TRIAL_REPLY"
    printf 'trial_device_registered=%s\n' "$(portal_whoami_state "$PORTAL_TRIAL_MAC")"
    printf 'trial_mac=%s\n' "$PORTAL_TRIAL_MAC"
    printf 'trial_deadline=%s\n' "$PORTAL_TRIAL_DEADLINE"
    # The absolute end and the scope of the control counter are part of the
    # evidence: a reader has to be able to tell that the window cannot be
    # renewed forever, and that the control counts the whole interface.
    _rtr_absolute=$(portal_trial_absolute)
    printf 'trial_absolute_deadline=%s\n' "${_rtr_absolute:-none}"
    printf 'trial_seconds_left=%s\n' "$PORTAL_TRIAL_SECONDS"
    printf 'trial_mac_matches_receipt=%s\n' "$PORTAL_TRIAL_MAC_MATCHES"
    if [ -z "$IPT" ]; then
        printf 'iptables=none\n'
        printf 'trial_rule=unknown\n'
        printf 'trial_control_rule=unknown\n'
        printf 'trial_nat_rule=unknown\n'
        printf 'trial_target_rule=unknown\n'
        printf 'trial_counters=unavailable\n'
    else
        printf 'iptables=present\n'
        printf 'trial_rule=%s\n' "$PORTAL_TRIAL_RULE"
        printf 'trial_control_rule=%s\n' "$PORTAL_TRIAL_CONTROL"
        printf 'trial_nat_rule=%s\n' "$PORTAL_TRIAL_NAT"
        printf 'trial_target_rule=%s\n' "$PORTAL_TRIAL_TARGET"
        _rtr_raw_match="$TRIAL_ADDRESS"
        _rtr_nat_match="$TRIAL_ADDRESS"
        if portal_trial_method_all "$PORTAL_TRIAL_METHOD"; then
            _rtr_raw_match="$TRIAL_RAW_CHAIN"
            _rtr_nat_match="$NAT_CHAIN"
        fi
        _rtr_target_match=REDIRECT
        case "$PORTAL_TRIAL_METHOD" in dnat-gateway | dnat-loopback) _rtr_target_match=DNAT ;; esac
        printf 'trial_raw=%s\n' "$(portal_rule_counters raw PREROUTING "$_rtr_raw_match")"
        printf 'trial_nat=%s\n' "$(portal_rule_counters nat PREROUTING "$_rtr_nat_match")"
        printf 'trial_redirect=%s\n' "$(portal_rule_counters nat "$NAT_CHAIN" "$_rtr_target_match")"
        printf 'trial_control=%s\n' "$(portal_rule_counters nat PREROUTING "$TRIAL_CTL_CHAIN")"
        printf 'trial_control_scope=interface-wide plain-HTTP from the hotspot interface, every device, counts only\n'
        printf 'trial_dns=%s\n' "$(portal_rule_counters_sum filter "$TRIAL_FWD_CHAIN" 'dpt:53')"
        printf 'trial_https=%s\n' "$(portal_rule_counters filter "$TRIAL_FWD_CHAIN" 'dpt:443')"
    fi
    printf 'gateway_page_hits=%s\n' "$(portal_trial_log_count 'direct gateway page reached from client')"
    printf 'trial_destination_hits=%s\n' "$(portal_trial_log_count 'trial destination reached CGI from client')"
    if [ -f "$TRIAL_EVIDENCE" ]; then
        printf 'trial_evidence=%s\n' "$TRIAL_EVIDENCE"
    else
        printf 'trial_evidence=none\n'
    fi
}

portal_preview_tick() {
    _ppt_iface=$(portal_state_field iface)
    _ppt_gw=$(portal_state_field gw)
    if [ "$(portal_iface)" != "$_ppt_iface" ] ||
       [ "$(portal_gateway "$_ppt_iface")" != "$_ppt_gw" ] || ! portal_probe_run; then
        portal_log "preview path changed or stopped answering; removing the trial"
        portal_down
        return 1
    fi
    if [ -f "$TRIAL_FILE" ]; then
        IFS='|' read -r _ppt_deadline _ppt_mac _ppt_method _ppt_reply < "$TRIAL_FILE" || _ppt_deadline=0
        _ppt_now=$(scgkeg_now) || _ppt_now=0
        if ! scgkeg_valid_uint "$_ppt_deadline" || ! scgkeg_valid_uint "$_ppt_now" ||
           [ "$_ppt_now" -le 0 ] || [ "$_ppt_now" -ge "$_ppt_deadline" ]; then
            portal_trial_clear
        fi
    fi
}

portal_append_row() {
    _f="$1"
    _row="$2"
    printf '%s\n' "$_row" >> "$_f" 2>/dev/null || return 1
    "$SCGKEG_CHMOD" 0600 "$_f" 2>/dev/null || true
    return 0
}

portal_client_count() {
    [ -f "$CLIENTS_FILE" ] || { printf '0\n'; return 0; }
    "$SCGKEG_AWK" -F'|' -v now="$(scgkeg_now)" '$5 == "active" && ($7 == "" || $7 == 0 || $7 > now) { n++ } END { print n + 0 }' "$CLIENTS_FILE" 2>/dev/null
}

# One line, pipe-separated: state|name|expires|cookie_match. State is
# registered, expired or unregistered. The cookie is re-read on every visit
# and reported, never trusted as identity on its own: the MAC is the key,
# the cookie is the device's own id bound to that registration.
portal_whoami() {
    _pw_mac=$(printf '%s' "${1:-}" | "$SCGKEG_TR" 'A-Z' 'a-z')
    scgkeg_valid_mac "$_pw_mac" || { printf 'unregistered||0|no\n'; return 0; }
    [ -f "$CLIENTS_FILE" ] || { printf 'unregistered||0|no\n'; return 0; }
    "$SCGKEG_AWK" -F'|' -v m="$_pw_mac" -v c="${2:-}" -v now="$(scgkeg_now)" '
        $1 == m {
            state = "unregistered"
            if ($5 == "active") state = ($7 == "" || $7 == 0 || $7 > now) ? "registered" : "expired"
            match_cookie = (c != "" && $6 != "" && c == $6) ? "yes" : "no"
            print state "|" $2 "|" ($7 == "" ? 0 : $7) "|" match_cookie
            found = 1
            exit
        }
        END { if (!found) print "unregistered||0|no" }' "$CLIENTS_FILE" 2>/dev/null
}

portal_whoami_state() {
    _pws=$(portal_whoami "${1:-}" "")
    printf '%s\n' "${_pws%%|*}"
}

portal_register() {
    _r_mac=$(printf '%s' "${1:-}" | "$SCGKEG_TR" 'A-Z' 'a-z')
    scgkeg_valid_mac "$_r_mac" || { printf 'portal.sh: invalid MAC: %s\n' "${1:-}" >&2; return 2; }
    _r_label=$(portal_sanitize_name "${2:-}")
    _r_cookie=${3:-}
    portal_valid_cookie "$_r_cookie" || _r_cookie=""
    "$SCGKEG_MKDIR" -p "$PORTAL_DIR" 2>/dev/null || true
    "$SCGKEG_CHMOD" 0700 "$PORTAL_DIR" 2>/dev/null || true
    _now=$(scgkeg_now)
    _r_expires=$((_now + $(portal_registration_days) * 86400))
    if [ -f "$CLIENTS_FILE" ] && "$SCGKEG_AWK" -F'|' -v m="$_r_mac" '$1 == m { found = 1 } END { exit !found }' "$CLIENTS_FILE"; then
        # Keep the stored cookie when the caller presents none or the same
        # one; a fresh valid cookie replaces it (the device cleared its
        # storage and registered again). The printed cookie is the one now
        # bound, so the page can set exactly that value.
        _r_stored=$("$SCGKEG_AWK" -F'|' -v m="$_r_mac" '$1 == m { print $6; exit }' "$CLIENTS_FILE" 2>/dev/null)
        [ -n "$_r_cookie" ] || _r_cookie=$_r_stored
        portal_valid_cookie "$_r_cookie" || _r_cookie=$(portal_new_cookie)
        _rows=$("$SCGKEG_AWK" -F'|' -v m="$_r_mac" -v t="$_now" -v l="$_r_label" -v c="$_r_cookie" -v e="$_r_expires" '
            BEGIN { OFS = "|" }
            $1 == m { $2 = (l != "" ? l : $2); $4 = t; $5 = "active"; $6 = c; $7 = e; print; next }
            { print }' "$CLIENTS_FILE" 2>/dev/null)
        scgkeg_atomic_write "$CLIENTS_FILE" "$_rows" || return 1
    else
        [ -n "$_r_cookie" ] || _r_cookie=$(portal_new_cookie)
        portal_append_row "$CLIENTS_FILE" "$_r_mac|$_r_label|$_now|$_now|active|$_r_cookie|$_r_expires" || return 1
    fi
    # The rule goes in ahead of the DROP, which is the last rule in the chain.
    if portal_armed; then
        IPT=$(portal_iptables_resolve) || IPT=""
        _ri=$(portal_state_field iface 2>/dev/null)
        # shellcheck disable=SC2086
        if ! $IPT -C "$CHAIN" -m mac --mac-source "$_r_mac" -j ACCEPT 2>/dev/null; then
            # The DROP is the last rule in the chain, so the new ACCEPT goes in
            # at the DROP's position: a rule appended after it would never be
            # reached, and the device would be registered and still blocked.
            # shellcheck disable=SC2086
            _pos=$($IPT -S "$CHAIN" 2>/dev/null | "$SCGKEG_GREP" -c -- "-A $CHAIN")
            case "$_pos" in '' | *[!0-9]* | 0) _pos=1 ;; esac
            # shellcheck disable=SC2086
            $IPT -I "$CHAIN" "$_pos" -m mac --mac-source "$_r_mac" -j ACCEPT || return 1
        fi
        # shellcheck disable=SC2086
        $IPT -S "$CHAIN" 2>/dev/null | "$SCGKEG_GREP" -q -- "--mac-source $_r_mac" || return 1
        # The exemption from the redirect goes in ahead of it, so the device
        # that has just signed in can browse plain HTTP like any other client.
        # shellcheck disable=SC2086
        if ! $IPT -t nat -C "$NAT_CHAIN" -m mac --mac-source "$_r_mac" -j RETURN 2>/dev/null; then
            # shellcheck disable=SC2086
            _rpos=$($IPT -t nat -S "$NAT_CHAIN" 2>/dev/null | "$SCGKEG_GREP" -c -- "-A $NAT_CHAIN")
            case "$_rpos" in '' | *[!0-9]* | 0) _rpos=1 ;; esac
            # shellcheck disable=SC2086
            $IPT -t nat -I "$NAT_CHAIN" "$_rpos" -m mac --mac-source "$_r_mac" -j RETURN || return 1
        fi
        # The same device has to be let out on IPv6, or it registers and then
        # finds half its traffic blocked. Absent ip6tables is recorded, not
        # assumed away.
        IPT6=$(portal_ip6tables_resolve) || IPT6=""
        if [ -n "${IPT6:-}" ]; then
            # shellcheck disable=SC2086
            if ! $IPT6 -C "$CHAIN6" -m mac --mac-source "$_r_mac" -j ACCEPT 2>/dev/null; then
                # shellcheck disable=SC2086
                _pos6=$($IPT6 -S "$CHAIN6" 2>/dev/null | "$SCGKEG_GREP" -c -- "-A $CHAIN6")
                case "$_pos6" in '' | *[!0-9]* | 0) _pos6=1 ;; esac
                # shellcheck disable=SC2086
                $IPT6 -I "$CHAIN6" "$_pos6" -m mac --mac-source "$_r_mac" -j ACCEPT || return 1
            fi
        fi
        portal_log "registered $_r_mac on $_ri"
    else
        portal_log "recorded $_r_mac; the gate is not armed, it applies on the next arm"
    fi
    printf '%s\n' "$_r_cookie"
    return 0
}

# Delete is not revoke: the row goes entirely, so the next visit is a first
# registration again. That is the retest path GEKA asked for in the WebUI.
portal_delete() {
    _d_mac=$(printf '%s' "${1:-}" | "$SCGKEG_TR" 'A-Z' 'a-z')
    scgkeg_valid_mac "$_d_mac" || { printf 'portal.sh: invalid MAC: %s\n' "${1:-}" >&2; return 2; }
    if [ -f "$CLIENTS_FILE" ]; then
        _rows=$("$SCGKEG_AWK" -F'|' -v m="$_d_mac" '$1 != m' "$CLIENTS_FILE" 2>/dev/null)
        scgkeg_atomic_write "$CLIENTS_FILE" "$_rows" || return 1
    fi
    if portal_armed; then
        IPT=$(portal_iptables_resolve) || IPT=""
        if [ -n "${IPT:-}" ]; then
            # shellcheck disable=SC2086
            $IPT -D "$CHAIN" -m mac --mac-source "$_d_mac" -j ACCEPT 2>/dev/null || true
            # shellcheck disable=SC2086
            $IPT -t nat -D "$NAT_CHAIN" -m mac --mac-source "$_d_mac" -j RETURN 2>/dev/null || true
        fi
        IPT6=$(portal_ip6tables_resolve) || IPT6=""
        if [ -n "${IPT6:-}" ]; then
            # shellcheck disable=SC2086
            $IPT6 -D "$CHAIN6" -m mac --mac-source "$_d_mac" -j ACCEPT 2>/dev/null || true
        fi
    fi
    portal_log "deleted registration $_d_mac"
    printf 'deleted %s\n' "$_d_mac"
    return 0
}

portal_unregister() {
    _u_mac=$(printf '%s' "${1:-}" | "$SCGKEG_TR" 'A-Z' 'a-z')
    scgkeg_valid_mac "$_u_mac" || { printf 'portal.sh: invalid MAC: %s\n' "${1:-}" >&2; return 2; }
    [ -f "$CLIENTS_FILE" ] || return 0
    _rows=$("$SCGKEG_AWK" -F'|' -v m="$_u_mac" '
        BEGIN { OFS = "|" }
        $1 == m { $5 = "revoked"; print; next }
        { print }' "$CLIENTS_FILE" 2>/dev/null)
    scgkeg_atomic_write "$CLIENTS_FILE" "$_rows" || return 1
    if portal_armed; then
        IPT=$(portal_iptables_resolve) || IPT=""
    fi
    if portal_armed && [ -n "${IPT:-}" ]; then
        # shellcheck disable=SC2086
        $IPT -D "$CHAIN" -m mac --mac-source "$_u_mac" -j ACCEPT 2>/dev/null || true
        # shellcheck disable=SC2086
        $IPT -t nat -D "$NAT_CHAIN" -m mac --mac-source "$_u_mac" -j RETURN 2>/dev/null || true
        portal_log "revoked $_u_mac"
    fi
    if portal_armed; then
        IPT6=$(portal_ip6tables_resolve) || IPT6=""
        if [ -n "${IPT6:-}" ]; then
            # shellcheck disable=SC2086
            $IPT6 -D "$CHAIN6" -m mac --mac-source "$_u_mac" -j ACCEPT 2>/dev/null || true
        fi
    fi
    return 0
}

portal_list() {
    [ -f "$CLIENTS_FILE" ] || return 0
    "$SCGKEG_CAT" "$CLIENTS_FILE" 2>/dev/null
}

# portal_pending: devices the neighbour snapshot shows as present whose MAC is
# not in clients.tsv. This is the state that matters when something is wrong:
# a client that is connected, is being held at the gate, and has not pressed
# the button. Rows: mac|ip|neighbour state.
portal_pending() {
    [ -f "$SNAPSHOT_FILE" ] || return 0
    if [ -f "$CLIENTS_FILE" ]; then
        _pn_registered="$CLIENTS_FILE"
    else
        _pn_registered=/dev/null
    fi
    "$SCGKEG_AWK" -F'|' -v now="$(scgkeg_now)" '
        FILENAME == ARGV[1] { if ($5 == "active" && ($7 == "" || $7 == 0 || $7 > now)) registered[tolower($1)] = 1; next }
        {
            mac = tolower($2)
            if (mac == "") next
            if ($3 == "FAILED" || $3 == "INCOMPLETE") next
            if (mac in registered) next
            if (mac in seen) next
            seen[mac] = 1
            print mac "|" $1 "|" $3
        }' "$_pn_registered" "$SNAPSHOT_FILE" 2>/dev/null || true
}

# The probe cadence is a tick counter, not a clock: the supervisor already runs
# on its own cycle, and a counter lets a test drive it without waiting.
portal_probe_due() {
    _pd_n=0
    if [ -f "$PROBE_TICKS" ]; then
        _pd_n=$(scgkeg_trim "$("$SCGKEG_CAT" "$PROBE_TICKS" 2>/dev/null)")
    fi
    case "$_pd_n" in '' | *[!0-9]*) _pd_n=0 ;; esac
    _pd_n=$((_pd_n + 1))
    if [ "$_pd_n" -lt "$PROBE_EVERY" ]; then
        printf '%s\n' "$_pd_n" > "$PROBE_TICKS" 2>/dev/null || true
        return 1
    fi
    printf '0\n' > "$PROBE_TICKS" 2>/dev/null || true
    return 0
}

# The same two requests arming makes: the page, then the CGI the button posts
# to. A page that answers with no CGI behind it cannot register anyone, which is
# why arming refuses in that case and why the probe repeats both.
portal_probe_run() {
    _pr_gw=$(portal_state_field gw 2>/dev/null) || _pr_gw=""
    if [ -z "$_pr_gw" ]; then
        _pr_if=$(portal_iface 2>/dev/null) || _pr_if=""
        [ -n "$_pr_if" ] && _pr_gw=$(portal_gateway "$_pr_if" 2>/dev/null)
    fi
    [ -n "$_pr_gw" ] || return 1
    portal_fetch "http://$_pr_gw/" || return 1
    portal_fetch "http://$_pr_gw/cgi-bin/ping" || return 1
    return 0
}

# Records one result and prints the consecutive failure count. Two in a row is
# what acts; one is recorded, shown in status, and left alone.
portal_probe_record() {
    _prc=0
    if [ -f "$PROBE_FILE" ]; then
        _prc=$(scgkeg_trim "$("$SCGKEG_CAT" "$PROBE_FILE" 2>/dev/null)")
    fi
    case "$_prc" in '' | *[!0-9]*) _prc=0 ;; esac
    if [ "$1" = "ok" ]; then
        _prc=0
    else
        _prc=$((_prc + 1))
    fi
    printf '%s\n' "$_prc" > "$PROBE_FILE" 2>/dev/null || true
    printf '%s\n' "$_prc"
}

portal_probe_word() {
    _pw=0
    if [ -f "$PROBE_FILE" ]; then
        _pw=$(scgkeg_trim "$("$SCGKEG_CAT" "$PROBE_FILE" 2>/dev/null)")
    fi
    case "$_pw" in '' | *[!0-9]*) _pw=0 ;; esac
    if [ "$_pw" -gt 0 ]; then printf 'failing\n'; else printf 'ok\n'; fi
}

# After two failed restarts the tick stops hammering. A log line that says the
# gate stays off "until the next hotspot cycle" while the tick retries every 30
# seconds describes something the code does not do, so the pause is real, it is
# timed, and the line says how long it is.
portal_retry_paused() {
    [ -f "$RETRY_FILE" ] || return 1
    _rp_at=$(scgkeg_trim "$("$SCGKEG_CAT" "$RETRY_FILE" 2>/dev/null)")
    case "$_rp_at" in '' | *[!0-9]*) return 1 ;; esac
    _rp_now=$(scgkeg_now) || _rp_now=0
    case "$_rp_now" in '' | *[!0-9]*) return 1 ;; esac
    [ "$_rp_now" -lt "$_rp_at" ]
}

portal_retry_pause() {
    _rpp_now=$(scgkeg_now) || _rpp_now=0
    case "$_rpp_now" in '' | *[!0-9]*) _rpp_now=0 ;; esac
    printf '%s\n' "$((_rpp_now + RETRY_PAUSE))" > "$RETRY_FILE" 2>/dev/null || true
    portal_log "two failed restarts; the gate stays off and the next restart attempt is $((RETRY_PAUSE / 60)) minute(s) away"
}

portal_retry_clear() {
    "$SCGKEG_RM" -f "$RETRY_FILE" 2>/dev/null || true
}

portal_live_rules() {
    _prs_ipt=$(portal_iptables_resolve 2>/dev/null) || _prs_ipt=""
    [ -n "$_prs_ipt" ] || { printf 'unknown\n'; return 0; }
    # shellcheck disable=SC2086
    _prs_fwd=$($_prs_ipt -S FORWARD 2>/dev/null) || { printf 'unknown\n'; return 0; }
    # shellcheck disable=SC2086
    _prs_nat=$($_prs_ipt -t nat -S PREROUTING 2>/dev/null) || { printf 'unknown\n'; return 0; }
    _prs_gate=absent
    _prs_redir=absent
    printf '%s\n' "$_prs_fwd" | "$SCGKEG_GREP" -Eq -- "-j $CHAIN( |\$)" && _prs_gate=present
    printf '%s\n' "$_prs_nat" | "$SCGKEG_GREP" -Eq -- "-j $NAT_CHAIN( |\$)" && _prs_redir=present
    if [ "$_prs_gate" = present ] && [ "$_prs_redir" = present ]; then
        printf 'present\n'
    elif [ "$_prs_gate" = absent ] && { [ "$_prs_redir" = absent ] || [ "$(portal_state_field state 2>/dev/null)" = preview ]; }; then
        # The preview trial intentionally installs only its scoped NAT path;
        # do not label that limited trial as a half-installed full gate.
        printf 'absent\n'
    else
        printf 'partial\n'
    fi
}

portal_status() {
    _st=$(portal_state_field state 2>/dev/null) || _st="down"
    _si=$(portal_state_field iface 2>/dev/null) || _si=""
    _sg=$(portal_state_field gw 2>/dev/null) || _sg=""
    _srv="dead"
    portal_server_pid >/dev/null 2>&1 && _srv="alive"
    _sv6="unavailable"
    [ -f "$V6_FILE" ] && _sv6=$(scgkeg_trim "$("$SCGKEG_CAT" "$V6_FILE" 2>/dev/null)")
    [ -n "$_sv6" ] || _sv6="unavailable"
    # A probe that is failing is part of the state, not only a line in the log:
    # "server=alive probe=failing" is a server that answers nothing, and it is
    # the difference between a healthy gate and one that blocks everyone.
    if [ "$_st" = "armed" ] || [ "$_st" = "degraded" ]; then
        _sprobe=$(portal_probe_word)
    else
        _sprobe="off"
    fi
    _st_receipt=$("$SCGKEG_CAT" "$RECEIPT_FILE" 2>/dev/null) || _st_receipt=none
    scgkeg_valid_mac "$_st_receipt" || _st_receipt=none
    portal_trial_inspect
    printf 'state=%s iface=%s gateway=%s clients=%s server=%s enabled=%s v6=%s probe=%s receipt=%s trial=%s method=%s reply=%s rules=%s\n'  \
        "$_st" "${_si:-none}" "${_sg:-none}" "$(portal_client_count)" "$_srv" \
        "$(portal_enabled && printf yes || printf no)" "$_sv6" "$_sprobe" "$_st_receipt" "$PORTAL_TRIAL_ARMED" "$(portal_trial_method)" "$(portal_reply_style)" "$(portal_live_rules)"
}

# One supervisor cycle. The fail-open order is the whole point: if the
# server is gone the gate comes down before anything is retried, so a dead
# portal can never mean a closed hotspot.
portal_note_failure() {
    _nf=$(portal_state_field fails 2>/dev/null)
    case "$_nf" in
        '' | *[!0-9]*) _nf=0 ;;
    esac
    _nf=$((_nf + 1))
    portal_write_state degraded "$(portal_iface 2>/dev/null)" "" "$_nf"
    printf '%s\n' "$_nf"
}

portal_tick() {
    IPT=$(portal_iptables_resolve) || IPT=""
    if ! portal_enabled; then
        if [ -f "$STATE_FILE" ] || [ -f "$PID_FILE" ]; then
            portal_log "portal is disabled in settings.conf; taking the gate down"
            portal_down || return 1
        else
            portal_sweep >/dev/null 2>&1 || true
        fi
        return 0
    fi
    if [ "$(portal_state_field state)" = preview ]; then
        portal_preview_tick
        return $?
    fi
    if portal_armed && [ "${SCGKEG_PORTAL_TEST_FULL_GATE:-0}" != 1 ]; then
        # The preview build must not inherit an old full-gate record across an update.
        portal_down || return 1
        portal_supervised_arm
        return $?
    fi
    if portal_armed; then
        # The hotspot going away takes the gate with it: rules left behind on
        # an interface that no longer exists are the leftovers that make a
        # later arm fail on `-X`.
        _t_if=$(portal_state_field iface 2>/dev/null) || _t_if=""
        _t_now=$(portal_iface 2>/dev/null) || _t_now=""
        if [ -z "$_t_now" ] || { [ -n "$_t_if" ] && [ "$_t_if" != "$_t_now" ]; }; then
            portal_log "the hotspot interface is gone or changed; taking the gate down"
            portal_down
            return $?
        fi
        # The server binds to the address it read at arm time and the redirect
        # rewrites to whatever address the interface carries at packet time, so
        # a gateway that changed under an armed gate leaves the page bound to an
        # address that no longer exists. The probe would eventually notice, as a
        # failed health check on the wrong address; re-arming on the change says
        # what happened instead of blaming the page.
        _t_gw=$(portal_state_field gw 2>/dev/null) || _t_gw=""
        _t_gw_now=$(portal_gateway "$_t_now" 2>/dev/null) || _t_gw_now=""
        if [ -n "$_t_gw" ] && [ -n "$_t_gw_now" ] && [ "$_t_gw" != "$_t_gw_now" ]; then
            portal_log "the hotspot gateway address changed from $_t_gw to $_t_gw_now; re-arming on the new address"
            portal_down || return 1
            portal_arm && return 0
            return 1
        fi
        if ! portal_server_pid >/dev/null 2>&1; then
            portal_log "server is gone; removing the gate first, then retrying"
            portal_down || return 1
            _fails=$(portal_note_failure)
            if [ "$_fails" -ge 2 ]; then
                portal_retry_pause
                return 1
            fi
            portal_arm && return 0
            return 1
        fi
        # A live PID cannot keep a blackout in place. On the first failed
        # HTTP check remove the gate, then prove a fresh start before arming.
        if portal_probe_due; then
            if portal_probe_run; then
                portal_probe_record ok >/dev/null
            else
                portal_log "page health check failed; removing the gate before any restart"
                portal_down || return 1
                _fails=$(portal_note_failure)
                if [ "$_fails" -ge 2 ]; then
                    portal_retry_pause
                    return 1
                fi
                portal_arm && return 0
                return 1
            fi
        fi
        return 0
    fi
    portal_sweep >/dev/null 2>&1 || true
    portal_iface >/dev/null 2>&1 || return 0
    # The pause after two failed restarts is real: the tick does not arm again
    # until it ends, so the log line and the behaviour are the same statement.
    if portal_retry_paused; then
        return 1
    fi
    portal_supervised_arm && return 0
    _fails=$(portal_note_failure)
    if [ "$_fails" -ge 2 ]; then
        portal_retry_pause
    fi
    return 1
}

# Numeric counters report packets/bytes without DNS, and do not change rules
# or reset counters. A nonzero match is packet evidence, not proof of HTML.
portal_diagnose() {
    portal_status
    _pdiag_iface=$(portal_state_field iface 2>/dev/null)
    [ -n "$_pdiag_iface" ] || _pdiag_iface=$(portal_iface 2>/dev/null)
    if scgkeg_valid_iface "$_pdiag_iface"; then
        printf '\n-- hotspot neighbours on %s --\n' "$_pdiag_iface"
        "$SCGKEG_IP" neigh show dev "$_pdiag_iface"
    fi
    _pdiag_ipt=$(portal_iptables_resolve) || _pdiag_ipt=""
    if [ -z "$_pdiag_ipt" ]; then
        printf '\n(iptables unavailable)\n'
        return 0
    fi
    printf '\n-- IPv4 NAT PREROUTING: hotspot jump and prior rules --\n'
    # shellcheck disable=SC2086
    $_pdiag_ipt -t nat -L PREROUTING -vnx --line-numbers
    printf '\n-- IPv4 portal NAT: REDIRECT matches --\n'
    # shellcheck disable=SC2086
    $_pdiag_ipt -t nat -L "$NAT_CHAIN" -vnx --line-numbers
    printf '\n-- IPv4 INPUT: locally delivered packets after NAT --\n'
    # shellcheck disable=SC2086
    $_pdiag_ipt -L INPUT -vnx --line-numbers
    printf '\n-- IPv4 FORWARD: traffic that was not delivered locally --\n'
    # shellcheck disable=SC2086
    $_pdiag_ipt -L FORWARD -vnx --line-numbers
    printf '\n-- IPv4 portal filter: admitted and blocked traffic --\n'
    # shellcheck disable=SC2086
    $_pdiag_ipt -L "$CHAIN" -vnx --line-numbers
    _pdiag_ip6=$(portal_ip6tables_resolve) || _pdiag_ip6=""
    if [ -n "$_pdiag_ip6" ]; then
        printf '\n-- IPv6 portal filter: admitted and blocked traffic --\n'
        # shellcheck disable=SC2086
        $_pdiag_ip6 -L "$CHAIN6" -vnx --line-numbers
    fi
    printf '\n-- TCP port 80 sockets (local, remote, state; hex) --\n'
    if [ -r /proc/net/tcp ]; then
        "$SCGKEG_AWK" 'NR > 1 && $2 ~ /:0050$/ { print $2, $3, $4 }' /proc/net/tcp
    else
        printf '(socket table unavailable)\n'
    fi
    printf '\n-- requests observed by portal CGI (client IP only) --\n'
    for _pdiag_log in "$SCGKEG_LOG_FILE" "$SCGKEG_LOG_DIR/service.log"; do
        [ -f "$_pdiag_log" ] || continue
        "$SCGKEG_GREP" -E 'portal: (request reached CGI|direct gateway page reached|trial destination reached)' "$_pdiag_log" | "$SCGKEG_TAIL" -n 20
        [ "$SCGKEG_LOG_FILE" != "$SCGKEG_LOG_DIR/service.log" ] || break
    done
    printf 'No CGI entry is not proof that the socket never received a connection.\n'
}

portal_supervised_arm() {
    # Full gate is exercised by existing root-side checks only. The next
    # user build always starts in non-blocking preview mode.
    if [ "${SCGKEG_PORTAL_TEST_FULL_GATE:-0}" = 1 ]; then portal_arm; else portal_arm preview; fi
}

portal_ensure() {
    portal_enabled || return 0
    [ "$(portal_state_field state)" != preview ] || return 0
    portal_armed && return 0
    portal_iface >/dev/null 2>&1 || return 0
    portal_supervised_arm
}

# --- main -------------------------------------------------------------------

if [ -z "${SCGKEG_NO_MAIN:-}" ]; then
    scgkeg_init_state || { printf 'portal.sh: cannot create the state directory\n' >&2; exit 1; }
    IPT=""
    # Any entry point closes an expired trial before answering, so teardown
    # does not wait for the supervisor tick to come round. That makes the read
    # commands mutate: `status` and `trial-report` clear an expired trial
    # before they reply. It is deliberate - a trial that outlives its window is
    # the failure that cut a device's internet off on 2026-12-10, and waiting
    # for a tick that may never run is how it outlived it - and the clear
    # writes its evidence snapshot first, so what was left behind is still
    # readable afterwards. tests/test_portal.sh pins both halves.
    case "${1:-}" in
        trial-stop | down) ;;
        *) portal_trial_expire_if_due ;;
    esac
    case "${1:-}" in
        arm) shift; portal_arm "${1:-}" ;;
        down) shift; portal_down ;;
        ensure) shift; portal_ensure ;;
        tick) shift; portal_tick ;;
        register) shift; portal_register "${1:-}" "${2:-}" "${3:-}" && scgkeg_audit portal.register "${1:-} ${2:-}"; ;;
        unregister) shift; portal_unregister "${1:-}" && scgkeg_audit portal.unregister "${1:-}"; ;;
        delete) shift; portal_delete "${1:-}" && scgkeg_audit portal.delete "${1:-}"; ;;
        whoami) shift; portal_whoami "${1:-}" "${2:-}" ;;
        list) shift; portal_list ;;
        status) shift; portal_status ;;
        diagnose) shift; portal_diagnose ;;
        preview-mode) portal_state_field state ;;
        resolve) shift; portal_httpd_resolve ;;
        sweep) shift; IPT=$(portal_iptables_resolve) || IPT=""; portal_sweep ;;
        mac-for-ip) shift; scgkeg_mac_for_ip "${1:-}" ;;
        client-request) shift; portal_client_receipt "${1:-}" "${2:-}" ;;
        trial) shift; portal_trial "${1:-}" "${2:-}" && scgkeg_audit portal.trial "${1:-} ${2:-}"; ;;
        method) portal_trial_method ;;
        method-set)
            shift
            if portal_trial_method_valid "${1:-}"; then
                scgkeg_set_config "$SETTINGS" portal_method "$1" || exit 1
                printf 'portal_method=%s\n' "$1"
                scgkeg_audit portal.method-set "$1"
            else
                printf 'portal.sh: unknown interception method: %s (valid: redirect dnat-gateway dnat-loopback redirect-altport redirect-all probe probe-ips all-http-redirect)\n' "${1:-}" >&2
                exit 2
            fi
            ;;
        reply) portal_reply_style ;;
        reply-set)
            shift
            if portal_reply_valid "${1:-}"; then
                scgkeg_set_config "$SETTINGS" portal_reply "$1" || exit 1
                printf 'portal_reply=%s\n' "$1"
                scgkeg_audit portal.reply-set "$1"
            else
                printf 'portal.sh: unknown probe reply style: %s (valid: 200 302)\n' "${1:-}" >&2
                exit 2
            fi
            ;;
        trial-report) portal_trial_report ;;
        trial-evidence) portal_trial_evidence_show ;;
        trial-stop) IPT=$(portal_iptables_resolve) || IPT=""; portal_trial_clear && scgkeg_audit portal.trial-stop "" ;;
        pending) shift; portal_pending ;;
        enable)
            shift
            scgkeg_set_config "$SETTINGS" portal 1 || exit 1
            printf 'portal=1\n'
            scgkeg_audit portal.enable ""
            ;;
        disable)
            shift
            scgkeg_set_config "$SETTINGS" portal 0 || exit 1
            portal_down || exit 1
            printf 'portal=0\n'
            scgkeg_audit portal.disable ""
            ;;
        '' | -h | --help | help) usage ;;
        *) usage >&2; exit 2 ;;
    esac
fi
