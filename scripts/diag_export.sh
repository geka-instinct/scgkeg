#!/system/bin/sh
# SCGKEG — diagnostic bundle export
# Author: GEKA (@GEKA_EP)
# Channel: https://t.me/SCGKEG
#
# Usage: diag_export.sh [OUTPUT_DIR]
#
# Collects everything needed to diagnose a problem into one plain-text file and
# prints its path on stdout. Default output directory is /sdcard/Download, which
# is where the file manager and the share sheet can reach it.
#
# The bundle contains the IP and MAC addresses of hotspot clients, interface
# names, kernel and tc state, and the module's own logs. That is the point: it
# is meant to be sent for diagnosis. Secrets are never included: the WebUI
# token file is skipped by name, and any file whose name looks like a token,
# password or key is skipped too.

case "$0" in
    */*) MODDIR=${0%/*} ;;
    *) MODDIR=. ;;
esac
case "$MODDIR" in
    */*) ROOTDIR=${MODDIR%/*} ;;
    *) ROOTDIR=. ;;
esac
[ -n "$ROOTDIR" ] || ROOTDIR=.
SCGKEG_ROOT="$ROOTDIR"
export SCGKEG_ROOT

COMMON="$ROOTDIR/scripts/common.sh"
if [ ! -f "$COMMON" ]; then
    printf 'diag_export.sh: common.sh is missing\n' >&2
    exit 1
fi
# shellcheck disable=SC1090
. "$COMMON" || exit 1

DIAG_LINES_MAX="${SCGKEG_DIAG_LINES:-400}"
OUT_DIR="${1:-${SCGKEG_DIAG_DIR:-/sdcard/Download}}"
STAMP="${SCGKEG_DIAG_STAMP:-$("$SCGKEG_DATE" -u '+%Y%m%d-%H%M%S' 2>/dev/null)}"
[ -n "$STAMP" ] || STAMP=unknown

SCGKEG_TC="${SCGKEG_TC:-$(find_cmd tc /system/bin/tc)}"
SCGKEG_IPTABLES="${SCGKEG_IPTABLES:-$(find_cmd iptables /system/bin/iptables)}"
SCGKEG_KSUD="${SCGKEG_KSUD:-$(find_cmd ksud /data/adb/ksu/bin/ksud)}"
SCGKEG_MAGISK="${SCGKEG_MAGISK:-$(find_cmd magisk /system/bin/magisk)}"
# getprop, uname, dmesg, logcat and ls are resolved by common.sh (above);
# only the diag-only tools (tc, ksud, magisk) are resolved here.

# ---------------------------------------------------------------------------
# output plumbing
# ---------------------------------------------------------------------------
diag_has() {
    [ -n "${1:-}" ] && [ -x "$1" ]
}

diag_section() {
    printf '\n===== %s =====\n' "$*" >> "$DIAG_TMP"
}

# Run a command, cap its output, keep going when it fails.
diag_run() {
    diag_label=$1
    shift
    printf '\n--- %s ---\n' "$diag_label" >> "$DIAG_TMP"
    printf '$ %s\n' "$*" >> "$DIAG_TMP"
    { "$@" 2>&1 < /dev/null || printf '(exit %s)\n' "$?"; } \
        | "$SCGKEG_TAIL" -n "$DIAG_LINES_MAX" >> "$DIAG_TMP" 2>/dev/null
}

# Same, but skip the command entirely when the binary is not on this device.
diag_try() {
    diag_label=$1
    diag_bin=$2
    shift 2
    if diag_has "$diag_bin"; then
        diag_run "$diag_label" "$diag_bin" "$@"
    else
        printf '\n--- %s ---\n(not available: %s)\n' "$diag_label" "${diag_bin:-unknown}" >> "$DIAG_TMP"
    fi
}

# Append a file, capped, unless its name looks like a secret.
diag_file() {
    diag_label=$1
    diag_path=$2
    case "$diag_path" in
        *token*|*Token*|*TOKEN*|*secret*|*Secret*|*password*|*passwd*|*.key|*.pem)
            printf '\n--- %s ---\n(skipped: name looks like a secret)\n' "$diag_label" >> "$DIAG_TMP"
            return 0 ;;
    esac
    printf '\n--- %s (%s) ---\n' "$diag_label" "$diag_path" >> "$DIAG_TMP"
    if [ -f "$diag_path" ]; then
        "$SCGKEG_TAIL" -n "$DIAG_LINES_MAX" "$diag_path" >> "$DIAG_TMP" 2>/dev/null \
            || printf '(unreadable)\n' >> "$DIAG_TMP"
    else
        printf '(missing)\n' >> "$DIAG_TMP"
    fi
}

# Scrub portal registration names and cookie ids out of the finished
# bundle. The registry itself is never dumped, but an older module log
# line can already carry a typed name or cookie, including for a client
# that was later renamed or deleted and for a one-character name. So the
# scrub runs over the whole bundle as the last step: literal replacement
# of what the current registry holds (names of two characters or more),
# the parenthesised name in "registered/recorded <mac> (...)" log lines,
# and "cookie=<id>" values. Literal replacement, not regex: a name is
# whatever the person typed. Fails closed: no bundle beats a leaky one.
diag_scrub_portal_secrets() {
    diag_clients="$SCGKEG_DATA_DIR/portal/clients.tsv"
    diag_secrets="$DIAG_TMP.secrets"
    if [ -s "$diag_clients" ]; then
        diag_secrets=$diag_clients
    else
        printf 'placeholder||||||\n' > "$DIAG_TMP.secrets" 2>/dev/null || return 1
    fi
    "$SCGKEG_AWK" -F'|' '
        function close_pos(tail,    i, first, last, after) {
            # A name may itself contain ") on ", ") cookie=" or ");" because
            # portal_sanitize_name allows them. The real closing paren is the
            # last one followed by a log suffix, not the first.
            first = 0
            last = 0
            for (i = 1; i <= length(tail); i++) {
                if (substr(tail, i, 1) != ")") continue
                if (first == 0) first = i
                after = substr(tail, i + 1)
                if (after == "" || after ~ /^ on / || after ~ /^ cookie=/ || after ~ /^;/) last = i
            }
            return (last > 0 ? last : first)
        }
        function scrub_names(line,    out, r1, r2, pos, kwlen, rest, tail, c) {
            out = ""
            while (1) {
                r1 = index(line, "registered ")
                r2 = index(line, "recorded ")
                if (r1 > 0 && (r2 == 0 || r1 <= r2)) { pos = r1; kwlen = 11 }
                else if (r2 > 0) { pos = r2; kwlen = 9 }
                else { out = out line; break }
                rest = substr(line, pos + kwlen)
                if (length(rest) >= 20 &&
                    substr(rest, 1, 17) ~ /^[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]$/ &&
                    substr(rest, 18, 2) == " (") {
                    tail = substr(rest, 20)
                    c = close_pos(tail)
                    out = out substr(line, 1, pos + kwlen - 1) substr(rest, 1, 19) "[redacted]"
                    if (c > 0) line = substr(tail, c)
                    else line = ""
                    continue
                }
                out = out substr(line, 1, pos + kwlen - 1)
                line = rest
            }
            return out
        }
        function scrub_cookie_values(line,    out, p, prefix, after, i, c) {
            out = ""
            while ((p = index(line, "cookie=")) > 0) {
                prefix = substr(line, 1, p + 6)
                after = substr(line, p + 7)
                i = 0
                while (i < length(after)) {
                    c = substr(after, i + 1, 1)
                    if (c !~ /[A-Za-z0-9_-]/) break
                    i++
                }
                if (i > 0) {
                    out = out prefix "[redacted]"
                    line = substr(after, i + 1)
                } else {
                    out = out prefix
                    line = after
                }
            }
            return out line
        }
        FNR == NR {
            if (length($2) >= 2) secret[++n] = $2
            if (length($6) >= 8) secret[++n] = $6
            next
        }
        {
            line = scrub_names($0)
            line = scrub_cookie_values(line)
            for (i = 1; i <= n; i++) {
                if (secret[i] == "") continue
                out = ""
                while ((at = index(line, secret[i])) > 0) {
                    out = out substr(line, 1, at - 1) "[redacted]"
                    line = substr(line, at + length(secret[i]))
                }
                line = out line
            }
            print line
        }' "$diag_secrets" "$DIAG_TMP" > "$DIAG_TMP.redacted" 2>/dev/null || return 1
    [ -s "$DIAG_TMP.redacted" ] || return 1
    "$SCGKEG_MV" -f "$DIAG_TMP.redacted" "$DIAG_TMP" 2>/dev/null || return 1
    "$SCGKEG_RM" -f "$DIAG_TMP.secrets" 2>/dev/null || true
    return 0
}

diag_module_prop() {
    prop_key=$1
    [ -f "$SCGKEG_ROOT/module.prop" ] || return 0
    "$SCGKEG_SED" -n "s/^${prop_key}=//p" "$SCGKEG_ROOT/module.prop" 2>/dev/null | "$SCGKEG_SED" -n '1p'
}

# ---------------------------------------------------------------------------
# pick an output directory that is actually writable
# ---------------------------------------------------------------------------
diag_writable() {
    [ -d "$1" ] || return 1
    : > "$1/.scgkeg-diag-probe" 2>/dev/null || return 1
    "$SCGKEG_RM" -f "$1/.scgkeg-diag-probe" 2>/dev/null || true
    return 0
}

"$SCGKEG_MKDIR" -p "$OUT_DIR" 2>/dev/null || true
if ! diag_writable "$OUT_DIR"; then
    # /sdcard does not exist on all ROMs; /storage/emulated/0 is the same
    # place by its real path (audit 7.6). Probe it before the state dirs.
    for candidate in /storage/emulated/0/Download "$SCGKEG_LOG_DIR" "$SCGKEG_DATA_DIR" /data/local/tmp /tmp; do
        [ -n "$candidate" ] || continue
        "$SCGKEG_MKDIR" -p "$candidate" 2>/dev/null || true
        if diag_writable "$candidate"; then
            OUT_DIR=$candidate
            break
        fi
    done
fi

OUT_FILE="$OUT_DIR/scgkeg-diag-$STAMP.txt"
DIAG_TMP="$OUT_FILE.part"
: > "$DIAG_TMP" 2>/dev/null || {
    printf 'diag_export.sh: cannot write to %s\n' "$OUT_DIR" >&2
    exit 1
}

# ---------------------------------------------------------------------------
# 1. header: what this file is, and what it contains
# ---------------------------------------------------------------------------
{
    printf 'SCGKEG diagnostic bundle\n'
    printf 'Generated: %s\n' "$("$SCGKEG_DATE" -u '+%Y-%m-%d %H:%M:%S UTC' 2>/dev/null)"
    printf 'Module version: %s (versionCode %s)\n' "$(diag_module_prop version)" "$(diag_module_prop versionCode)"
    printf 'Run ID: %s\n' "$STAMP"
    printf 'Module root: %s\n' "$SCGKEG_ROOT"
    printf 'State dir: %s\n' "$SCGKEG_STATE_DIR"
    printf '\nThis file contains the IP and MAC addresses of hotspot clients,\n'
    printf 'interface names, kernel and tc state, and module logs. Nothing is\n'
    printf 'redacted beyond obvious secrets and portal registration names/cookies.\n'
    printf 'Review it before sending it to anyone you do not trust.\n'
    printf 'Log files are included as the last %s lines only (SCGKEG_DIAG_LINES).\n' "$DIAG_LINES_MAX"
} >> "$DIAG_TMP"

# ---------------------------------------------------------------------------
# 2. device, kernel, root manager
# ---------------------------------------------------------------------------
diag_section "Device"
if diag_has "$SCGKEG_GETPROP"; then
    for key in ro.product.manufacturer ro.product.model ro.product.device \
               ro.build.version.release ro.build.version.sdk ro.build.display.id \
               ro.build.type ro.boot.verifiedbootstate ro.hardware; do
        printf '%s=%s\n' "$key" "$("$SCGKEG_GETPROP" "$key" 2>/dev/null)" >> "$DIAG_TMP"
    done
else
    printf '(getprop not available)\n' >> "$DIAG_TMP"
fi

diag_section "Kernel"
diag_try "uname" "$SCGKEG_UNAME" -a
diag_try "kernel release" "$SCGKEG_UNAME" -r

diag_section "Root manager"
diag_try "ksud version" "$SCGKEG_KSUD" --version
diag_try "magisk version" "$SCGKEG_MAGISK" -V
printf 'modules dir:\n' >> "$DIAG_TMP"
"$SCGKEG_LS" -l /data/adb/modules 2>&1 | "$SCGKEG_TAIL" -n 40 >> "$DIAG_TMP" 2>/dev/null
printf '\nksu dir:\n' >> "$DIAG_TMP"
"$SCGKEG_LS" -l /data/adb/ksu 2>&1 | "$SCGKEG_TAIL" -n 40 >> "$DIAG_TMP" 2>/dev/null

# ---------------------------------------------------------------------------
# 3. module state and configuration
# ---------------------------------------------------------------------------
diag_section "Module state"
# The recorded runtime environment (C-C1): measure once when there is no
# record yet, so the bundle always carries data/environment even on a
# device where doctor.sh has never run.
if [ ! -f "$SCGKEG_DATA_DIR/environment" ]; then
    "$SCGKEG_SH" "$SCGKEG_ROOT/scripts/discovery.sh" detect >/dev/null 2>&1 || true
fi
diag_run "state tree" "$SCGKEG_LS" -laR "$SCGKEG_STATE_DIR"

if [ -d "$SCGKEG_CONFIG_DIR" ]; then
    for config_file in "$SCGKEG_CONFIG_DIR"/*; do
        [ -f "$config_file" ] || continue
        diag_file "config" "$config_file"
    done
fi
if [ -d "$SCGKEG_DATA_DIR" ]; then
    for data_file in "$SCGKEG_DATA_DIR"/*; do
        [ -f "$data_file" ] || continue
        diag_file "data" "$data_file"
    done
fi
# Explicit lines for the rollback records, so the bundle shows them even
# if the data/ loop above changes: data/qos.snapshot (the pre-apply
# policy) and data/qos.rollback.log (one line per rollback).
diag_file "rollback log" "$SCGKEG_DATA_DIR/qos.rollback.log"

diag_section "Saved settings"
# The path is printed with the contents: a previous bundle said "(no
# settings.conf)" because it looked in data/ instead of config/.
printf 'File: %s\n' "$SCGKEG_CONFIG_DIR/settings.conf" >> "$DIAG_TMP"
if [ -f "$SCGKEG_CONFIG_DIR/settings.conf" ]; then
    "$SCGKEG_CAT" "$SCGKEG_CONFIG_DIR/settings.conf" >> "$DIAG_TMP" 2>/dev/null
else
    printf '(no settings.conf)\n' >> "$DIAG_TMP"
fi

# ---------------------------------------------------------------------------
# 4. interfaces, hotspot and routes
# ---------------------------------------------------------------------------
diag_section "Interfaces"
diag_try "ip addr" "$SCGKEG_IP" -o addr show
diag_try "ip link" "$SCGKEG_IP" -o link show
diag_try "ip route" "$SCGKEG_IP" route show
diag_try "ip route get 1.1.1.1" "$SCGKEG_IP" route get 1.1.1.1
diag_try "ip route table all" "$SCGKEG_IP" route show table all
diag_try "hotspot status" "$SCGKEG_SH" "$SCGKEG_ROOT/scripts/hotspot.sh" status
diag_try "hotspot evidence" "$SCGKEG_SH" "$SCGKEG_ROOT/scripts/hotspot.sh" explain
if scgkeg_cmd_usable "$SCGKEG_IW"; then
    diag_try "iw dev" "$SCGKEG_IW" dev
fi

# ---------------------------------------------------------------------------
# 5. traffic control state, every interface
# ---------------------------------------------------------------------------
diag_section "Traffic control"
diag_try "all qdiscs" "$SCGKEG_TC" qdisc show
diag_try "all classes" "$SCGKEG_TC" class show

if diag_has "$SCGKEG_IP"; then
    ifaces=$("$SCGKEG_IP" -o link show 2>/dev/null \
        | "$SCGKEG_AWK" -F': ' '{print $2}' | "$SCGKEG_AWK" 'NF && !seen[$1]++ {print $1}')
else
    ifaces=""
fi
[ -n "$ifaces" ] || ifaces=$("$SCGKEG_SED" -n 's/^Interface[^:]*:[[:space:]]*//p' "$SCGKEG_DATA_DIR/global.conf" 2>/dev/null | "$SCGKEG_SED" -n '1p')

for iface in $ifaces; do
    scgkeg_valid_iface "$iface" || continue
    diag_run "tc qdisc dev $iface" "$SCGKEG_TC" qdisc show dev "$iface"
    diag_run "tc class dev $iface" "$SCGKEG_TC" class show dev "$iface"
    diag_run "tc filter dev $iface (egress)" "$SCGKEG_TC" filter show dev "$iface"
    diag_run "tc filter dev $iface (ingress)" "$SCGKEG_TC" filter show dev "$iface" ingress
    diag_run "tc filter dev $iface protocol ipv6 (egress)" "$SCGKEG_TC" filter show dev "$iface" protocol ipv6
    diag_run "tc filter dev $iface protocol ipv6 (ingress)" "$SCGKEG_TC" filter show dev "$iface" ingress protocol ipv6
    # The counters, not just the listing: without `tc -s filter ... ingress`
    # a diag cannot tell a bypassed police filter from a broken rate — the
    # 2026-12-04 upload test (256 kbit/s installed, fast.com read 5.8 Mbps)
    # was unanswerable from the bundle for exactly this reason.
    diag_run "tc -s filter dev $iface (ingress counters)" "$SCGKEG_TC" -s filter show dev "$iface" ingress
    diag_run "tc -s qdisc dev $iface" "$SCGKEG_TC" -s qdisc show dev "$iface"
    diag_run "tc -s class dev $iface (bytes per class)" "$SCGKEG_TC" -s class show dev "$iface"
    diag_run "tc -s filter dev $iface (hits)" "$SCGKEG_TC" -s filter show dev "$iface"
done

# ---------------------------------------------------------------------------
# 6. what the engine thinks
# ---------------------------------------------------------------------------
diag_section "Engine"
diag_run "capabilities" "$SCGKEG_SH" "$SCGKEG_ROOT/scripts/qos_engine.sh" capabilities
diag_run "status" "$SCGKEG_SH" "$SCGKEG_ROOT/scripts/qos_engine.sh" status
# The connectivity test once, with the same targets the engine uses
# (upstream gateway + one reachable client). It only reads, and its
# verdict shows whether a rollback could have fired on this phone.
diag_gw=$(scgkeg_run "$SCGKEG_ROOT/scripts/hotspot.sh" gateway 2>/dev/null || true)
diag_client=$("$SCGKEG_AWK" -F'|' '$3 == "REACHABLE" && ($5 == "" || $5 == "ipv4") { print $1; exit }' "$SCGKEG_DATA_DIR/clients.snapshot" 2>/dev/null || true)
diag_run "connectivity test" "$SCGKEG_SH" "$SCGKEG_ROOT/scripts/connectivity.sh" test "$diag_gw" "$diag_client"
# V2-K: the "limit lost" events are also in the data-file dump above, but a
# named section is what a reader greps for when a limit vanished.
diag_file "limit lost events" "$SCGKEG_DATA_DIR/qos.events"
# Why the IPv6 upload catch-all could not be installed, with the ingress
# filter list at that moment (named so it is the first thing to grep).
diag_file "IPv6 upload install failure" "$SCGKEG_DATA_DIR/qos.upload-ipv6.error"

diag_section "Hardware offload and traffic proof"
diag_run "offload status" "$SCGKEG_SH" "$SCGKEG_ROOT/scripts/offload.sh" status
diag_run "upload probe (last result; run doctor.sh probe-upload for a fresh one)" "$SCGKEG_SH" "$SCGKEG_ROOT/scripts/datapath_probe.sh" show
diag_run "traffic proof (5 s; run it while a limited client downloads)" "$SCGKEG_SH" "$SCGKEG_ROOT/scripts/proof.sh" 5

# ---------------------------------------------------------------------------
# 7. clients (IP and MAC addresses live here)
# ---------------------------------------------------------------------------
diag_section "Hotspot clients"
printf 'Columns: ID|IP|MAC|STATE|INTERFACE|POLICY|QUOTA|LAST_SEEN|TIMER\n' >> "$DIAG_TMP"
diag_run "device records" "$SCGKEG_SH" "$SCGKEG_ROOT/scripts/device_manager.sh" list

# Portal counters are read-only and scoped to the request path. The raw
# client store and HTTP logs are deliberately not exported.
diag_section "Captive portal request path"
if [ -f "$SCGKEG_ROOT/scripts/portal.sh" ]; then
    diag_run "portal state, recent local probes and rule counters" "$SCGKEG_SH" "$SCGKEG_ROOT/scripts/portal.sh" diagnose
    # A failed one-client trial looks identical from the client whichever of
    # its three causes it was. This prints the arm time, the deadline, the
    # armed MAC against the receipt, the rule and its counters, and whether
    # the CGI ever saw a request for the trial address.
    diag_run "one-client trial: what it armed against and what it saw" "$SCGKEG_SH" "$SCGKEG_ROOT/scripts/portal.sh" trial-report
    # The live report above is empty once the trial has been cleared, which is
    # the usual case by the time a bundle is exported: the window is two
    # minutes. The snapshot the trial writes on its way out is the only record
    # left of what it armed against and what the counters said.
    diag_run "one-client trial: the snapshot written before it was cleared" "$SCGKEG_SH" "$SCGKEG_ROOT/scripts/portal.sh" trial-evidence
fi

# The kernel's own view of the redirect, kept next to the module's report:
# when the two disagree, these tables are the truth. Read-only (-S and -L
# never change a rule), and every command is skipped by name when the device
# has no such binary instead of failing the bundle.
#
# DNS rides here because a device that cannot resolve looks exactly like a
# device the gate is blocking, and the two need different answers.
diag_section "Firewall and DNS"
diag_ipt="$SCGKEG_IPTABLES"
for diag_tbl in nat filter raw; do
    diag_try "iptables -t $diag_tbl -S (rules as the kernel lists them)" "$diag_ipt" -t "$diag_tbl" -S
done
diag_try "iptables -t nat -L -vnx (nat packet and byte counters)" "$diag_ipt" -t nat -L -vnx
for diag_key in net.dns1 net.dns2 net.dns3 net.dns4; do
    diag_try "getprop $diag_key (resolver this device was given)" "$SCGKEG_GETPROP" "$diag_key"
done
if [ -r /etc/resolv.conf ]; then
    diag_run "/etc/resolv.conf" "$SCGKEG_CAT" /etc/resolv.conf
else
    printf '\n--- /etc/resolv.conf ---\n(absent on this device)\n' >> "$DIAG_TMP"
fi

# ---------------------------------------------------------------------------
# 8. doctor
# ---------------------------------------------------------------------------
diag_section "Doctor"
diag_run "doctor.sh" "$SCGKEG_SH" "$SCGKEG_ROOT/scripts/doctor.sh"

# ---------------------------------------------------------------------------
# 9. analytics
# ---------------------------------------------------------------------------
diag_section "Analytics"
diag_run "analytics status" "$SCGKEG_SH" "$SCGKEG_ROOT/scripts/analytics.sh" status

# ---------------------------------------------------------------------------
# 10. logs: module log, logcat, dmesg
# ---------------------------------------------------------------------------
diag_section "Module log"
# SCGKEG_LOG_FILE is the module log (scgkeg.log) in a standalone export; the
# supervisor log (service.log) is a separate file. Under the supervisor
# SCGKEG_LOG_FILE already is service.log, so include it only once.
diag_file "module log" "$SCGKEG_LOG_FILE"
if [ "$SCGKEG_LOG_DIR/service.log" != "$SCGKEG_LOG_FILE" ]; then
    diag_file "supervisor log" "$SCGKEG_LOG_DIR/service.log"
fi

diag_section "logcat (tc / hotspot related)"
if diag_has "$SCGKEG_LOGCAT"; then
    { "$SCGKEG_LOGCAT" -d -t 1200 2>/dev/null \
        | "$SCGKEG_GREP" -iE 'scgkeg|qdisc|htb|netd|softap|hotspot|traffic|tc ' || true; } \
        | "$SCGKEG_TAIL" -n "$DIAG_LINES_MAX" >> "$DIAG_TMP" 2>/dev/null
else
    printf '(logcat not available)\n' >> "$DIAG_TMP"
fi

diag_section "dmesg (tc / wlan related)"
if diag_has "$SCGKEG_DMESG"; then
    { "$SCGKEG_DMESG" 2>/dev/null \
        | "$SCGKEG_GREP" -iE 'qdisc|htb|net_sched|sch_|cls_|softap|wlan|cfg80211|scgkeg' || true; } \
        | "$SCGKEG_TAIL" -n "$DIAG_LINES_MAX" >> "$DIAG_TMP" 2>/dev/null
else
    printf '(dmesg not available)\n' >> "$DIAG_TMP"
fi

# ---------------------------------------------------------------------------
# 11. footer
# ---------------------------------------------------------------------------
{
    printf '\n===== End =====\n'
    printf 'Bundle lines: %s\n' "$("$SCGKEG_WC" -l < "$DIAG_TMP" 2>/dev/null | "$SCGKEG_TR" -d ' ')"
} >> "$DIAG_TMP"

if ! diag_scrub_portal_secrets; then
    "$SCGKEG_RM" -f "$DIAG_TMP" "$DIAG_TMP.redacted" "$DIAG_TMP.secrets" 2>/dev/null || true
    printf 'diag_export.sh: could not redact portal registration data; no bundle written\n' >&2
    exit 1
fi

if ! "$SCGKEG_MV" -f "$DIAG_TMP" "$OUT_FILE" 2>/dev/null; then
    printf 'diag_export.sh: cannot write %s\n' "$OUT_FILE" >&2
    exit 1
fi
"$SCGKEG_CHMOD" 0644 "$OUT_FILE" 2>/dev/null || true

scgkeg_log "diagnostic bundle exported (run $STAMP) to $OUT_FILE"

printf 'SCGKEG diagnostic bundle written to:\n%s\n' "$OUT_FILE"
printf 'Send that file for diagnosis. It contains hotspot client IP and MAC addresses.\n'
exit 0
