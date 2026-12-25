#!/system/bin/sh
# SCGKEG — shared runtime helpers
# Author: GEKA (@GEKA_EP)
# Channel: https://t.me/SCGKEG
#
# Sourced by every SCGKEG worker. POSIX-sh / BusyBox-ash compatible.
# Contains no privileged networking actions by itself.

# Resolve the module root without trusting the caller's working directory: a
# service started by the kernel may run with PWD=/, which would make every
# derived path wrong. The root is the directory above the script that sourced
# this file, checked against a real module.prop.
if [ -z "${SCGKEG_ROOT:-}" ]; then
    case "$0" in
        */*) _scgkeg_self_dir=${0%/*} ;;
        *) _scgkeg_self_dir=. ;;
    esac
    SCGKEG_ROOT=${_scgkeg_self_dir%/*}
    [ -n "$SCGKEG_ROOT" ] || SCGKEG_ROOT=.
    unset _scgkeg_self_dir
fi
if [ ! -f "$SCGKEG_ROOT/module.prop" ]; then
    for _scgkeg_candidate in /data/adb/modules/scgkeg /data/adb/modules_update/scgkeg; do
        if [ -f "$_scgkeg_candidate/module.prop" ]; then
            SCGKEG_ROOT=$_scgkeg_candidate
            break
        fi
    done
    unset _scgkeg_candidate
fi

SCGKEG_STATE_DIR="${SCGKEG_STATE_DIR:-/data/adb/ksu/scgkeg}"
SCGKEG_CONFIG_DIR="${SCGKEG_CONFIG_DIR:-$SCGKEG_STATE_DIR/config}"
SCGKEG_DATA_DIR="${SCGKEG_DATA_DIR:-$SCGKEG_STATE_DIR/data}"
SCGKEG_RUN_DIR="${SCGKEG_RUN_DIR:-$SCGKEG_STATE_DIR/run}"
SCGKEG_LOG_DIR="${SCGKEG_LOG_DIR:-$SCGKEG_STATE_DIR/log}"
SCGKEG_LOG_FILE="${SCGKEG_LOG_FILE:-$SCGKEG_LOG_DIR/scgkeg.log}"
# Audit trail: separate file from the diagnostic log, and a much longer memory.
# The debug log rotates by size every few thousand lines and answers "what
# happened in the engine"; the audit trail answers "who changed this limit,
# when, and from where" weeks later, so it keeps one previous generation.
SCGKEG_AUDIT_FILE="${SCGKEG_AUDIT_FILE:-$SCGKEG_DATA_DIR/audit.log}"
SCGKEG_AUDIT_MAX_BYTES="${SCGKEG_AUDIT_MAX_BYTES:-262144}"
SCGKEG_AUDIT_KEEP_LINES="${SCGKEG_AUDIT_KEEP_LINES:-1000}"
# Who asked for the change: cli, webui, timer, schedule or groups. Set by the
# caller that knows; anything that does not set it is a command line call.
SCGKEG_AUDIT_SOURCE="${SCGKEG_AUDIT_SOURCE:-cli}"
SCGKEG_LOCK_DIR="${SCGKEG_LOCK_DIR:-$SCGKEG_RUN_DIR/state.lock}"
SCGKEG_LOG_MAX_BYTES="${SCGKEG_LOG_MAX_BYTES:-524288}"
SCGKEG_LOG_KEEP_LINES="${SCGKEG_LOG_KEEP_LINES:-400}"

KSU_BUSYBOX="${KSU_BUSYBOX:-/data/adb/ksu/bin/busybox}"

# The ROM's tc. Overridable for tests; on the reference device this is
# iproute2-ss171113. See scgkeg_tc_resolve() for the selection order.
SCGKEG_SYSTEM_TC="${SCGKEG_SYSTEM_TC:-/system/bin/tc}"

# Root handle used by SCGKEG on the hotspot interface. Everything this module
# installs lives under this handle, which is what makes ownership verifiable.
SCGKEG_ROOT_HANDLE="${SCGKEG_ROOT_HANDLE:-1:}"
SCGKEG_TOTAL_CLASS="${SCGKEG_TOTAL_CLASS:-1}"
SCGKEG_GLOBAL_CLASS="${SCGKEG_GLOBAL_CLASS:-10}"
# Ceiling of the htb tree when only per-device limits exist: 100 Mbit/s.
# The old 1 Gbit/s ceiling forced a quantum far above one MTU (rate/r2q),
# which the kernel logs as "quantum of class ... is big". 100 Mbit/s is
# still far above the uplink a tethered phone realistically carries (mobile
# data or the phone's own Wi-Fi), so devices without a limit are not
# throttled in practice — but it is a real ceiling: on a genuinely faster
# link an unlimited device in devices-only mode is capped at 100 Mbit/s.
# A global limit is unaffected (it sets its own rate). See also
# SCGKEG_HTB_QUANTUM_BYTES and scgkeg_r2q_for().
SCGKEG_UNLIMITED_KBPS="${SCGKEG_UNLIMITED_KBPS:-100000}"
# Explicit quantum (bytes) written on every htb class this module installs.
# The kernel derives a leaf class quantum as rate/r2q and warns when it is
# under 1000 bytes ("small") or far above one MTU ("big"); one r2q cannot
# satisfy both a 100 Mbit/s total class and a 200 kbit/s device class at
# once, so the class quantum is set explicitly to ~1 MTU instead. When a
# quantum is supplied the kernel uses it verbatim and skips that warning
# check, so leaf classes stay quiet at any rate.
SCGKEG_HTB_QUANTUM_BYTES="${SCGKEG_HTB_QUANTUM_BYTES:-1500}"
# How long a recorded "fq_codel is not supported" stays trusted before the
# engine probes again (a kernel module loaded later, or a new boot, can
# gain fq_codel support). A positive record never ages out.
SCGKEG_FQ_CODEL_REPROBE_SECONDS="${SCGKEG_FQ_CODEL_REPROBE_SECONDS:-86400}"
SCGKEG_DEVICE_MINOR_BASE="${SCGKEG_DEVICE_MINOR_BASE:-100}"
SCGKEG_DEVICE_MINOR_MAX="${SCGKEG_DEVICE_MINOR_MAX:-999}"

# Upload (client -> internet) limits use ingress policing on the hotspot
# interface. How the ingress hook is addressed depends on what owns it:
# Android's shared clsact qdisc takes the bare `ingress` selector, while a
# plain ingress qdisc the module installed itself takes `parent ffff:`.
# `parent ffff:` is rejected with EINVAL on clsact (verified on-device:
# Redmi Note 12 Pro 4G, kernel 4.14.357, tc iproute2-ss171113), while
# `filter ... ingress ...` installs fine. The catch-all filter runs last
# so per-device filters are evaluated first. SCGKEG_INGRESS_PARENT holds
# the resolved selector for one interface (see scgkeg_set_ingress_parent)
# and is expanded unquoted at the call site: one word (`ingress`) or two
# (`parent ffff:`).
SCGKEG_INGRESS_HANDLE="${SCGKEG_INGRESS_HANDLE:-ffff:}"
SCGKEG_INGRESS_PARENT="${SCGKEG_INGRESS_PARENT:-}"
SCGKEG_INGRESS_PRIO_MIN="${SCGKEG_INGRESS_PRIO_MIN:-10}"
SCGKEG_INGRESS_PRIO_MAX="${SCGKEG_INGRESS_PRIO_MAX:-99}"
SCGKEG_INGRESS_GLOBAL_PRIO="${SCGKEG_INGRESS_GLOBAL_PRIO:-999}"
# Priority the doctor probe uses. Outside the module's own slots (10-99,
# 999) and netd's tether-offload programs (2, 3) on the shared clsact hook.
SCGKEG_INGRESS_PROBE_PRIO="${SCGKEG_INGRESS_PROBE_PRIO:-500}"
# Priority the IPv6 capability probe uses. Same reasoning as the ingress
# probe slot: outside the module's own slots, and a probe filter left
# behind by a crash matches only the documentation address below, so it
# can never shape real traffic.
SCGKEG_IPV6_PROBE_PRIO="${SCGKEG_IPV6_PROBE_PRIO:-501}"
# Documentation address (TEST-NET-3, RFC 3849) the IPv6 probe matches.
SCGKEG_IPV6_PROBE_ADDR="${SCGKEG_IPV6_PROBE_ADDR:-2001:db8::1}"

# A single empty discovery cycle is normal right after boot: the access point
# starts a few seconds later. The last good interface is kept this many cycles.
SCGKEG_AP_GRACE_CYCLES="${SCGKEG_AP_GRACE_CYCLES:-3}"

# Root qdiscs that belong to the kernel/Android by default. Replacing one of
# these is normal and safe; replacing anything else is treated as foreign.
SCGKEG_DEFAULT_QDISCS="noqueue pfifo_fast fq_codel fq pfifo mq mqprio"

# Extra directories probed for system tools (audit 7.5): some ROMs keep
# tools in /system/xbin or /vendor/bin instead of /system/bin. Overridable
# so the fallback is testable without those directories existing.
SCGKEG_TOOL_EXTRA_DIRS="${SCGKEG_TOOL_EXTRA_DIRS:-/system/xbin /vendor/bin}"

find_cmd() {
    common_cmd="$1"
    common_fallback="$2"
    common_resolved=$(command -v "$common_cmd" 2>/dev/null || true)
    case "$common_resolved" in
        /*) printf '%s\n' "$common_resolved"; return 0 ;;
    esac
    # BusyBox ash answers `command -v` with the bare applet name ("ip"), which
    # is not a path and fails every later -x check. The explicit path wins.
    if [ -x "$common_fallback" ]; then
        printf '%s\n' "$common_fallback"
        return 0
    fi
    # Not at the usual place: some ROMs keep tools in /system/xbin or
    # /vendor/bin (audit 7.5). Probe those before falling back to BusyBox.
    # shellcheck disable=SC2086 # the directory list is space-separated
    for common_dir in $SCGKEG_TOOL_EXTRA_DIRS; do
        if [ -x "$common_dir/$common_cmd" ]; then
            printf '%s\n' "$common_dir/$common_cmd"
            return 0
        fi
    done
    # Not on PATH and not at the usual place: KernelSU always ships a BusyBox,
    # so use its applet through a tiny wrapper that is a real executable path.
    common_bb="${KSU_BUSYBOX:-/data/adb/ksu/bin/busybox}"
    common_shim_dir="${SCGKEG_RUN_DIR:-/data/adb/ksu/scgkeg/run}/shim"
    if [ -x "$common_bb" ] && "$common_bb" --list 2>/dev/null | grep -qx "$common_cmd"; then
        mkdir -p "$common_shim_dir" 2>/dev/null || true
        if [ ! -x "$common_shim_dir/$common_cmd" ]; then
            common_sh=/system/bin/sh
            [ -x "$common_sh" ] || common_sh=/bin/sh
            printf '#!%s\nexec %s %s "$@"\n' "$common_sh" "$common_bb" "$common_cmd" \
                > "$common_shim_dir/$common_cmd" 2>/dev/null && chmod 0755 "$common_shim_dir/$common_cmd" 2>/dev/null
        fi
        if [ -x "$common_shim_dir/$common_cmd" ]; then
            printf '%s\n' "$common_shim_dir/$common_cmd"
            return 0
        fi
    fi
    printf '%s\n' "$common_fallback"
}

# A command handle is usable when it is an executable path, or a bare name the
# shell can still resolve (BusyBox applet). Every -x check goes through this.
scgkeg_cmd_usable() {
    candidate=${1:-}
    [ -n "$candidate" ] || return 1
    case "$candidate" in
        */*) [ -x "$candidate" ] && return 0; return 1 ;;
    esac
    command -v "$candidate" >/dev/null 2>&1
}

SCGKEG_DATE="${SCGKEG_DATE:-$(find_cmd date /system/bin/date)}"
SCGKEG_AWK="${SCGKEG_AWK:-$(find_cmd awk /system/bin/awk)}"
SCGKEG_SED="${SCGKEG_SED:-$(find_cmd sed /system/bin/sed)}"
SCGKEG_GREP="${SCGKEG_GREP:-$(find_cmd grep /system/bin/grep)}"
SCGKEG_CUT="${SCGKEG_CUT:-$(find_cmd cut /system/bin/cut)}"
SCGKEG_CAT="${SCGKEG_CAT:-$(find_cmd cat /system/bin/cat)}"
SCGKEG_MKDIR="${SCGKEG_MKDIR:-$(find_cmd mkdir /system/bin/mkdir)}"
SCGKEG_MV="${SCGKEG_MV:-$(find_cmd mv /system/bin/mv)}"
SCGKEG_RM="${SCGKEG_RM:-$(find_cmd rm /system/bin/rm)}"
SCGKEG_SLEEP="${SCGKEG_SLEEP:-$(find_cmd sleep /system/bin/sleep)}"
SCGKEG_ID="${SCGKEG_ID:-$(find_cmd id /system/bin/id)}"
SCGKEG_IP="${SCGKEG_IP:-$(find_cmd ip /system/bin/ip)}"
SCGKEG_TAIL="${SCGKEG_TAIL:-$(find_cmd tail /system/bin/tail)}"
SCGKEG_WC="${SCGKEG_WC:-$(find_cmd wc /system/bin/wc)}"
SCGKEG_CHMOD="${SCGKEG_CHMOD:-$(find_cmd chmod /system/bin/chmod)}"
SCGKEG_CMP="${SCGKEG_CMP:-$(find_cmd cmp /system/bin/cmp)}"
SCGKEG_KILL="${SCGKEG_KILL:-$(find_cmd kill /system/bin/kill)}"
# kill is a shell builtin on some systems, so the path lookup can come back
# with something that does not exist. Fall back to the builtin name.
# shellcheck disable=SC2209 # kill is the fallback command name
scgkeg_cmd_usable "$SCGKEG_KILL" || SCGKEG_KILL=kill
SCGKEG_IW="${SCGKEG_IW:-$(find_cmd iw /system/bin/iw)}"
# The tools that used to be called bare (audit §13): tr in 12+ places,
# head, ls/cp in database.sh, uname/getprop in doctor.sh. Resolved the
# same way as the other tools, so a device that lacks one degrades instead
# of misbehaving silently (a missing tr used to empty log-size and counter
# parsing without a word).
SCGKEG_TR="${SCGKEG_TR:-$(find_cmd tr /system/bin/tr)}"
SCGKEG_HEAD="${SCGKEG_HEAD:-$(find_cmd head /system/bin/head)}"
SCGKEG_LS="${SCGKEG_LS:-$(find_cmd ls /system/bin/ls)}"
SCGKEG_CP="${SCGKEG_CP:-$(find_cmd cp /system/bin/cp)}"
SCGKEG_UNAME="${SCGKEG_UNAME:-$(find_cmd uname /system/bin/uname)}"
SCGKEG_GETPROP="${SCGKEG_GETPROP:-$(find_cmd getprop /system/bin/getprop)}"
SCGKEG_DMESG="${SCGKEG_DMESG:-$(find_cmd dmesg /system/bin/dmesg)}"
SCGKEG_LOGCAT="${SCGKEG_LOGCAT:-$(find_cmd logcat /system/bin/logcat)}"
SCGKEG_SETTINGS="${SCGKEG_SETTINGS:-$(find_cmd settings /system/bin/settings)}"

# Every external command the module depends on, as one inventory (audit
# §18). Doctor checks this list instead of a hardcoded subset, so a device
# missing a tool the module actually calls cannot pass doctor unnoticed.
# `tc` is not here: it has its own resolver and its own doctor check
# (check_tc). `ip` and `iw` are not here either: doctor checks `ip`
# separately as required and `iw` as optional. `sh` is the interpreter
# itself, and `getenforce` is informational only.
# shellcheck disable=SC2034 # read by doctor.sh
SCGKEG_DEP_INVENTORY="date awk sed grep cut cat mkdir mv rm sleep id tail wc chmod cmp kill tr head ls cp uname getprop dmesg logcat settings"

# Map an inventory name to the resolved command for it. A `case` mapping,
# not eval: eval with a constructed variable name behaves differently
# across shells (ash vs mksh vs bash, audit 13.9).
scgkeg_dep_cmd() {
    case "${1:-}" in
        date) printf '%s\n' "$SCGKEG_DATE" ;;
        awk) printf '%s\n' "$SCGKEG_AWK" ;;
        sed) printf '%s\n' "$SCGKEG_SED" ;;
        grep) printf '%s\n' "$SCGKEG_GREP" ;;
        cut) printf '%s\n' "$SCGKEG_CUT" ;;
        cat) printf '%s\n' "$SCGKEG_CAT" ;;
        mkdir) printf '%s\n' "$SCGKEG_MKDIR" ;;
        mv) printf '%s\n' "$SCGKEG_MV" ;;
        rm) printf '%s\n' "$SCGKEG_RM" ;;
        sleep) printf '%s\n' "$SCGKEG_SLEEP" ;;
        id) printf '%s\n' "$SCGKEG_ID" ;;
        tail) printf '%s\n' "$SCGKEG_TAIL" ;;
        wc) printf '%s\n' "$SCGKEG_WC" ;;
        chmod) printf '%s\n' "$SCGKEG_CHMOD" ;;
        cmp) printf '%s\n' "$SCGKEG_CMP" ;;
        kill) printf '%s\n' "$SCGKEG_KILL" ;;
        tr) printf '%s\n' "$SCGKEG_TR" ;;
        head) printf '%s\n' "$SCGKEG_HEAD" ;;
        ls) printf '%s\n' "$SCGKEG_LS" ;;
        cp) printf '%s\n' "$SCGKEG_CP" ;;
        uname) printf '%s\n' "$SCGKEG_UNAME" ;;
        getprop) printf '%s\n' "$SCGKEG_GETPROP" ;;
        dmesg) printf '%s\n' "$SCGKEG_DMESG" ;;
        logcat) printf '%s\n' "$SCGKEG_LOGCAT" ;;
        settings) printf '%s\n' "$SCGKEG_SETTINGS" ;;
        *) return 1 ;;
    esac
}
SCGKEG_SORT="${SCGKEG_SORT:-$(find_cmd sort /system/bin/sort)}"
# Used only to verify the bundled tc against bin/tc.sha256; a missing tool
# means the checksum cannot be checked here, never a silent pass.
SCGKEG_SHA256SUM="${SCGKEG_SHA256SUM:-$(find_cmd sha256sum /system/bin/sha256sum)}"
SCGKEG_STAT="${SCGKEG_STAT:-$(find_cmd stat /system/bin/stat)}"
SCGKEG_LS="${SCGKEG_LS:-$(find_cmd ls /system/bin/ls)}"

# scgkeg_file_mode FILE — print the octal mode of FILE (e.g. 755), or print
# nothing and return 1 when the mode cannot be read. stat -c %a first (GNU
# and BusyBox both support it); `ls -ld` permission-string parsing as the
# fallback for a system without stat. Used by the doctor file-mode checks
# (V2-I); the boot repair in post-fs-data.sh chmods unconditionally instead,
# so it does not need this helper.
scgkeg_file_mode() {
    mode_file=${1:-}
    [ -n "$mode_file" ] && [ -e "$mode_file" ] || return 1
    if scgkeg_cmd_usable "$SCGKEG_STAT"; then
        mode_out=$("$SCGKEG_STAT" -c %a "$mode_file" 2>/dev/null || true)
        case "$mode_out" in
            ''|*[!0-7]*) ;;
            *) printf '%s\n' "$mode_out"; return 0 ;;
        esac
    fi
    if scgkeg_cmd_usable "$SCGKEG_LS"; then
        mode_perm=$("$SCGKEG_LS" -ld "$mode_file" 2>/dev/null | "$SCGKEG_AWK" '{ print $1 }' 2>/dev/null || true)
        case "$mode_perm" in
            ??????????)
                # Drop the file-type character; fold setuid/setgid/sticky
                # into the plain exec bit they stand for, then convert each
                # rwx triplet to its octal digit.
                mode_perm=$(printf '%s' "$mode_perm" | "$SCGKEG_SED" 's/s/x/g; s/S/-/g; s/t/x/g; s/T/-/g' 2>/dev/null || true)
                mode_octal=$(printf '%s' "$mode_perm" | "$SCGKEG_AWK" '{
                    s = substr($0, 2)
                    out = ""
                    for (g = 0; g < 3; g++) {
                        v = 0
                        if (substr(s, g*3+1, 1) == "r") v += 4
                        if (substr(s, g*3+2, 1) == "w") v += 2
                        if (substr(s, g*3+3, 1) == "x") v += 1
                        out = out v
                    }
                    print out
                }' 2>/dev/null || true)
                case "$mode_octal" in
                    ???) printf '%s\n' "$mode_octal"; return 0 ;;
                esac
                ;;
        esac
    fi
    return 1
}
# Detacher for the timer waker (timers.sh): `nohup` if present, else the bare
# name, in which case the spawn falls back to a plain background launch.
SCGKEG_NOHUP="${SCGKEG_NOHUP:-$(find_cmd nohup nohup)}"

scgkeg_init_state() {
    "$SCGKEG_MKDIR" -p "$SCGKEG_CONFIG_DIR" "$SCGKEG_DATA_DIR" \
        "$SCGKEG_RUN_DIR" "$SCGKEG_LOG_DIR" 2>/dev/null || return 1
    [ -f "$SCGKEG_LOG_FILE" ] || : > "$SCGKEG_LOG_FILE" 2>/dev/null || return 1
    "$SCGKEG_CHMOD" 0700 "$SCGKEG_STATE_DIR" "$SCGKEG_CONFIG_DIR" "$SCGKEG_DATA_DIR" \
        "$SCGKEG_RUN_DIR" "$SCGKEG_LOG_DIR" 2>/dev/null || true
    "$SCGKEG_CHMOD" 0600 "$SCGKEG_LOG_FILE" 2>/dev/null || true
    return 0
}

# Keep the log bounded. Android has no logrotate, and a supervisor that logs
# every cycle would otherwise fill /data over weeks.
scgkeg_rotate_log() {
    [ -f "$SCGKEG_LOG_FILE" ] || return 0
    size=$("$SCGKEG_WC" -c < "$SCGKEG_LOG_FILE" 2>/dev/null | "$SCGKEG_TR" -d ' ')
    case "$size" in ''|*[!0-9]*) return 0 ;; esac
    [ "$size" -gt "$SCGKEG_LOG_MAX_BYTES" ] || return 0
    "$SCGKEG_TAIL" -n "$SCGKEG_LOG_KEEP_LINES" "$SCGKEG_LOG_FILE" > "$SCGKEG_LOG_FILE.cut" 2>/dev/null || return 0
    "$SCGKEG_MV" -f "$SCGKEG_LOG_FILE.cut" "$SCGKEG_LOG_FILE" 2>/dev/null || true
    return 0
}

scgkeg_log() {
    # Time base (C-C12): all timestamps are UTC, all day boundaries are UTC
    # (see docs/ARCHITECTURE.md "Time base"). `date -u` is supported by
    # toybox, GNU and BusyBox date. Local time used to be logged here while
    # scgkeg_epoch_ymd() and analytics today() disagreed near midnight.
    scgkeg_init_state >/dev/null 2>&1 || true
    printf '[%s] %s\n' "$("$SCGKEG_DATE" -u '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" "$*" \
        >> "$SCGKEG_LOG_FILE" 2>/dev/null || true
    scgkeg_rotate_log
}

# Rotate the audit trail: keep the last AUDIT_KEEP_LINES of the live file as
# one previous generation and start the live file empty. Bounded on both sides,
# nothing is rewritten in place, and no line is lost at the moment of rotation.
scgkeg_rotate_audit() {
    [ -f "$SCGKEG_AUDIT_FILE" ] || return 0
    _audit_size=$("$SCGKEG_WC" -c < "$SCGKEG_AUDIT_FILE" 2>/dev/null | "$SCGKEG_TR" -d ' ')
    case "$_audit_size" in ''|*[!0-9]*) return 0 ;; esac
    [ "$_audit_size" -gt "$SCGKEG_AUDIT_MAX_BYTES" ] || return 0
    "$SCGKEG_TAIL" -n "$SCGKEG_AUDIT_KEEP_LINES" "$SCGKEG_AUDIT_FILE" \
        > "$SCGKEG_AUDIT_FILE.cut" 2>/dev/null || return 0
    "$SCGKEG_MV" -f "$SCGKEG_AUDIT_FILE.cut" "$SCGKEG_AUDIT_FILE.1" 2>/dev/null || return 0
    : > "$SCGKEG_AUDIT_FILE" 2>/dev/null || true
    "$SCGKEG_CHMOD" 0600 "$SCGKEG_AUDIT_FILE" "$SCGKEG_AUDIT_FILE.1" 2>/dev/null || true
    return 0
}

# Write one audit record. $1 is a dotted action name, the rest is detail.
# Fields are separated by ' | ' so the reader can split them; a newline or a
# pipe inside the detail would break that, so both are flattened here.
# Never fails the command that called it: an audit write that cannot happen
# must not turn a successful limit change into an error.
scgkeg_audit() {
    _audit_action="${1:-}"
    [ -n "$_audit_action" ] || return 0
    [ $# -gt 0 ] && shift
    scgkeg_init_state >/dev/null 2>&1 || true
    _audit_detail=$(printf '%s' "$*" | "$SCGKEG_TR" '\n\r|' '  /' 2>/dev/null)
    printf '[%s] %s | %s | %s\n' \
        "$("$SCGKEG_DATE" -u '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" \
        "${SCGKEG_AUDIT_SOURCE:-cli}" "$_audit_action" "$_audit_detail" \
        >> "$SCGKEG_AUDIT_FILE" 2>/dev/null || return 0
    "$SCGKEG_CHMOD" 0600 "$SCGKEG_AUDIT_FILE" 2>/dev/null || true
    scgkeg_rotate_audit
    return 0
}

scgkeg_warn() {
    scgkeg_log "WARNING: $*"
}

scgkeg_error() {
    scgkeg_log "ERROR: $*"
    return 1
}

scgkeg_require_root() {
    if [ "$("$SCGKEG_ID" -u 2>/dev/null)" != "0" ]; then
        scgkeg_error "root privileges are required"
        return 1
    fi
    return 0
}

scgkeg_trim() {
    printf '%s\n' "${1:-}" | "$SCGKEG_SED" -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

scgkeg_valid_uint() {
    case "${1:-}" in
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

# Read a KEY=value entry without eval, so stored values can never become code.
scgkeg_get_config() {
    config_file="$1"
    config_key="$2"
    [ -f "$config_file" ] || return 1
    "$SCGKEG_SED" -n "s/^${config_key}=//p" "$config_file" 2>/dev/null | "$SCGKEG_SED" -n '1p'
}

scgkeg_set_config() {
    config_file="$1"
    config_key="$2"
    config_value="$3"
    temp="${config_file}.new.$$"
    if [ -f "$config_file" ]; then
        "$SCGKEG_AWK" -F'=' -v key="$config_key" '$1 != key' "$config_file" > "$temp" 2>/dev/null || return 1
    else
        : > "$temp" || return 1
    fi
    printf '%s=%s\n' "$config_key" "$config_value" >> "$temp" || return 1
    "$SCGKEG_CHMOD" 0600 "$temp" 2>/dev/null || true
    "$SCGKEG_MV" -f "$temp" "$config_file" 2>/dev/null
}

scgkeg_atomic_write() {
    target="$1"
    shift
    temp="${target}.new.$$"
    printf '%s\n' "$*" > "$temp" 2>/dev/null || { "$SCGKEG_RM" -f "$temp" 2>/dev/null; return 1; }
    "$SCGKEG_CHMOD" 0600 "$temp" 2>/dev/null || true
    "$SCGKEG_MV" -f "$temp" "$target" 2>/dev/null
}

# Rates: plain numbers and K/k mean kilobits/s, M/m means 1024 kbit/s, and a
# decimal is allowed (1.5M = 1536). Returns integer kbit/s.
scgkeg_rate_kbps() {
    rate=$(scgkeg_trim "${1:-}")
    [ -n "$rate" ] || return 1
    number=$rate
    multiplier=1
    case "$rate" in
        *[Mm]) number=${rate%?}; multiplier=1024 ;;
        *[Kk]) number=${rate%?}; multiplier=1 ;;
    esac
    case "$number" in
        ''|.|*[!0-9.]*|*.*.*) return 1 ;;
    esac
    kbps=$("$SCGKEG_AWK" -v n="$number" -v m="$multiplier" \
        'BEGIN { printf "%d", (n * m) + 0.5 }' 2>/dev/null)
    scgkeg_valid_uint "$kbps" || return 1
    [ "$kbps" -gt 0 ] 2>/dev/null || return 1
    [ "$kbps" -le 100000000 ] 2>/dev/null || return 1
    printf '%s\n' "$kbps"
}

scgkeg_valid_iface() {
    case "${1:-}" in
        ''|*[!A-Za-z0-9_.:-]*) return 1 ;;
        *) return 0 ;;
    esac
}

scgkeg_valid_ipv4() {
    case "${1:-}" in
        ''|*[!0-9.]*) return 1 ;;
        *.*.*.*.*) return 1 ;;
    esac
    printf '%s\n' "$1" | "$SCGKEG_AWK" -F. '
        NF == 4 { for (i = 1; i <= 4; i++) if ($i !~ /^[0-9]+$/ || $i > 255) exit 1; exit 0 }
        { exit 1 }' 2>/dev/null
}

# Workers call each other through this helper instead of executing the script
# directly, so a missing exec bit or a shell without the Android shebang cannot
# break the chain.
SCGKEG_SH="${SCGKEG_SH:-/system/bin/sh}"
scgkeg_run() {
    script="$1"
    shift
    [ -f "$script" ] || return 127
    "$SCGKEG_SH" "$script" "$@"
}

scgkeg_now() {
    "$SCGKEG_DATE" +%s 2>/dev/null
}

scgkeg_sleep() {
    "$SCGKEG_SLEEP" "${1:-1}" 2>/dev/null || true
}

scgkeg_iface_exists() {
    iface="${1:-}"
    scgkeg_valid_iface "$iface" || return 1
    "$SCGKEG_IP" link show dev "$iface" >/dev/null 2>&1
}

# Resolve the traffic-control binary once per process.
#   SCGKEG_TC_CMD    command string (may contain a space, e.g. busybox tc)
#   SCGKEG_TC_KIND   iproute2 | busybox
#   SCGKEG_TC_HTB    1 when htb classes and u32 filters are supported
#   SCGKEG_TC_SOURCE env | system | bundled | busybox | path
#
# Selection order: an explicit SCGKEG_TC override first (tests and manual
# debugging), then the ROM's /system/bin/tc when it exists — on the reference
# device that is iproute2, and a system binary that is kept current by the
# ROM must win over a bundled copy that can go stale. The bundled
# $SCGKEG_ROOT/bin/tc is a FALLBACK for phones whose ROM ships no usable
# iproute2 tc, not a replacement for the system one. KernelSU BusyBox tc
# and PATH tc follow, in that order.
#
# BusyBox's tc applet only implements a subset (pfifo/tbf/sfq and friends); it
# has no htb class support and no u32 match, so per-device shaping requires a
# real iproute2 tc. A static tc can be dropped into the module's bin/ folder.
# See bin/README.md: no verified bundled binary ships yet, and a fully
# static tc cannot load qdisc plugins at all — the bundled form is a dynamic
# build with its q_*.so / f_*.so plugins next to it.
scgkeg_tc_resolve() {
    [ -n "${SCGKEG_TC_RESOLVED:-}" ] && return 0
    SCGKEG_TC_RESOLVED=1
    SCGKEG_TC_CMD=""
    SCGKEG_TC_KIND=""
    SCGKEG_TC_HTB=0
    # shellcheck disable=SC2034 # read by qos_engine.sh capabilities and doctor.sh
    SCGKEG_TC_SOURCE=""

    if [ -n "${SCGKEG_TC:-}" ] && [ -x "${SCGKEG_TC}" ]; then
        SCGKEG_TC_CMD="$SCGKEG_TC"
        SCGKEG_TC_SOURCE="env"
    elif [ -x "$SCGKEG_SYSTEM_TC" ]; then
        SCGKEG_TC_CMD="$SCGKEG_SYSTEM_TC"
        SCGKEG_TC_SOURCE="system"
    elif [ -x "$SCGKEG_ROOT/bin/tc" ] && "$SCGKEG_ROOT/bin/tc" -V >/dev/null 2>&1; then
    # A bundled tc is only "resolved" when it actually runs: a
    # wrong-architecture binary would otherwise be picked up here and
    # then fail every call with "cannot execute binary file" (audit
    # 7.11). On failure fall through to the next candidate.
    SCGKEG_TC_CMD="$SCGKEG_ROOT/bin/tc"
    SCGKEG_TC_SOURCE="bundled"
    elif [ -x "$KSU_BUSYBOX" ] && "$KSU_BUSYBOX" --list 2>/dev/null | "$SCGKEG_GREP" -qx tc; then
        SCGKEG_TC_CMD="$KSU_BUSYBOX tc"
        SCGKEG_TC_SOURCE="busybox"
    elif command -v tc >/dev/null 2>&1; then
        SCGKEG_TC_CMD=$(command -v tc)
        # shellcheck disable=SC2034 # read by qos_engine.sh capabilities and doctor.sh
        SCGKEG_TC_SOURCE="path"
    fi

    [ -n "$SCGKEG_TC_CMD" ] || return 1

    # shellcheck disable=SC2034 # read by qos_engine.sh
    case "$SCGKEG_TC_CMD" in
        *busybox*) SCGKEG_TC_KIND=busybox; SCGKEG_TC_HTB=0 ;;
        *) SCGKEG_TC_KIND=iproute2; SCGKEG_TC_HTB=1 ;;
    esac
    [ "${SCGKEG_TC_HTB_OVERRIDE:-}" = "1" ] && SCGKEG_TC_HTB=1
    # shellcheck disable=SC2034 # read by qos_engine.sh
    [ "${SCGKEG_TC_HTB_OVERRIDE:-}" = "0" ] && SCGKEG_TC_HTB=0
    return 0
}

# Hex SHA-256 of a file, or failure when the file is missing, the tool is
# unusable, or the output is not a 64-digit hex digest. Never prints a
# partial or unvalidated value.
scgkeg_sha256_file() {
    [ -f "${1:-}" ] || return 1
    scgkeg_cmd_usable "$SCGKEG_SHA256SUM" || return 1
    sha_out=$("$SCGKEG_SHA256SUM" "$1" 2>/dev/null) || return 1
    sha_hash=${sha_out%% *}
    case "$sha_hash" in *[!0-9a-f]*) return 1 ;; esac
    [ "${#sha_hash}" -eq 64 ] || return 1
    printf '%s\n' "$sha_hash"
}

# The checksum a bundled tc must match, from bin/tc.sha256 (first field,
# validated as 64 lowercase hex digits). Fails when the record is missing
# or malformed: a missing or malformed record means "no usable record",
# never "verified".
scgkeg_bundled_tc_sha() {
    bundled_record="$SCGKEG_ROOT/bin/tc.sha256"
    [ -f "$bundled_record" ] || return 1
    IFS=' ' read -r bundled_hash _bundled_rest < "$bundled_record" 2>/dev/null || true
    case "$bundled_hash" in *[!0-9a-f]*) return 1 ;; esac
    [ "${#bundled_hash}" -eq 64 ] || return 1
    printf '%s\n' "$bundled_hash"
}

# Status of the bundled tc slot, as one word plus optional fields:
#   absent                        no bin/tc
#   verified <sha256>             bin/tc matches bin/tc.sha256
#   mismatch <actual> <expected>  bin/tc does not match the record
#   unverified                    bin/tc present, no usable checksum record
#   unchecked                     bin/tc + record present, no sha256sum tool
# The doctor and the test suite read this; the resolver does not consult
# it, so a checksum failure is reported, not silently worked around.
scgkeg_bundled_tc_status() {
    bundled_bin="$SCGKEG_ROOT/bin/tc"
    [ -x "$bundled_bin" ] || { printf 'absent\n'; return 0; }
    bundled_expected=$(scgkeg_bundled_tc_sha) || { printf 'unverified\n'; return 0; }
    bundled_actual=$(scgkeg_sha256_file "$bundled_bin") || { printf 'unchecked\n'; return 0; }
    if [ "$bundled_actual" = "$bundled_expected" ]; then
        printf 'verified %s\n' "$bundled_actual"
    else
        printf 'mismatch %s %s\n' "$bundled_actual" "$bundled_expected"
    fi
    return 0
}

# Intentionally unquoted: the command may be "busybox tc".
scgkeg_tc() {
    scgkeg_tc_resolve || return 127
    # The bundled tc is a dynamic build whose qdisc/filter plugins are
    # .so files shipped next to it (bin/q_htb.so, bin/f_u32.so, ...).
    # iproute2 looks for them in its compiled-in LIBDIR unless TC_LIB_DIR
    # points elsewhere (tc/tc_util.c: get_tc_lib), and /usr/lib/tc does
    # not exist on Android — without this the bundled tc starts but
    # cannot display or change any qdisc. An explicitly set TC_LIB_DIR
    # is respected: the caller may point the plugins elsewhere.
    if [ "$SCGKEG_TC_CMD" = "$SCGKEG_ROOT/bin/tc" ] && [ -z "${TC_LIB_DIR:-}" ]; then
        TC_LIB_DIR="$SCGKEG_ROOT/bin"
        export TC_LIB_DIR
    fi
    $SCGKEG_TC_CMD "$@"
}

scgkeg_tc_ready() {
    scgkeg_tc_resolve || return 1
    scgkeg_tc qdisc show >/dev/null 2>&1
}

# Android attaches a clsact qdisc (also handle ffff:) to Wi-Fi interfaces. It
# provides the same ingress hook, so its presence means "an ingress hook already
# exists" and the module must attach filters to it instead of adding one.
ingress_present() (
    iface="${1:-}"
    scgkeg_valid_iface "$iface" || return 1
    scgkeg_tc qdisc show dev "$iface" 2>/dev/null | "$SCGKEG_GREP" -Eq 'qdisc (ingress|clsact)'
)

# clsact is Android's, not ours: it is shared with netd and must never be
# deleted by this module.
ingress_shared() (
    iface="${1:-}"
    scgkeg_valid_iface "$iface" || return 1
    scgkeg_tc qdisc show dev "$iface" 2>/dev/null | "$SCGKEG_GREP" -q 'qdisc clsact'
)

# Resolve how tc filter commands address the ingress hook on IFACE and store
# the result in SCGKEG_INGRESS_PARENT for the call site: the bare `ingress`
# selector when the hook is Android's shared clsact, `parent ffff:` when it
# is a plain ingress qdisc. Call this before every ingress filter command;
# the hook can change (netd re-attaches clsact) between commands.
scgkeg_set_ingress_parent() {
    if ingress_shared "$1" 2>/dev/null; then
        SCGKEG_INGRESS_PARENT="ingress"
    else
        SCGKEG_INGRESS_PARENT="parent ffff:"
    fi
}

# Delete one police filter at PRIO on IFACE with the same selector the filter
# was installed with. On a shared clsact the device-verified form is
# `tc filter del dev IF ingress pref N` (no `u32`, `pref`); a plain ingress
# qdisc keeps the old `parent ffff: prio N u32` form. Deleting a filter that
# is already gone is the caller's problem: the kernel answers EINVAL and the
# caller decides whether that is an error (removal path) or expected (cleanup).
# The optional third argument names the protocol (default `ip`): a device
# with two IPv6 addresses has two police nodes at one prio, and the IPv6
# catch-all shares prio 999 with the IPv4 one, so an IPv6 delete must name
# its protocol or it deletes (or misses) the wrong node.
scgkeg_ingress_del() (
    iface="$1"
    prio="$2"
    proto="${3:-ip}"
    if ingress_shared "$iface" 2>/dev/null; then
        if [ "$proto" = "ipv6" ]; then
            scgkeg_tc filter del dev "$iface" ingress protocol ipv6 pref "$prio"
        else
            scgkeg_tc filter del dev "$iface" ingress pref "$prio"
        fi
    else
        if [ "$proto" = "ipv6" ]; then
            scgkeg_tc filter del dev "$iface" parent "$SCGKEG_INGRESS_HANDLE" protocol ipv6 prio "$prio" u32
        else
            scgkeg_tc filter del dev "$iface" parent "$SCGKEG_INGRESS_HANDLE" prio "$prio" u32
        fi
    fi
)

# Delete every police node at PRIO on IFACE (both protocols) and verify
# none remains. Loops because one pref-scoped delete may remove only one
# node on some kernels; bounded so a stuck delete cannot spin forever.
# Returns 0 when the pref is empty, 1 otherwise. Used when an apply has
# to undo its own install (3.5) — never for foreign filters: callers only
# pass a pref this apply just installed.
scgkeg_ingress_del_pref() (
    iface="$1"; prio="$2"
    attempts=0
    while [ "$attempts" -lt 3 ]; do
        scgkeg_ingress_del "$iface" "$prio" 2>/dev/null || true
        scgkeg_ingress_del "$iface" "$prio" ipv6 2>/dev/null || true
        [ "$(scgkeg_ingress_police_count "$iface" "$prio" ip 2>/dev/null || echo 1)" = "0" ] && \
        [ "$(scgkeg_ingress_police_count "$iface" "$prio" ipv6 2>/dev/null || echo 1)" = "0" ] && return 0
        attempts=$((attempts + 1))
    done
    return 1
)

# Delete one IPv6 filter by address. The delete names the protocol and the
# match, never just the pref: a device with two IPv6 addresses has two nodes
# at one pref, and a pref-scoped delete would remove the sibling too.
# Whether the real kernel's pref-scoped del removes both protocols is
# unestablished (feasibility Q3), so no engine path relies on it.
scgkeg_egress_v6_del() (
    iface="$1"
    prio="$2"
    address="$3"
    scgkeg_valid_iface "$iface" || return 1
    scgkeg_valid_uint "$prio" || return 1
    scgkeg_tc filter del dev "$iface" parent "$SCGKEG_ROOT_HANDLE" protocol ipv6 prio "$prio" u32 match ip6 dst "$address"/128 2>/dev/null || true
)

# Delete one IPv4 filter by address. Same reasoning as the v6 delete below:
# the delete names the protocol and the match, never just the pref. Whether a
# pref-scoped `filter del` takes both protocols is unestablished on real
# kernels (feasibility Q3), so a repair that used it would delete the
# device's IPv6 siblings — and empty the pref for a moment — on every cycle.
scgkeg_ingress_v4_del() (
    iface="$1"
    prio="$2"
    address="$3"
    scgkeg_valid_iface "$iface" || return 1
    scgkeg_valid_uint "$prio" || return 1
    scgkeg_valid_ipv4 "$address" || return 1
    scgkeg_set_ingress_parent "$iface"
    # shellcheck disable=SC2086
    scgkeg_tc filter del dev "$iface" $SCGKEG_INGRESS_PARENT protocol ip pref "$prio" u32 match ip src "$address"/32 2>/dev/null || true
)

scgkeg_ingress_v6_del() (
    iface="$1"
    prio="$2"
    address="$3"
    scgkeg_valid_iface "$iface" || return 1
    scgkeg_valid_uint "$prio" || return 1
    scgkeg_set_ingress_parent "$iface"
    # shellcheck disable=SC2086
    scgkeg_tc filter del dev "$iface" $SCGKEG_INGRESS_PARENT protocol ipv6 pref "$prio" u32 match ip6 src "$address"/128 2>/dev/null || true
)

# First word after "qdisc" on the root line, e.g. fq_codel / htb / noqueue.
scgkeg_root_qdisc_kind() {
    iface="${1:-}"
    scgkeg_valid_iface "$iface" || return 1
    scgkeg_tc qdisc show dev "$iface" 2>/dev/null | "$SCGKEG_AWK" '
        NR == 1 { for (i = 1; i <= NF; i++) if ($i == "qdisc") { print $(i + 1); exit } }'
}

scgkeg_root_handle() {
    iface="${1:-}"
    scgkeg_valid_iface "$iface" || return 1
    scgkeg_tc qdisc show dev "$iface" 2>/dev/null | "$SCGKEG_AWK" '
        NR == 1 { for (i = 1; i <= NF; i++) if ($i == "qdisc") { print $(i + 2); exit } }'
}

scgkeg_is_default_qdisc() {
    case "${1:-}" in
        '') return 1 ;;
    esac
    for known in $SCGKEG_DEFAULT_QDISCS; do
        [ "$1" = "$known" ] && return 0
    done
    return 1
}

# Calendar day (UTC, YYYY-MM-DD) of an epoch, by arithmetic: Android's toybox
# date has no portable epoch-to-day option. Uses $SCGKEG_AWK (the resolved
# awk), not a bare `awk`: on a phone the command may only exist through the
# KernelSU BusyBox shim, and a bare name would miss it.
scgkeg_epoch_ymd() {
    "$SCGKEG_AWK" -v t="${1:-0}" 'BEGIN {
        z = int(t / 86400) + 719468
        era = int(z / 146097); doe = z - era * 146097
        yoe = int((doe - int(doe / 1460) + int(doe / 36524) - int(doe / 146096)) / 365)
        y = yoe + era * 400
        doy = doe - (365 * yoe + int(yoe / 4) - int(yoe / 100))
        mp = int((5 * doy + 2) / 153)
        d = doy - int((153 * mp + 2) / 5) + 1
        m = mp < 10 ? mp + 3 : mp - 9
        if (m <= 2) y++
        printf "%04d-%02d-%02d\n", y, m, d }'
}

# Burst for HTB classes, sized for roughly 24 ms of traffic (kbps * 3
# bytes), clamped to sane bounds. The floor is one full-size packet
# (1500 bytes, one MTU), not 3000: a 1 kbit/s soft-block with a 3000-byte
# burst could pass 24 kbit in a single burst, so a short transfer ran at
# full speed before the bucket refilled. A 1500-byte floor still lets one
# MTU-sized packet through — a smaller floor would drop a full-size packet
# for exceeding the burst alone — while the average rate over any longer
# window is still the configured rate, because the bucket refills at that
# rate. Normal rates are unchanged in practice: 256 kbit/s gives 1500
# bytes (~47 ms of traffic), 1 Mbit/s gives 3072. Police filters and the
# TBF root do NOT use this function — see scgkeg_police_burst_bytes().
scgkeg_burst_bytes() {
    kbps="${1:-0}"
    burst=$((kbps * 3))
    [ "$burst" -lt 1500 ] && burst=1500
    [ "$burst" -gt 2000000 ] && burst=2000000
    printf '%s\n' "$burst"
}

# Burst for police filters and the TBF root. Same formula (kbps * 3 bytes),
# but the floor is 3000 bytes, not one MTU: police and TBF drop or delay
# packets that exceed the burst, so a bucket below ~2 MTU breaks full-size
# packets on an otherwise idle link. Soft-block is an HTB class, so its
# burst still comes from scgkeg_burst_bytes() above.
scgkeg_police_burst_bytes() {
    kbps="${1:-0}"
    burst=$((kbps * 3))
    [ "$burst" -lt 3000 ] && burst=3000
    [ "$burst" -gt 2000000 ] && burst=2000000
    printf '%s\n' "$burst"
}

# The MAC address currently using IP, from the engine's binding file first
# (a device with a limit is bound there) and the neighbour snapshot second
# (REACHABLE beats STALE, like bind_ip_for_mac in qos_engine.sh). The quota
# and timer subsystems need it to translate an IP-keyed limit into the
# MAC-keyed quota record. Prints the lowercase MAC, or nothing.
scgkeg_mac_for_ip() {
    mac_ip="${1:-}"
    scgkeg_valid_ipv4 "$mac_ip" || return 1
    if [ -f "$SCGKEG_DATA_DIR/device.bind" ]; then
        mac=$("$SCGKEG_AWK" -F'|' -v ip="$mac_ip" '$4 == ip { print tolower($2); exit }' "$SCGKEG_DATA_DIR/device.bind" 2>/dev/null)
        [ -n "$mac" ] && { printf '%s\n' "$mac"; return 0; }
    fi
    [ -f "$SCGKEG_DATA_DIR/clients.snapshot" ] || return 1
    "$SCGKEG_AWK" -F'|' -v ip="$mac_ip" '
        $1 == ip && ($5 == "" || $5 == "ipv4") && $3 != "FAILED" && $3 != "INCOMPLETE" && tolower($2) ~ /^[0-9a-f][0-9a-f](:[0-9a-f][0-9a-f])+$/ {
            r = ($3 == "REACHABLE") ? 4 : ($3 == "DELAY") ? 3 : ($3 == "PROBE") ? 2 : 1
            if (r > best) { best = r; mac = tolower($2) }
        }
        END { if (mac != "") print mac; else exit 1 }' "$SCGKEG_DATA_DIR/clients.snapshot" 2>/dev/null
}

# A MAC address is six hex pairs separated by colons. No interval regex:
# some old awks and greps do not support {n}, so the shape is a case
# pattern (exactly 17 characters, colons at fixed positions) plus a
# character-class check.
scgkeg_valid_mac() {
    case "${1:-}" in
        ??:??:??:??:??:??) : ;;
        *) return 1 ;;
    esac
    case "$1" in
        :*|*::*|*:|*[!0-9a-fA-F:]*) return 1 ;;
    esac
    return 0
}

# --- Timers ----------------------------------------------------------------
# Records live in data/timers.conf as scope|key|expires_epoch|action|previous.
# The expiry is an absolute epoch, so a reboot or a restart never restarts or
# extends a timer: an expired record is simply handled on the next tick.
scgkeg_timers_file() {
    printf '%s\n' "$SCGKEG_DATA_DIR/timers.conf"
}

# 30s, 10m, 2h, 1d. A bare number means minutes. Output: seconds (1s..30d).
scgkeg_duration_seconds() {
    text="${1:-}"
    case "$text" in
        ''|*[!0-9smhdSMHD]*) return 1 ;;
    esac
    number=$(printf '%s' "$text" | "$SCGKEG_SED" 's/[^0-9].*$//')
    unit=$(printf '%s' "$text" | "$SCGKEG_SED" 's/^[0-9]*//' | "$SCGKEG_TR" 'SMHD' 'smhd')
    scgkeg_valid_uint "$number" || return 1
    case "$unit" in
        s) mult=1 ;;
        ''|m) mult=60 ;;
        h) mult=3600 ;;
        d) mult=86400 ;;
        *) return 1 ;;
    esac
    [ "$number" -gt 0 ] 2>/dev/null || return 1
    seconds=$((number * mult))
    [ "$seconds" -le 2592000 ] || return 1
    printf '%s\n' "$seconds"
}

# Remove the record for one scope/key (a no-op when there is none).
#
# Locking: the timer file is shared state. Callers that already hold the
# state lock (timers.sh dispatch, qos_engine.sh dispatch) inherit
# SCGKEG_LOCK_HELD=1, so the take below is a no-op for them — including a
# qos() child and a pipeline subshell, which inherit the flag. A caller with
# no lock takes one for this single update and releases it again, so the
# lock is never left behind by this helper itself.
scgkeg_timer_drop() {
    _drop_took=0
    if [ "${SCGKEG_LOCK_HELD:-}" != "1" ]; then
        scgkeg_lock_take 2>/dev/null || return 1
        _drop_took=1
    fi
    _drop_rc=0
    file=$(scgkeg_timers_file)
    if [ -f "$file" ]; then
        if ! "$SCGKEG_AWK" -F'|' -v s="$1" -v k="$2" '!($1 == s && $2 == k)' "$file" > "$file.new" 2>/dev/null; then
            "$SCGKEG_RM" -f "$file.new" 2>/dev/null
            _drop_rc=1
        elif ! "$SCGKEG_MV" -f "$file.new" "$file" 2>/dev/null; then
            _drop_rc=1
        else
            [ -s "$file" ] || "$SCGKEG_RM" -f "$file" 2>/dev/null
        fi
    fi
    [ "$_drop_took" = "1" ] && scgkeg_lock_release
    return "$_drop_rc"
}

# A manual change cancels the timer that would later overwrite it. The timer
# script sets SCGKEG_TIMER_INTERNAL for its own calls.
scgkeg_timer_cancel_manual() {
    [ "${SCGKEG_TIMER_INTERNAL:-0}" = "1" ] && return 0
    scgkeg_timer_drop "$1" "$2" || true
}

# A device limit follows the device: the timer of a moved limit keeps running.
# Locking is the same as scgkeg_timer_drop: a no-op when the caller already
# holds the lock, otherwise a take-and-release around this one update.
scgkeg_timer_rekey() {
    _rekey_took=0
    if [ "${SCGKEG_LOCK_HELD:-}" != "1" ]; then
        scgkeg_lock_take 2>/dev/null || return 1
        _rekey_took=1
    fi
    _rekey_rc=0
    file=$(scgkeg_timers_file)
    if [ -f "$file" ]; then
        if ! "$SCGKEG_AWK" -F'|' -v OFS='|' -v s="$1" -v o="$2" -v n="$3" '$1 == s && $2 == o { $2 = n } { print }' "$file" > "$file.new" 2>/dev/null; then
            "$SCGKEG_RM" -f "$file.new" 2>/dev/null
            _rekey_rc=1
        elif ! "$SCGKEG_MV" -f "$file.new" "$file" 2>/dev/null; then
            _rekey_rc=1
        fi
    fi
    [ "$_rekey_took" = "1" ] && scgkeg_lock_release
    return "$_rekey_rc"
}

# --- Verification helpers ------------------------------------------------
# tc output carries lines that are not qdisc/class/filter records: some
# iproute2 builds print "!!!Deficit ..." between records when the kernel dump
# does not line up. Every parser drops them before reading fields.
scgkeg_strip_noise() {
    "$SCGKEG_GREP" -v '^!!!' 2>/dev/null || true
}

# 192.168.1.5 -> c0a80105. tc prints a u32 match as hex unless pretty mode is
# on, so a correct filter has to be recognised in both forms.
scgkeg_ipv4_hex() {
    address="${1:-}"
    case "$address" in
        ''|*[!0-9.]*) return 1 ;;
    esac
    # shellcheck disable=SC2046 # intentional split of the dotted address
    set -- $(printf '%s' "$address" | "$SCGKEG_TR" '.' ' ')
    [ $# -eq 4 ] || return 1
    for octet in "$@"; do
        scgkeg_valid_uint "$octet" || return 1
        [ "$octet" -le 255 ] 2>/dev/null || return 1
    done
    printf '%02x%02x%02x%02x\n' "$1" "$2" "$3" "$4"
}

# "256Kbit" / "1Mbit" / "512Kibit" / "300Kbps" / "256" -> kbit/s. tc picks the
# unit it prints, so verification compares numbers and never the text.
scgkeg_rate_text_kbit() {
    text=$(printf '%s' "${1:-}" | "$SCGKEG_TR" 'A-Z' 'a-z')
    [ -n "$text" ] || return 1
    unit=""
    case "$text" in
        *gbit*|*gbps*) unit=g ;;
        *mbit*|*mbps*) unit=m ;;
        *kbit*|*kbps*|*kibit*) unit=k ;;
    esac
    number=$(printf '%s' "$text" | "$SCGKEG_SED" 's/[^0-9.].*$//')
    case "$number" in
        ''|.|*[!0-9.]*|*.*.*) return 1 ;;
    esac
    multiplier=1
    case "$unit" in
        g) multiplier=1000000 ;;
        m) multiplier=1000 ;;
    esac
    kbps=$("$SCGKEG_AWK" -v n="$number" -v m="$multiplier" \
        'BEGIN { printf "%d", (n * m) + 0.5 }' 2>/dev/null)
    scgkeg_valid_uint "$kbps" || return 1
    printf '%s\n' "$kbps"
}

scgkeg_rate_text_matches() {
    parsed=$(scgkeg_rate_text_kbit "${1:-}" 2>/dev/null) || return 1
    want="${2:-}"
    scgkeg_valid_uint "$want" || return 1
    diff=$((parsed - want))
    [ "$diff" -lt 0 ] && diff=$((-diff))
    [ "$diff" -le 1 ] 2>/dev/null
}

# --- IPv6 ------------------------------------------------------------------
# An IPv6 address has many textual forms (case, leading zeros, `::`
# placement). Every record, filter and comparison in this module uses one
# canonical form — the fully expanded lowercase address
# (2001:db8::5 -> 2001:0db8:0000:0000:0000:0000:0000:0005) — so the same
# address written two ways is never recorded as two addresses (which
# would install duplicate filters and leave stale ones behind).
# Prints the expanded form; exits 1 for a malformed address.
scgkeg_ipv6_expand() {
    [ -n "${1:-}" ] || return 1
    case "$1" in *%*) return 1 ;; esac
    printf '%s\n' "$1" | "$SCGKEG_AWK" '
        function pad(g,   h) {
            gsub(/^0+/, "", g)
            if (g == "") g = "0"
            if (length(g) > 4) exit 1
            h = "0000" g
            return substr(h, length(h) - 3)
        }
        {
            addr = tolower($0)
            if (addr ~ /[^0-9a-f:]/) exit 1
            n = split(addr, parts, "::")
            if (n > 2) exit 1
            if (n == 2) {
                lg = (parts[1] == "" ? 0 : split(parts[1], left, ":"))
                rg = (parts[2] == "" ? 0 : split(parts[2], right, ":"))
                missing = 8 - lg - rg
                if (missing < 1) exit 1
                for (i = 1; i <= lg; i++) if (left[i] == "" || length(left[i]) > 4) exit 1
                for (i = 1; i <= rg; i++) if (right[i] == "" || length(right[i]) > 4) exit 1
                out = ""
                for (i = 1; i <= lg; i++) out = out pad(left[i]) ":"
                for (i = 1; i <= missing; i++) out = out "0000:"
                for (i = 1; i <= rg; i++) out = out pad(right[i]) (i < rg ? ":" : "")
                print out
            } else {
                if (split(addr, g, ":") != 8) exit 1
                out = ""
                for (i = 1; i <= 8; i++) {
                    if (g[i] == "" || length(g[i]) > 4) exit 1
                    out = out pad(g[i]) (i < 8 ? ":" : "")
                }
                print out
            }
        }'
}

scgkeg_valid_ipv6() {
    scgkeg_ipv6_expand "${1:-}" >/dev/null 2>&1
}

# Canonical form of an IPv6 address (lowercase, fully expanded). Zone ids
# (%wlan2) are rejected: a scoped address is not a filter match.
scgkeg_normalise_ipv6() {
    scgkeg_ipv6_expand "${1:-}" 2>/dev/null
}

# True for global unicast only (2000::/3): the first hex digit of the
# expanded form is 2 or 3. Link-local (fe80::/10), unique-local (fc00::/7),
# loopback (::1) and multicast (ff00::/8) all fail. One predicate, used by
# detection, shaping and doctor alike — the three must never disagree about
# which addresses count.
scgkeg_ipv6_global() {
    expanded=$(scgkeg_ipv6_expand "${1:-}" 2>/dev/null) || return 1
    case "$expanded" in
        2*|3*) return 0 ;;
        *) return 1 ;;
    esac
}

# Global (routable) IPv6 neighbours from the client snapshot, one
# "mac|address" per line. Link-local fe80::/10, unique-local fc00::/7 and
# ::1 cannot carry internet traffic, so they are not listed. The addresses
# listed here are the ones a limit must cover for the device to be fully
# limited; see scgkeg_ipv6_coverage() for the per-device verdict.
scgkeg_ipv6_unshaped() {
    [ -f "$SCGKEG_DATA_DIR/clients.snapshot" ] || return 0
    "$SCGKEG_AWK" -F'|' '$5 == "ipv6" && $3 != "FAILED" && $3 != "INCOMPLETE" && tolower($1) ~ /^[23]/ { print tolower($2) "|" $1 }' \
        "$SCGKEG_DATA_DIR/clients.snapshot" 2>/dev/null || true
}

# Global IPv6 addresses of one MAC from the client snapshot, one normalised
# address per line, deduplicated. The snapshot is the source of truth for
# "which v6 addresses does this MAC have right now": a privacy-rotating
# client gains and loses addresses here, and the engine's follow pass
# installs and removes filters to match it.
scgkeg_ipv6_addrs_for_mac() {
    mac=$(printf '%s' "${1:-}" | "$SCGKEG_TR" 'A-Z' 'a-z')
    [ -n "$mac" ] || return 0
    [ -f "$SCGKEG_DATA_DIR/clients.snapshot" ] || return 0
    "$SCGKEG_AWK" -F'|' -v mac="$mac" '$5 == "ipv6" && tolower($2) == mac && $3 != "FAILED" && $3 != "INCOMPLETE" && tolower($1) ~ /^[23]/ { print tolower($1) }' \
        "$SCGKEG_DATA_DIR/clients.snapshot" 2>/dev/null | \
        while IFS= read -r raw_addr; do
            scgkeg_ipv6_expand "$raw_addr" 2>/dev/null || true
        done | "$SCGKEG_AWK" '!seen[$0]++'
}

# Strict Dual-Stack Enforcement (settings.conf: strict_dual_stack=1,
# default off): a device is reported as fully limited only when every
# protocol it uses is shaped. When on, the doctor promotes an uncovered
# IPv6 address on a limited device from a warning to a failure, and an
# apply that leaves a device partially limited says so instead of
# printing a bare success. Strict governs reporting, never the install:
# a partially limited device is still better than an unlimited one, so
# the IPv4 limit is installed either way.
scgkeg_strict_dual_stack() {
    [ "$(scgkeg_get_config "$SCGKEG_CONFIG_DIR/settings.conf" strict_dual_stack 2>/dev/null)" = "1" ]
}

# Whether this tc/kernel accepts `match ip6` u32 filters: probed live,
# never assumed. The old module installed `protocol ipv6` filters without
# ever verifying one, so its code proves nothing about this kernel or tc.
#   returns 0  the probe filter installed, showed up and was removed again
#   returns 1  the probe ran and tc/the kernel rejected the ip6 filter
#   returns 2  the probe could not run (no htb root to probe egress on and
#              no ingress hook to probe on; BusyBox tc is a 1, not a 2)
# SCGKEG_TC_IPV6_OVERRIDE=0/1 forces the answer without probing (tests, and
# a device whose answer is already known). Otherwise the result is cached
# in SCGKEG_TC_IPV6 for the life of the process, and a rejection leaves its
# exact tc stderr in SCGKEG_TC_IPV6_ERROR so "rejected" is distinguishable
# from "no interface" and "no permission" — the same honesty rule the
# offload guard follows. The probe matches only the documentation address
# 2001:db8::1, which can never carry real traffic.
scgkeg_tc_ipv6() {
    probe_iface="${1:-}"
    if [ -n "${SCGKEG_TC_IPV6_OVERRIDE:-}" ]; then
        if [ "$SCGKEG_TC_IPV6_OVERRIDE" = "1" ]; then return 0; else return 1; fi
    fi
    case "${SCGKEG_TC_IPV6:-}" in
        1) return 0 ;;
        0) return 1 ;;
        unknown) return 2 ;;
    esac
    scgkeg_valid_iface "$probe_iface" || { SCGKEG_TC_IPV6=unknown; export SCGKEG_TC_IPV6; return 2; }
    scgkeg_tc_resolve 2>/dev/null || { SCGKEG_TC_IPV6=unknown; export SCGKEG_TC_IPV6; return 2; }
    if [ "$SCGKEG_TC_HTB" != "1" ]; then
        SCGKEG_TC_IPV6=0; SCGKEG_TC_IPV6_ERROR="BusyBox tc has no u32 match at all"
        export SCGKEG_TC_IPV6 SCGKEG_TC_IPV6_ERROR
        return 1
    fi
    probe_addr=$(scgkeg_ipv6_expand "$SCGKEG_IPV6_PROBE_ADDR" 2>/dev/null) || { SCGKEG_TC_IPV6=unknown; export SCGKEG_TC_IPV6; return 2; }
    # Egress probe when an htb root exists: a police action, not a flowid,
    # so the probe never depends on a class existing.
    if [ "$(scgkeg_root_qdisc_kind "$probe_iface" 2>/dev/null || true)" = "htb" ]; then
        listing=$(scgkeg_tc filter show dev "$probe_iface" parent "$SCGKEG_ROOT_HANDLE" 2>/dev/null | scgkeg_strip_noise)
        if printf '%s\n' "$listing" | "$SCGKEG_GREP" -Eq "protocol ipv6.*(pref|prio)[[:space:]]+$SCGKEG_IPV6_PROBE_PRIO([[:space:]]|$)"; then
            SCGKEG_TC_IPV6=0; SCGKEG_TC_IPV6_ERROR="probe slot pref $SCGKEG_IPV6_PROBE_PRIO is already in use on $probe_iface"
            export SCGKEG_TC_IPV6 SCGKEG_TC_IPV6_ERROR
            return 1
        fi
        probe_err=$(scgkeg_tc filter add dev "$probe_iface" parent "$SCGKEG_ROOT_HANDLE" protocol ipv6 prio "$SCGKEG_IPV6_PROBE_PRIO" u32 match ip6 dst "$probe_addr/128" police rate 1kbit burst 3000 drop 2>&1) || {
            SCGKEG_TC_IPV6=0; SCGKEG_TC_IPV6_ERROR="$probe_err"
            export SCGKEG_TC_IPV6 SCGKEG_TC_IPV6_ERROR
            return 1
        }
        listing=$(scgkeg_tc filter show dev "$probe_iface" parent "$SCGKEG_ROOT_HANDLE" 2>/dev/null | scgkeg_strip_noise)
        scgkeg_tc filter del dev "$probe_iface" parent "$SCGKEG_ROOT_HANDLE" prio "$SCGKEG_IPV6_PROBE_PRIO" protocol ipv6 u32 2>/dev/null || true
        if ! printf '%s\n' "$listing" | "$SCGKEG_GREP" -Eq "protocol ipv6.*(pref|prio)[[:space:]]+$SCGKEG_IPV6_PROBE_PRIO([[:space:]]|$)"; then
            SCGKEG_TC_IPV6=0; SCGKEG_TC_IPV6_ERROR="probe filter installed on $probe_iface but does not show in the filter list"
            export SCGKEG_TC_IPV6 SCGKEG_TC_IPV6_ERROR
            return 1
        fi
        SCGKEG_TC_IPV6=1; SCGKEG_TC_IPV6_ERROR=""
        export SCGKEG_TC_IPV6 SCGKEG_TC_IPV6_ERROR
        return 0
    fi
    # Ingress probe when a hook exists (no htb root needed).
    if ingress_present "$probe_iface" 2>/dev/null; then
        scgkeg_set_ingress_parent "$probe_iface"
        # shellcheck disable=SC2086
        listing=$(scgkeg_tc filter show dev "$probe_iface" $SCGKEG_INGRESS_PARENT 2>/dev/null | scgkeg_strip_noise)
        if printf '%s\n' "$listing" | "$SCGKEG_GREP" -Eq "protocol ipv6.*(pref|prio)[[:space:]]+$SCGKEG_IPV6_PROBE_PRIO([[:space:]]|$)"; then
            SCGKEG_TC_IPV6=0; SCGKEG_TC_IPV6_ERROR="probe slot pref $SCGKEG_IPV6_PROBE_PRIO is already in use on $probe_iface"
            export SCGKEG_TC_IPV6 SCGKEG_TC_IPV6_ERROR
            return 1
        fi
        # shellcheck disable=SC2086
        probe_err=$(scgkeg_tc filter add dev "$probe_iface" $SCGKEG_INGRESS_PARENT protocol ipv6 prio "$SCGKEG_IPV6_PROBE_PRIO" u32 match ip6 src "$probe_addr/128" police rate 1kbit burst 3000 drop 2>&1) || {
            SCGKEG_TC_IPV6=0; SCGKEG_TC_IPV6_ERROR="$probe_err"
            export SCGKEG_TC_IPV6 SCGKEG_TC_IPV6_ERROR
            return 1
        }
        # shellcheck disable=SC2086
        listing=$(scgkeg_tc filter show dev "$probe_iface" $SCGKEG_INGRESS_PARENT 2>/dev/null | scgkeg_strip_noise)
        scgkeg_ingress_del "$probe_iface" "$SCGKEG_IPV6_PROBE_PRIO" ipv6 2>/dev/null || true
        if ! printf '%s\n' "$listing" | "$SCGKEG_GREP" -Eq "protocol ipv6.*(pref|prio)[[:space:]]+$SCGKEG_IPV6_PROBE_PRIO([[:space:]]|$)"; then
            SCGKEG_TC_IPV6=0; SCGKEG_TC_IPV6_ERROR="probe filter installed on $probe_iface but does not show in the filter list"
            export SCGKEG_TC_IPV6 SCGKEG_TC_IPV6_ERROR
            return 1
        fi
        SCGKEG_TC_IPV6=1; SCGKEG_TC_IPV6_ERROR=""
        export SCGKEG_TC_IPV6 SCGKEG_TC_IPV6_ERROR
        return 0
    fi
    SCGKEG_TC_IPV6=unknown; export SCGKEG_TC_IPV6
    return 2
}

# True when the ingress listing for IFACE holds a `protocol ipv6` police
# node at PRIO matching ADDRESS. The match is tracked across the
# multi-line filter block: the `match` line(s) record the address
# (pretty `match ip6 src <addr>/128` or the hex four-word form) and the
# `police` line judges it, so a match and its action on different lines
# still count as one node.
scgkeg_ingress_has_ip6() {
    has_iface="$1"
    has_prio="$2"
    has_addr="$3"
    scgkeg_valid_iface "$has_iface" || return 1
    scgkeg_valid_uint "$has_prio" || return 1
    has_addr=$(scgkeg_ipv6_expand "$has_addr" 2>/dev/null) || return 1
    scgkeg_ingress_listing "$has_iface" 2>/dev/null | "$SCGKEG_AWK" -v want="$has_prio" -v addr="$has_addr" '
                function pad6(x) { x = tolower(x); gsub(/^0+/, "", x); if (x == "") x = "0"; while (length(x) < 4) x = "0" x; return x }
        function expand6(a,   i, left, right, lg, rg, miss, out, L, R, k, n) { sub(/\/.*$/, "", a); a = tolower(a); i = index(a, "::"); if (i == 0) { n = split(a, L, ":"); out = ""; for (k = 1; k <= n; k++) out = out pad6(L[k]) (k < n ? ":" : ""); return out } left = substr(a, 1, i - 1); right = substr(a, i + 2); lg = (left == "" ? 0 : split(left, L, ":")); rg = (right == "" ? 0 : split(right, R, ":")); miss = 8 - lg - rg; out = ""; for (k = 1; k <= lg; k++) out = out pad6(L[k]) ":"; for (k = 1; k <= miss; k++) out = out "0000:"; for (k = 1; k <= rg; k++) out = out pad6(R[k]) (k < rg ? ":" : ""); return out }
        BEGIN { split(addr, g, ":"); w1 = g[1] g[2]; w2 = g[3] g[4]; w3 = g[5] g[6]; w4 = g[7] g[8] }
        /^filter / { cur = ""; pr = ""; matched = 0; h8 = 0; h12 = 0; h16 = 0; h20 = 0
            for (i = 1; i <= NF; i++) { if ($i == "pref" || $i == "prio") cur = $(i + 1); if ($i == "protocol") pr = $(i + 1) } }
        # Pretty form: `  match ip6 src <addr>/128 at 8`
        $1 == "match" && $2 == "ip6" && $3 == "src" && expand6($4) == addr { matched = 1 }
        # Hex form: four `  match <word>/ffffffff at <off>` lines, src offsets 8/12/16/20
        $1 == "match" && $3 == "at" && ($4 == 8 || $4 == 12 || $4 == 16 || $4 == 20) {
            w = tolower($2); sub(/\/.*$/, "", w)
            if ($4 == 8 && w == w1) h8 = 1
            if ($4 == 12 && w == w2) h12 = 1
            if ($4 == 16 && w == w3) h16 = 1
            if ($4 == 20 && w == w4) h20 = 1
        }
        /police/ && cur == want && pr == "ipv6" && (matched || (h8 && h12 && h16 && h20)) { found = 1 }
        END { exit found ? 0 : 1 }'
}

# True when a police node at PRIO on IFACE, protocol PROTO, matches
# ADDRESS (an IPv4 address for `ip`, an IPv6 address for `ipv6`).
# Existence only — no count, no rate: the sweep must delete a node whose
# rate may be wrong (that is why verification failed) and whose count may
# be 2 (a duplicate survived the pre-delete), so a `= 1` assertion would
# be the wrong gate here. Replaces the substring match the sweep used
# (external P1-5): `tc` prints a u32 match as hex unless -p is on, so
# `src <dotted>` never appears in a real listing, and as a substring
# `src 10.0.0.1` also matches 10.0.0.10 and 10.0.0.100. Both print forms
# are accepted as exact fields, constrained to the prio and the police
# block, with the match offset checked (at 12 = IPv4 src).
scgkeg_ingress_has_ip() (
    has_iface="$1"
    has_prio="$2"
    has_addr="$3"
    has_proto="${4:-ip}"
    scgkeg_valid_iface "$has_iface" || return 1
    scgkeg_valid_uint "$has_prio" || return 1
    if [ "$has_proto" = "ipv6" ]; then
        scgkeg_ingress_has_ip6 "$has_iface" "$has_prio" "$has_addr" 2>/dev/null
        return $?
    fi
    scgkeg_valid_ipv4 "$has_addr" 2>/dev/null || return 1
    has_hex=$(scgkeg_ipv4_hex "$has_addr" 2>/dev/null) || return 1
    scgkeg_ingress_listing "$has_iface" 2>/dev/null | "$SCGKEG_AWK" -v want="$has_prio" -v addr="$has_addr" -v hex="$has_hex" '
        /^filter / { cur = ""; pr = ""; matched = 0
            for (i = 1; i <= NF; i++) { if ($i == "pref" || $i == "prio") cur = $(i + 1); if ($i == "protocol") pr = $(i + 1) } }
        # Pretty form: `match ip src <addr>/32` (only with -p; never seen
        # on-device today, accepted so the check stays correct if a
        # listing ever prints it).
        $1 == "match" && $2 == "ip" && $3 == "src" && $4 == addr "/32" { matched = 1 }
        # Hex form: `  match <hex>/ffffffff at 12` (the real print form).
        $1 == "match" && $3 == "at" && $4 == 12 && tolower($2) == hex "/ffffffff" { matched = 1 }
        /police/ && cur == want && pr == "ip" && matched { found = 1 }
        END { exit found ? 0 : 1 }'
)

# Coverage of one MAC's IPv6 addresses. Prints one line:
#   state|uncovered-addresses (space separated, empty when none)
#   full         every known global IPv6 address of the MAC is covered by
#                a verified filter in every direction the MAC has a policy
#                for (download filter, upload police where one exists)
#   partial-ipv6 at least one known global IPv6 address is uncovered
#   unsupported  the capability probe failed (ipv6-unsupported, distinct
#                from unshaped: the kernel/tc cannot do it at all)
#   none         the MAC has no policy, or no known global IPv6 address
#   unknown      the probe could not run, so coverage cannot be judged
# Coverage is computed live from the snapshot and the kernel read-back,
# never from a stored claim: a stored "full" would go stale the moment an
# address rotates.
scgkeg_ipv6_coverage() {
    cov_iface="$1"
    cov_mac=$(printf '%s' "${2:-}" | "$SCGKEG_TR" 'A-Z' 'a-z')
    [ -n "$cov_mac" ] || { printf 'none|\n'; return 0; }
    addrs=$(scgkeg_ipv6_addrs_for_mac "$cov_mac" 2>/dev/null || true)
    [ -n "$addrs" ] || { printf 'none|\n'; return 0; }
    # A policy is what makes an uncovered address the module's problem.
    has_down=0; has_up=0
    if [ -f "$SCGKEG_DATA_DIR/device.bind" ]; then
        cov_flags=$("$SCGKEG_AWK" -F'|' -v m="$cov_mac" 'tolower($2) == m && $1 == "down" { d = 1 } tolower($2) == m && $1 == "up" { u = 1 } END { print (d ? 1 : 0) "|" (u ? 1 : 0) }' \
            "$SCGKEG_DATA_DIR/device.bind" 2>/dev/null)
        has_down=${cov_flags%%|*}; has_up=${cov_flags#*|}
        if [ "$has_down" != "1" ] && [ "$has_up" != "1" ]; then
            printf 'none|\n'; return 0
        fi
    else
        printf 'none|\n'; return 0
    fi
    if scgkeg_tc_ipv6 "$cov_iface"; then
        : # supported: check every address below
    else
        cov_rc=$?
        if [ "$cov_rc" = "1" ]; then
            printf 'unsupported|%s\n' "$(printf '%s\n' "$addrs" | "$SCGKEG_TR" '\n' ' ' | "$SCGKEG_SED" 's/ $//')"
            return 0
        fi
        printf 'unknown|%s\n' "$(printf '%s\n' "$addrs" | "$SCGKEG_TR" '\n' ' ' | "$SCGKEG_SED" 's/ $//')"
        return 0
    fi
    # The class (download) / prio (upload) the MAC's IPv4 policy uses.
    down_class=""; up_prio=""
    if [ "$has_down" = "1" ] && [ -f "$SCGKEG_DATA_DIR/device.bind" ]; then
        bound_ip=$("$SCGKEG_AWK" -F'|' -v m="$cov_mac" 'tolower($2) == m && $1 == "down" { print $4; exit }' "$SCGKEG_DATA_DIR/device.bind" 2>/dev/null)
        [ -n "$bound_ip" ] && [ "$bound_ip" != "-" ] && [ -f "$SCGKEG_DATA_DIR/qos.devices" ] && \
            down_class=$("$SCGKEG_AWK" -F'|' -v ip="$bound_ip" '$1 == ip { print $3; exit }' "$SCGKEG_DATA_DIR/qos.devices" 2>/dev/null)
    fi
    if [ "$has_up" = "1" ] && [ -f "$SCGKEG_DATA_DIR/device.bind" ]; then
        bound_ip=$("$SCGKEG_AWK" -F'|' -v m="$cov_mac" 'tolower($2) == m && $1 == "up" { print $4; exit }' "$SCGKEG_DATA_DIR/device.bind" 2>/dev/null)
        [ -n "$bound_ip" ] && [ "$bound_ip" != "-" ] && [ -f "$SCGKEG_DATA_DIR/qos.devices.up" ] && \
            up_prio=$("$SCGKEG_AWK" -F'|' -v ip="$bound_ip" '$1 == ip { print $3; exit }' "$SCGKEG_DATA_DIR/qos.devices.up" 2>/dev/null)
    fi
    uncovered=""
    for cov_addr in $addrs; do
        covered=1
        if [ "$has_down" = "1" ]; then
            if [ -n "$down_class" ]; then
                scgkeg_filter_has_ip "$cov_iface" "$SCGKEG_ROOT_HANDLE" "$cov_addr" "$down_class" ipv6 2>/dev/null || covered=0
            else
                covered=0
            fi
        fi
        if [ "$has_up" = "1" ]; then
            if [ -n "$up_prio" ]; then
                scgkeg_ingress_has_ip6 "$cov_iface" "$up_prio" "$cov_addr" 2>/dev/null || covered=0
            else
                covered=0
            fi
        fi
        [ "$covered" = "1" ] || uncovered="$uncovered $cov_addr"
    done
    uncovered=$(printf '%s' "$uncovered" | "$SCGKEG_SED" 's/^ //')
    if [ -n "$uncovered" ]; then
        printf 'partial-ipv6|%s\n' "$uncovered"
    else
        printf 'full|\n'
    fi
    return 0
}

# r2q sets the HTB quantum (rate / r2q bytes). Aiming the quantum at one MTU
# keeps the kernel from logging "quantum of class ... is big". The cap is
# 10000, not 1000: at the 100 Mbit/s devices-only ceiling the r2q that aims
# at ~1500 bytes is 8333, and a 1000 cap would leave a 12500-byte quantum.
# r2q alone still cannot satisfy every class in one tree (a 200 kbit/s leaf
# under an r2q of 8333 would get a ~3-byte quantum), which is why every class
# this module installs also carries an explicit quantum (see
# SCGKEG_HTB_QUANTUM_BYTES); r2q stays the sane default for anything that
# does not get one.
scgkeg_r2q_for() {
    kbps="${1:-0}"
    scgkeg_valid_uint "$kbps" || { printf '10\n'; return 0; }
    r2q=$(( (kbps * 1000 / 8) / 1500 ))
    [ "$r2q" -lt 1 ] && r2q=1
    [ "$r2q" -gt 10000 ] && r2q=10000
    printf '%s\n' "$r2q"
}

# Leaf quantum in bytes for a class at KBPS under R2Q: rate_bytes / r2q.
# Used by the tests to judge an r2q choice against the kernel's no-warning
# band (1000..60000 bytes per the HTB manual; newer kernels only warn above
# 200000, so the 60000 bound is the stricter one).
scgkeg_htb_quantum_bytes() {
    kbps="${1:-0}"
    r2q="${2:-10}"
    scgkeg_valid_uint "$kbps" || { printf '0\n'; return 0; }
    scgkeg_valid_uint "$r2q" || r2q=10
    [ "$r2q" -lt 1 ] && r2q=1
    printf '%s\n' $(( (kbps * 1000 / 8) / r2q ))
}

# One class record from tc, noise removed.
scgkeg_class_line() {
    class_iface="${1:-}"
    class_id="${2:-}"
    scgkeg_valid_iface "$class_iface" || return 1
    scgkeg_tc class show dev "$class_iface" 2>/dev/null | scgkeg_strip_noise | \
        "$SCGKEG_AWK" -v id="$class_id" '$1 == "class" && $3 == id { print; exit }'
}

# The rate field of a tc record, in kbit/s.
scgkeg_rate_field_kbit() {
    printf '%s\n' "${1:-}" | "$SCGKEG_AWK" '{
        for (i = 1; i < NF; i++) if ($i == "rate") { print $(i + 1); exit }
    }'
}

# The rate field of a class record, in kbit/s (as a number), read from tc.
# Nothing when the class is not in the kernel. Display and verification
# helper: it never installs anything.
scgkeg_class_rate_kbit() {
    rate_iface="${1:-}"
    rate_id="${2:-}"
    line=$(scgkeg_class_line "$rate_iface" "$rate_id" 2>/dev/null) || return 1
    [ -n "$line" ] || return 1
    scgkeg_rate_text_kbit "$(scgkeg_rate_field_kbit "$line")" 2>/dev/null
}

scgkeg_class_rate_ok() {
    class_iface="$1"
    class_id="$2"
    class_kbps="$3"
    line=$(scgkeg_class_line "$class_iface" "$class_id" 2>/dev/null) || return 1
    [ -n "$line" ] || return 1
    scgkeg_rate_text_matches "$(scgkeg_rate_field_kbit "$line")" "$class_kbps"
}

# The ceil field of a tc class record, in kbit/s (as a number). The ceil
# is what gates a class in HTB: a child can never sustain more than its
# parent's ceil, whatever its own rate says.
scgkeg_class_ceil_kbit() {
    ceil_iface="$1"
    ceil_id="$2"
    line=$(scgkeg_class_line "$ceil_iface" "$ceil_id" 2>/dev/null) || return 1
    [ -n "$line" ] || return 1
    ceil_text=$(printf '%s\n' "$line" | "$SCGKEG_AWK" '{
        for (i = 1; i < NF; i++) if ($i == "ceil") { print $(i + 1); exit }
    }')
    scgkeg_rate_text_kbit "$ceil_text" 2>/dev/null
}

# The effective download rate of a device class: the recorded rate capped
# by the total class's ceil, read from the kernel. A device class under a
# too-small total is silently capped by HTB, so the recorded rate alone
# overstates what the device can sustain. When the total class cannot be
# read (no tree yet) the recorded rate is returned unchanged: this helper
# is display-only, never a liveness check.
scgkeg_effective_device_rate_kbit() {
    _eff_iface="$1"
    _eff_recorded="$2"
    scgkeg_valid_uint "$_eff_recorded" || return 1
    _eff_ceil=$(scgkeg_class_ceil_kbit "$_eff_iface" "1:$SCGKEG_TOTAL_CLASS" 2>/dev/null || true)
    if scgkeg_valid_uint "$_eff_ceil" && [ "$_eff_ceil" -lt "$_eff_recorded" ] 2>/dev/null; then
        printf '%s\n' "$_eff_ceil"
    else
        printf '%s\n' "$_eff_recorded"
    fi
}

scgkeg_qdisc_rate_ok() {
    qdisc_iface="$1"
    qdisc_kbps="$2"
    line=$(scgkeg_tc qdisc show dev "$qdisc_iface" 2>/dev/null | scgkeg_strip_noise | \
        "$SCGKEG_SED" -n '1p')
    [ -n "$line" ] || return 1
    scgkeg_rate_text_matches "$(scgkeg_rate_field_kbit "$line")" "$qdisc_kbps"
}

# A filter for ADDRESS exists under PARENT, in hex or dotted form. With a
# CLASSID the matching filter must also point at that class. The optional
# fifth argument names the protocol (default `ip`): an IPv6 filter accepts
# both the pretty `match ip6 .../128` form and the hex four-word form;
# see Q2 in the fix-3 design doc.
scgkeg_filter_has_ip() {
    filter_iface="$1"
    filter_parent="$2"
    filter_address="$3"
    filter_class="${4:-}"
    filter_proto="${5:-ip}"
    scgkeg_valid_iface "$filter_iface" || return 1
    listing=$(scgkeg_tc filter show dev "$filter_iface" parent "$filter_parent" 2>/dev/null | scgkeg_strip_noise)
    [ -n "$listing" ] || return 1
    if [ "$filter_proto" = "ipv6" ]; then
        filter_address=$(scgkeg_ipv6_expand "$filter_address" 2>/dev/null) || return 1
        printf '%s\n' "$listing" | "$SCGKEG_AWK" -v proto="ipv6" -v addr="$filter_address" -v class="$filter_class" '
                    function pad6(x) { x = tolower(x); gsub(/^0+/, "", x); if (x == "") x = "0"; while (length(x) < 4) x = "0" x; return x }
        function expand6(a,   i, left, right, lg, rg, miss, out, L, R, k, n) { sub(/\/.*$/, "", a); a = tolower(a); i = index(a, "::"); if (i == 0) { n = split(a, L, ":"); out = ""; for (k = 1; k <= n; k++) out = out pad6(L[k]) (k < n ? ":" : ""); return out } left = substr(a, 1, i - 1); right = substr(a, i + 2); lg = (left == "" ? 0 : split(left, L, ":")); rg = (right == "" ? 0 : split(right, R, ":")); miss = 8 - lg - rg; out = ""; for (k = 1; k <= lg; k++) out = out pad6(L[k]) ":"; for (k = 1; k <= miss; k++) out = out "0000:"; for (k = 1; k <= rg; k++) out = out pad6(R[k]) (k < rg ? ":" : ""); return out }
        BEGIN { split(addr, g, ":"); w1 = g[1] g[2]; w2 = g[3] g[4]; w3 = g[5] g[6]; w4 = g[7] g[8] }
            /^filter / { cur = ""; pr = ""; flow = ""; matched = 0
                hs8 = 0; hs12 = 0; hs16 = 0; hs20 = 0; hd24 = 0; hd28 = 0; hd32 = 0; hd36 = 0
                for (i = 1; i <= NF; i++) { if ($i == "protocol") pr = $(i + 1); if ($i == "flowid") flow = $(i + 1) } }
            $1 == "match" && $2 == "ip6" && ($3 == "dst" || $3 == "src") && expand6($4) == addr { matched = 1 }
            $1 == "match" && $3 == "at" {
                w = tolower($2); sub(/\/.*$/, "", w)
                if ($4 == 8 && w == w1) hs8 = 1
                if ($4 == 12 && w == w2) hs12 = 1
                if ($4 == 16 && w == w3) hs16 = 1
                if ($4 == 20 && w == w4) hs20 = 1
                if ($4 == 24 && w == w1) hd24 = 1
                if ($4 == 28 && w == w2) hd28 = 1
                if ($4 == 32 && w == w3) hd32 = 1
                if ($4 == 36 && w == w4) hd36 = 1
            }
            $1 == "match" && pr == proto && (class == "" || flow == class) && \
                (matched || (hs8 && hs12 && hs16 && hs20) || (hd24 && hd28 && hd32 && hd36)) { found = 1 }
            END { exit found ? 0 : 1 }'
        return $?
    fi
    hex=$(scgkeg_ipv4_hex "$filter_address" 2>/dev/null) || return 1
    printf '%s\n' "$listing" | "$SCGKEG_AWK" -v addr="$filter_address" -v hex="$hex" -v class="$filter_class" '
        /^filter / { pr = ""; flow = ""; matched = 0
            for (i = 1; i <= NF; i++) { if ($i == "protocol") pr = $(i + 1); if ($i == "flowid") flow = $(i + 1) } }
        $1 == "match" {
            for (i = 1; i < NF; i++) {
                if (($i == "src" || $i == "dst") && $(i+1) == addr "/32") matched = 1
                if ($i == "match" && tolower($(i+1)) == hex "/ffffffff") matched = 1
            }
        }
        $1 == "match" && pr == "ip" && (class == "" || flow == class) && matched { found = 1 }
        END { exit found ? 0 : 1 }'
    return $?
}

# --- Duplicate u32 node detection -----------------------------------------
# A `filter replace` without an explicit handle creates a NEW u32 node
# instead of replacing the one already at that pref: three apply-global-up
# calls left three pref-999 police nodes on-device (256, 256, 1024 kbit/s)
# and the kernel enforced the OLDEST while the status reported the newest.
# These helpers count the nodes at one pref and read the first one's rate
# (the kernel matches nodes in order, so the first node is the effective
# limit). They read both tc's layouts: real tc puts the police action on
# the continuation line after the `filter ... pref N` line, while the test
# mock prints the whole node on one line.

# The ingress filter listing for IFACE, through the selector that matches
# its hook (bare `ingress` on a shared clsact, `parent ffff:` on a plain
# ingress qdisc).
scgkeg_ingress_listing() {
    scgkeg_set_ingress_parent "$1" 2>/dev/null
    # shellcheck disable=SC2086
    scgkeg_tc filter show dev "$1" $SCGKEG_INGRESS_PARENT 2>/dev/null | scgkeg_strip_noise
}

# Number of police actions at one pref on the ingress hook of IFACE, for
# one protocol (third argument, default `ip`). A v4 and a v6 node may share
# one pref, so a protocol-blind count would break the `= 1` single-node
# assertions the moment a v6 sibling is installed.
scgkeg_ingress_police_count() {
    count_iface="$1"
    count_prio="$2"
    count_proto="${3:-ip}"
    scgkeg_valid_iface "$count_iface" || return 1
    scgkeg_valid_uint "$count_prio" || return 1
    scgkeg_ingress_listing "$count_iface" 2>/dev/null | "$SCGKEG_AWK" -v want="$count_prio" -v proto="$count_proto" '
        /^filter / { cur = ""; pr = ""; for (i = 1; i <= NF; i++) { if ($i == "pref" || $i == "prio") cur = $(i + 1); if ($i == "protocol") pr = $(i + 1) } }
        /police/ && /rate/ && cur == want && pr == proto { n++ }
        END { print n + 0 }'
}

# kbit/s of the first (effective) police node at one pref on the ingress
# hook of IFACE, for one protocol (third argument, default `ip`); nothing
# when the pref holds no police node of that protocol.
scgkeg_ingress_first_rate_kbit() {
    rate_iface="$1"
    rate_prio="$2"
    rate_proto="${3:-ip}"
    scgkeg_valid_iface "$rate_iface" || return 1
    scgkeg_valid_uint "$rate_prio" || return 1
    text=$(scgkeg_ingress_listing "$rate_iface" 2>/dev/null | "$SCGKEG_AWK" -v want="$rate_prio" -v proto="$rate_proto" '
        /^filter / { cur = ""; pr = ""; for (i = 1; i <= NF; i++) { if ($i == "pref" || $i == "prio") cur = $(i + 1); if ($i == "protocol") pr = $(i + 1) } }
        /police/ && /rate/ && cur == want && pr == proto {
            for (i = 1; i < NF; i++) if ($i == "rate") { print $(i + 1); exit }
        }')
    [ -n "$text" ] || return 1
    scgkeg_rate_text_kbit "$text"
}

# Number of police nodes at one pref on the ingress hook of IFACE that
# match ADDRESS under PROTOCOL. A device with two IPv6 addresses has two
# police nodes at one prio by design, so the per-pref count cannot be 1
# there — the per-address count is the single-node assertion for IPv6.
# ADDRESS is the full match text, e.g. `2001:0db8:...:0005/128`; a /128
# suffix is accepted and stripped.
scgkeg_ingress_police_count_for_ip() {
    count_iface="$1"
    count_prio="$2"
    count_address="$3"
    count_proto="${4:-ipv6}"
    scgkeg_valid_iface "$count_iface" || return 1
    scgkeg_valid_uint "$count_prio" || return 1
    count_address=${count_address%/128}
    count_address=$(scgkeg_ipv6_expand "$count_address" 2>/dev/null) || return 1
    scgkeg_ingress_listing "$count_iface" 2>/dev/null | "$SCGKEG_AWK" -v want="$count_prio" -v proto="$count_proto" -v addr="$count_address" '
                function pad6(x) { x = tolower(x); gsub(/^0+/, "", x); if (x == "") x = "0"; while (length(x) < 4) x = "0" x; return x }
        function expand6(a,   i, left, right, lg, rg, miss, out, L, R, k, n) { sub(/\/.*$/, "", a); a = tolower(a); i = index(a, "::"); if (i == 0) { n = split(a, L, ":"); out = ""; for (k = 1; k <= n; k++) out = out pad6(L[k]) (k < n ? ":" : ""); return out } left = substr(a, 1, i - 1); right = substr(a, i + 2); lg = (left == "" ? 0 : split(left, L, ":")); rg = (right == "" ? 0 : split(right, R, ":")); miss = 8 - lg - rg; out = ""; for (k = 1; k <= lg; k++) out = out pad6(L[k]) ":"; for (k = 1; k <= miss; k++) out = out "0000:"; for (k = 1; k <= rg; k++) out = out pad6(R[k]) (k < rg ? ":" : ""); return out }
        BEGIN { split(addr, g, ":"); w1 = g[1] g[2]; w2 = g[3] g[4]; w3 = g[5] g[6]; w4 = g[7] g[8] }
        /^filter / { cur = ""; pr = ""; matched = 0; h8 = 0; h12 = 0; h16 = 0; h20 = 0
            for (i = 1; i <= NF; i++) { if ($i == "pref" || $i == "prio") cur = $(i + 1); if ($i == "protocol") pr = $(i + 1) } }
        $1 == "match" && $2 == "ip6" && $3 == "src" && expand6($4) == addr { matched = 1 }
        $1 == "match" && $3 == "at" && ($4 == 8 || $4 == 12 || $4 == 16 || $4 == 20) {
            w = tolower($2); sub(/\/.*$/, "", w)
            if ($4 == 8 && w == w1) h8 = 1
            if ($4 == 12 && w == w2) h12 = 1
            if ($4 == 16 && w == w3) h16 = 1
            if ($4 == 20 && w == w4) h20 = 1
        }
        /police/ && /rate/ && cur == want && pr == proto && (matched || (h8 && h12 && h16 && h20)) { n++ }
        END { print n + 0 }'
}

# Rate in kbit of the ingress police node that matches this exact address at
# this prio. The pref-wide "first rate" is wrong for a device holding two IPv6
# addresses: it reports whichever node sits first in the listing, so a node
# whose rate drifted on the second address reads clean and the rollback says
# "restored" for a filter that no longer carries the recorded rate.
scgkeg_ingress_rate_for_ip() {
    rate_iface="$1"
    rate_prio="$2"
    rate_address="$3"
    rate_proto="${4:-ipv6}"
    scgkeg_valid_iface "$rate_iface" || return 1
    scgkeg_valid_uint "$rate_prio" || return 1
    rate_address=${rate_address%/128}
    rate_address=$(scgkeg_ipv6_expand "$rate_address" 2>/dev/null) || return 1
    text=$(scgkeg_ingress_listing "$rate_iface" 2>/dev/null | "$SCGKEG_AWK" -v want="$rate_prio" -v proto="$rate_proto" -v addr="$rate_address" '
        function pad6(x) { x = tolower(x); gsub(/^0+/, "", x); if (x == "") x = "0"; while (length(x) < 4) x = "0" x; return x }
        function expand6(a,   i, left, right, lg, rg, miss, out, L, R, k, n) { sub(/\/.*$/, "", a); a = tolower(a); i = index(a, "::"); if (i == 0) { n = split(a, L, ":"); out = ""; for (k = 1; k <= n; k++) out = out pad6(L[k]) (k < n ? ":" : ""); return out } left = substr(a, 1, i - 1); right = substr(a, i + 2); lg = (left == "" ? 0 : split(left, L, ":")); rg = (right == "" ? 0 : split(right, R, ":")); miss = 8 - lg - rg; out = ""; for (k = 1; k <= lg; k++) out = out pad6(L[k]) ":"; for (k = 1; k <= miss; k++) out = out "0000:"; for (k = 1; k <= rg; k++) out = out pad6(R[k]) (k < rg ? ":" : ""); return out }
        BEGIN { split(addr, g, ":"); w1 = g[1] g[2]; w2 = g[3] g[4]; w3 = g[5] g[6]; w4 = g[7] g[8] }
        /^filter / { cur = ""; pr = ""; matched = 0; h8 = 0; h12 = 0; h16 = 0; h20 = 0
            for (i = 1; i <= NF; i++) { if ($i == "pref" || $i == "prio") cur = $(i + 1); if ($i == "protocol") pr = $(i + 1) } }
        $1 == "match" && $2 == "ip6" && $3 == "src" && expand6($4) == addr { matched = 1 }
        $1 == "match" && $3 == "at" && ($4 == 8 || $4 == 12 || $4 == 16 || $4 == 20) {
            w = tolower($2); sub(/\/.*$/, "", w)
            if ($4 == 8 && w == w1) h8 = 1
            if ($4 == 12 && w == w2) h12 = 1
            if ($4 == 16 && w == w3) h16 = 1
            if ($4 == 20 && w == w4) h20 = 1
        }
        /police/ && /rate/ && cur == want && pr == proto && (matched || (h8 && h12 && h16 && h20)) {
            for (i = 1; i < NF; i++) if ($i == "rate") { print $(i + 1); exit }
        }')
    [ -n "$text" ] || return 1
    scgkeg_rate_text_kbit "$text"
}

# Number of filter nodes at one pref on the egress root of IFACE, for one
# protocol (third argument, default `ip`). A node line carries a flowid;
# the chain header and the hash-table header do not.
scgkeg_egress_filter_count() {
    ecount_iface="$1"
    ecount_prio="$2"
    ecount_proto="${3:-ip}"
    scgkeg_valid_iface "$ecount_iface" || return 1
    scgkeg_valid_uint "$ecount_prio" || return 1
    scgkeg_tc filter show dev "$ecount_iface" parent "$SCGKEG_ROOT_HANDLE" 2>/dev/null | scgkeg_strip_noise | \
        "$SCGKEG_AWK" -v want="$ecount_prio" -v proto="$ecount_proto" '
            /flowid/ && $0 ~ "protocol " proto " " && $0 ~ "(pref|prio)[[:space:]]+" want "([[:space:]]|$)" { n++ }
            END { print n + 0 }'
}

# Number of filter nodes at one pref on the egress root of IFACE that match
# ADDRESS under PROTOCOL — the single-node assertion for an IPv6 address,
# since a device with two IPv6 addresses has two nodes at one pref.
# ADDRESS is the full match text, e.g. `2001:0db8:...:0005/128`.
scgkeg_egress_filter_count_for_ip() {
    ecount_iface="$1"
    ecount_prio="$2"
    ecount_address="$3"
    ecount_proto="${4:-ipv6}"
    scgkeg_valid_iface "$ecount_iface" || return 1
    scgkeg_valid_uint "$ecount_prio" || return 1
    ecount_address=${ecount_address%/128}
    ecount_address=$(scgkeg_ipv6_expand "$ecount_address" 2>/dev/null) || return 1
    scgkeg_tc filter show dev "$ecount_iface" parent "$SCGKEG_ROOT_HANDLE" 2>/dev/null | scgkeg_strip_noise | \
        "$SCGKEG_AWK" -v want="$ecount_prio" -v proto="$ecount_proto" -v addr="$ecount_address" '
                    function pad6(x) { x = tolower(x); gsub(/^0+/, "", x); if (x == "") x = "0"; while (length(x) < 4) x = "0" x; return x }
        function expand6(a,   i, left, right, lg, rg, miss, out, L, R, k, n) { sub(/\/.*$/, "", a); a = tolower(a); i = index(a, "::"); if (i == 0) { n = split(a, L, ":"); out = ""; for (k = 1; k <= n; k++) out = out pad6(L[k]) (k < n ? ":" : ""); return out } left = substr(a, 1, i - 1); right = substr(a, i + 2); lg = (left == "" ? 0 : split(left, L, ":")); rg = (right == "" ? 0 : split(right, R, ":")); miss = 8 - lg - rg; out = ""; for (k = 1; k <= lg; k++) out = out pad6(L[k]) ":"; for (k = 1; k <= miss; k++) out = out "0000:"; for (k = 1; k <= rg; k++) out = out pad6(R[k]) (k < rg ? ":" : ""); return out }
        BEGIN { split(addr, g, ":"); w1 = g[1] g[2]; w2 = g[3] g[4]; w3 = g[5] g[6]; w4 = g[7] g[8] }
            /^filter / { cur = ""; pr = ""; flow = ""; matched = 0; counted = 0
                hs8 = 0; hs12 = 0; hs16 = 0; hs20 = 0; hd24 = 0; hd28 = 0; hd32 = 0; hd36 = 0
                for (i = 1; i <= NF; i++) { if ($i == "pref" || $i == "prio") cur = $(i + 1); if ($i == "protocol") pr = $(i + 1); if ($i == "flowid") flow = $(i + 1) } }
            $1 == "match" && $2 == "ip6" && ($3 == "dst" || $3 == "src") && expand6($4) == addr { matched = 1 }
            $1 == "match" && $3 == "at" {
                w = tolower($2); sub(/\/.*$/, "", w)
                if ($4 == 8 && w == w1) hs8 = 1
                if ($4 == 12 && w == w2) hs12 = 1
                if ($4 == 16 && w == w3) hs16 = 1
                if ($4 == 20 && w == w4) hs20 = 1
                if ($4 == 24 && w == w1) hd24 = 1
                if ($4 == 28 && w == w2) hd28 = 1
                if ($4 == 32 && w == w3) hd32 = 1
                if ($4 == 36 && w == w4) hd36 = 1
            }
            $1 == "match" && !counted && cur == want && pr == proto && flow != "" && \
                (matched || (hs8 && hs12 && hs16 && hs20) || (hd24 && hd28 && hd32 && hd36)) { n++; counted = 1 }
            END { print n + 0 }'
}

# One line per module-owned pref that holds more than one node on IFACE:
# "prio|count|effective_kbit|recorded_kbit|ip|classid" (ip and classid are
# empty for the global catch-all). Duplicate egress nodes all point at the
# same class, so their effective rate is the recorded one; the count is
# what matters there. Prints nothing when every owned pref holds at most
# one node. Callers turn the lines into their own warning format.
scgkeg_ingress_duplicates() {
    dup_iface="$1"
    dup_proto="${2:-ip}"
    scgkeg_valid_iface "$dup_iface" || return 1
    ingress_present "$dup_iface" 2>/dev/null || return 0
    if [ -f "$SCGKEG_DATA_DIR/global.up.conf" ]; then
        recorded=$(scgkeg_get_config "$SCGKEG_DATA_DIR/global.up.conf" LIMIT_KPS 2>/dev/null || true)
        count=$(scgkeg_ingress_police_count "$dup_iface" "$SCGKEG_INGRESS_GLOBAL_PRIO" "$dup_proto" 2>/dev/null || true)
        if [ "${count:-0}" -gt 1 ]; then
            effective=$(scgkeg_ingress_first_rate_kbit "$dup_iface" "$SCGKEG_INGRESS_GLOBAL_PRIO" "$dup_proto" 2>/dev/null || true)
            printf '%s|%s|%s|%s||\n' "$SCGKEG_INGRESS_GLOBAL_PRIO" "$count" "${effective:-}" "${recorded:-}"
        fi
    fi
    # The IPv6 siblings live in qos.devices.up.v6 (same prio, same rate);
    # the IPv4 records live in qos.devices.up.
    dup_file="$SCGKEG_DATA_DIR/qos.devices.up"
    [ "$dup_proto" = "ipv6" ] && dup_file="$SCGKEG_DATA_DIR/qos.devices.up.v6"
    if [ -f "$dup_file" ]; then
        while IFS='|' read -r dip dkbps dprio dif _dts; do
            [ -n "$dip" ] || continue
            [ "$dif" = "$dup_iface" ] || continue
            scgkeg_valid_uint "$dprio" || continue
            if [ "$dup_proto" = "ipv6" ]; then
                # Two IPv6 addresses of one device share one prio by
                # design, so the duplicate check is per address here.
                count=$(scgkeg_ingress_police_count_for_ip "$dup_iface" "$dprio" "$dip/128" ipv6 2>/dev/null || true)
            else
                count=$(scgkeg_ingress_police_count "$dup_iface" "$dprio" "$dup_proto" 2>/dev/null || true)
            fi
            if [ "${count:-0}" -gt 1 ]; then
                effective=$(scgkeg_ingress_first_rate_kbit "$dup_iface" "$dprio" "$dup_proto" 2>/dev/null || true)
                printf '%s|%s|%s|%s|%s|\n' "$dprio" "$count" "${effective:-}" "${dkbps:-}" "$dip"
            fi
        done < "$dup_file"
    fi
    return 0
}

scgkeg_egress_duplicates() {
    dup_iface="$1"
    dup_proto="${2:-ip}"
    scgkeg_valid_iface "$dup_iface" || return 1
    dup_file="$SCGKEG_DATA_DIR/qos.devices"
    [ "$dup_proto" = "ipv6" ] && dup_file="$SCGKEG_DATA_DIR/qos.devices.v6"
    [ -f "$dup_file" ] || return 0
    while IFS='|' read -r dip dkbps dclass dif _dts; do
        [ -n "$dip" ] || continue
        [ "$dif" = "$dup_iface" ] || continue
        minor=${dclass#*:}
        scgkeg_valid_uint "$minor" || continue
        if [ "$dup_proto" = "ipv6" ]; then
            count=$(scgkeg_egress_filter_count_for_ip "$dup_iface" "$minor" "$dip/128" ipv6 2>/dev/null || true)
        else
            count=$(scgkeg_egress_filter_count "$dup_iface" "$minor" ip 2>/dev/null || true)
        fi
        [ "${count:-0}" -gt 1 ] || continue
        printf '%s|%s|%s|%s|%s|%s\n' "$minor" "$count" "${dkbps:-}" "${dkbps:-}" "$dip" "$dclass"
    done < "$dup_file"
    return 0
}

# The policy signature a probe result belongs to: interface, police
# pref, configured global upload rate, number of per-device upload
# records. This is the ONLY implementation: the probe's own
# probe_signature() in scripts/datapath_probe.sh delegates here, so the
# string the probe records and the string the supervisor and the honesty
# rendering (U2) compare against cannot drift apart. $1 is the hotspot
# interface (may be empty when none is active). $2 is an optional
# explicit pref (audit 3.4): the probe passes the pref it actually
# measured, so a probe run against a chosen pref records a verdict for
# that pref; with no $2 the pref is the installed one, offload.pref then
# the default.
scgkeg_probe_signature() {
    _sg_iface="${1:-}"
    _sg_pref="$SCGKEG_INGRESS_GLOBAL_PRIO"
    _sg_arg_pref="${2:-}"
    if scgkeg_valid_uint "$_sg_arg_pref" && [ "$_sg_arg_pref" -ge 1 ] 2>/dev/null && [ "$_sg_arg_pref" -le 65535 ] 2>/dev/null; then
        _sg_pref="$_sg_arg_pref"
    elif [ -f "$SCGKEG_DATA_DIR/offload.pref" ]; then
        _sg_file_pref=$(scgkeg_get_config "$SCGKEG_DATA_DIR/offload.pref" PREF 2>/dev/null || true)
        if scgkeg_valid_uint "$_sg_file_pref" && [ "$_sg_file_pref" -ge 1 ] 2>/dev/null && [ "$_sg_file_pref" -le 65535 ] 2>/dev/null; then
            _sg_pref="$_sg_file_pref"
        fi
    fi
    _sg_kbps=$(scgkeg_get_config "$SCGKEG_DATA_DIR/global.up.conf" LIMIT_KPS 2>/dev/null || true)
    scgkeg_valid_uint "$_sg_kbps" || _sg_kbps="none"
    _sg_devices=0
    if [ -f "$SCGKEG_DATA_DIR/qos.devices.up" ]; then
        _sg_devices=$("$SCGKEG_WC" -l < "$SCGKEG_DATA_DIR/qos.devices.up" 2>/dev/null | "$SCGKEG_TR" -d ' ')
    fi
    [ -n "$_sg_devices" ] || _sg_devices=0
    printf '%s|%s|%s|%s\n' "$_sg_iface" "$_sg_pref" "$_sg_kbps" "$_sg_devices"
}

# Estimated delivered bytes from a police counter triple (Branch S, fix #4):
# seen bytes minus dropped packets at the mean seen-packet size. Guards:
# never below 0, never above the seen bytes; dropped=0 or no seen
# packets means the seen bytes exactly. $1 = seen bytes, $2 = dropped
# packets, $3 = seen packets (Sent pkts).
scgkeg_let_through() {
    "$SCGKEG_AWK" -v seen="${1:-0}" -v drops="${2:-0}" -v pkts="${3:-0}" 'BEGIN {
        delivered = seen + 0
        if (drops + 0 > 0 && pkts + 0 > 0) {
            delivered = int(seen - drops * (seen / pkts))
            if (delivered < 0) delivered = 0
            if (delivered > seen) delivered = seen
        }
        print delivered
    }'
}
# U2 (Phase 1: Universal Discovery Engine) — the honest one-line
# rendering of the configured upload limit, from the probe verdict in
# data/offload.probe (U1). $1 is the hotspot interface (may be empty;
# the upload owner record is the fallback). The WebUI reads this exact
# line (ui.js statusField "Upload limit"), so the verdict travels with
# the rate: a bypassed limit is never shown as if it worked. Display
# only — the enforcement path is untouched.
#   no limit at all         Upload limit: <none>
#   enforced                Upload limit: 256 kbit/s — enforced (probe: ...)
#   bypassed / partial      Upload limit: 256 kbit/s — NOT enforced (bypassed): ...
#   inconclusive / no probe / stale
#                           Upload limit: 256 kbit/s — unverified (...)
# Devices whose upload limit is IPv4-only: they carry a recorded upload
# limit, their MAC has a global IPv6 address on the hotspot, and the v6
# filter for that address is not in the ingress tree. One "ip|reason" per
# line, in record order. Read-only on purpose: this feeds a status line the
# WebUI renders often, so it must not install anything (the capability
# probe installs and removes a filter, so it is only consulted when its
# answer is already cached in this process). A device with no v6 address is
# not listed: there is nothing to limit.
scgkeg_upload_ipv4_only() {
    _uo_iface="${1:-}"
    _uo_file="$SCGKEG_DATA_DIR/qos.devices.up"
    [ -f "$_uo_file" ] || return 0
    while IFS='|' read -r _uo_ip _uo_kbps _uo_prio _uo_if _uo_ts; do
        [ -n "$_uo_ip" ] || continue
        [ -n "$_uo_prio" ] || continue
        [ -n "$_uo_if" ] || _uo_if="$_uo_iface"
        [ -n "$_uo_if" ] || continue
        _uo_mac=$("$SCGKEG_AWK" -F'|' -v ip="$_uo_ip" '$1 == ip && $2 ~ /:/ { print tolower($2); exit }' "$SCGKEG_DATA_DIR/clients.snapshot" 2>/dev/null || true)
        [ -n "$_uo_mac" ] || continue
        _uo_addrs=$(scgkeg_ipv6_addrs_for_mac "$_uo_mac" 2>/dev/null || true)
        [ -n "$_uo_addrs" ] || continue
        _uo_missing=0
        for _uo_addr in $_uo_addrs; do
            scgkeg_ingress_has_ip6 "$_uo_if" "$_uo_prio" "$_uo_addr" 2>/dev/null || _uo_missing=1
        done
        [ "$_uo_missing" = "1" ] || continue
        case "${SCGKEG_TC_IPV6:-}" in
            0) _uo_why="this kernel rejects IPv6 filters" ;;
            *) _uo_why="no IPv6 filter installed" ;;
        esac
        printf '%s|%s\n' "$_uo_ip" "$_uo_why"
    done < "$_uo_file"
    return 0
}

scgkeg_upload_limit_line() {
    _ul_iface="${1:-}"
    if [ -z "$_ul_iface" ]; then
        _ul_iface=$(scgkeg_get_config "$SCGKEG_DATA_DIR/qos.owner.up" iface 2>/dev/null || true)
    fi
    _ul_kbps=$(scgkeg_get_config "$SCGKEG_DATA_DIR/global.up.conf" LIMIT_KPS 2>/dev/null || true)
    _ul_devices=0
    if [ -f "$SCGKEG_DATA_DIR/qos.devices.up" ]; then
        _ul_devices=$("$SCGKEG_WC" -l < "$SCGKEG_DATA_DIR/qos.devices.up" 2>/dev/null |"$SCGKEG_TR" -d ' ')
    fi
    [ -n "$_ul_devices" ] || _ul_devices=0
    if [ -z "$_ul_kbps" ] && [ "$_ul_devices" = "0" ]; then
        printf 'Upload limit: <none>\n'
        return 0
    fi
    if [ -n "$_ul_kbps" ]; then
        _ul_configured="$_ul_kbps kbit/s"
    else
        _ul_configured="<none> (per-device limits only)"
    fi
    # A device whose limit is IPv4-only is a partial limit, and this line is
    # the one place a user reads it: name the device (up to three) instead of
    # leaving them to hunt. The line says what is true and no more.
    _ul_ipv4_only=$(scgkeg_upload_ipv4_only "$_ul_iface" 2>/dev/null || true)
    if [ -n "$_ul_ipv4_only" ]; then
        _ul_only_count=$(printf '%s\n' "$_ul_ipv4_only" | "$SCGKEG_WC" -l | "$SCGKEG_TR" -d ' ')
        [ -n "$_ul_only_count" ] || _ul_only_count=0
        _ul_only_names=$(printf '%s\n' "$_ul_ipv4_only" | "$SCGKEG_HEAD" -n 3 | "$SCGKEG_AWK" -F'|' '!seen[$1]++ { if (n++) printf ", "; printf "%s", $1 } END { if (n) print "" }')
        if [ "$_ul_only_count" = "1" ]; then
            _ul_only_why=$(printf '%s\n' "$_ul_ipv4_only" | "$SCGKEG_AWK" -F'|' 'NR == 1 { print $2 }')
            _ul_configured="$_ul_configured — IPv4 only: 1 device not limited on IPv6 ($_ul_only_names: $_ul_only_why)"
        else
            _ul_only_rest=$((_ul_only_count - 3))
            if [ "$_ul_only_rest" -gt 0 ] 2>/dev/null; then
                _ul_only_names="$_ul_only_names, +$_ul_only_rest more"
            fi
            _ul_configured="$_ul_configured — IPv4 only: $_ul_only_count devices not limited on IPv6 ($_ul_only_names)"
        fi
    fi
    # What the kernel holds is the first fact, and it is the one that answers
    # "is the limit in place". The probe answers something else: how much of
    # the upload actually reaches the police. Both belong in the line, on the
    # unverified paths too — "unverified" alone left the user unable to tell
    # a limit that is installed from one that is not. Read-only tc queries.
    _ul_kernel_note=""
    _ul_kernel_ok=0
    _ul_kernel_missing=0
    if [ -n "$_ul_kbps" ]; then
        _ul_pref_now="$SCGKEG_INGRESS_GLOBAL_PRIO"
        _ul_nodes=$(scgkeg_ingress_police_count "$_ul_iface" "$_ul_pref_now" ip 2>/dev/null || true)
        case "$_ul_nodes" in
            ''|*[!0-9]*)
                _ul_kernel_note="the upload filter could not be read from the kernel; the recorded policy is not evidence that it is installed"
                ;;
            0)
                _ul_kernel_missing=1
                _ul_kernel_note="the kernel holds no upload filter at pref $_ul_pref_now, so the limit is not in place (the policy is still recorded and the next tick re-applies it)"
                ;;
            *)
                _ul_rate_now=$(scgkeg_ingress_first_rate_kbit "$_ul_iface" "$_ul_pref_now" ip 2>/dev/null || true)
                if [ -z "$_ul_rate_now" ]; then
                    _ul_kernel_note="the upload filter at pref $_ul_pref_now could not be read from the kernel; the recorded policy is not evidence that it is installed"
                elif [ "$_ul_rate_now" = "$_ul_kbps" ]; then
                    _ul_kernel_ok=1
                    _ul_kernel_note="the upload filter is in the kernel at pref $_ul_pref_now at the recorded rate"
                else
                    _ul_kernel_missing=1
                    _ul_kernel_note="the kernel's upload filter at pref $_ul_pref_now is set to ${_ul_rate_now} kbit/s, not the recorded ${_ul_kbps} kbit/s, so the recorded limit is not the one in place"
                fi
                ;;
        esac
    fi
    # Per-device caps only: there is no global pref to measure, and one
    # device's police has no share of interface RX to report (interface RX is
    # every client). The per-device states ARE the upload line here, and they
    # are shown whether or not a global probe result exists — the device probe
    # never writes offload.probe, so returning early on it hid the states
    # (audit 3.2, defect a). A cap that cannot be judged yet is never a fault.
    if [ -z "$_ul_kbps" ]; then
        if [ ! -s "$SCGKEG_DATA_DIR/offload.probe.devices" ]; then
            printf 'Upload limit: %s — not measured yet (each device cap is read from its own police; run a speed test on the device, then re-probe)\n' "$_ul_configured"
            return 0
        fi
        printf 'Upload limit: %s\n' "$_ul_configured"
        while IFS='|' read -r _ul_daddr _ul_dprio _ul_dkbps _ul_db _ul_dp _ul_dd _ul_dstate _ul_dts; do
            [ -n "$_ul_daddr" ] || continue
            case "$_ul_dstate" in
                limiting)
                    printf '  %s: %s kbit/s — limiting (%s of %s seen packets dropped)\n' "$_ul_daddr" "$_ul_dkbps" "$_ul_dd" "$_ul_dp"
                    ;;
                not-limiting)
                    printf '  %s: %s kbit/s — traffic flowing, no drops in the last window\n' "$_ul_daddr" "$_ul_dkbps"
                    ;;
                idle)
                    printf '  %s: %s kbit/s — no traffic in the last window, nothing to judge yet\n' "$_ul_daddr" "$_ul_dkbps"
                    ;;
                missing)
                    printf '  %s: %s kbit/s — the recorded cap is not installed (no police node at pref %s)\n' "$_ul_daddr" "$_ul_dkbps" "$_ul_dprio"
                    ;;
                reset)
                    printf '  %s: counters reset mid-window, nothing judged\n' "$_ul_daddr"
                    ;;
                *)
                    printf '  %s: counters unreadable, nothing judged\n' "$_ul_daddr"
                    ;;
            esac
        done < "$SCGKEG_DATA_DIR/offload.probe.devices"
        return 0
    fi
    if [ ! -f "$SCGKEG_DATA_DIR/offload.probe" ]; then
        if [ -n "$_ul_kernel_note" ]; then
            printf 'Upload limit: %s — unverified (no probe result yet — run a speed test, then re-probe); %s\n' "$_ul_configured" "$_ul_kernel_note"
        else
            printf 'Upload limit: %s — unverified (no probe result yet — run a speed test, then re-probe)\n' "$_ul_configured"
        fi
        return 0
    fi
    _ul_verdict=$(scgkeg_get_config "$SCGKEG_DATA_DIR/offload.probe" verdict 2>/dev/null || true)
    _ul_sig=$(scgkeg_get_config "$SCGKEG_DATA_DIR/offload.probe" signature 2>/dev/null || true)
    _ul_now_sig=$(scgkeg_probe_signature "$_ul_iface")
    if [ -n "$_ul_sig" ] && [ -n "$_ul_now_sig" ] && [ "$_ul_sig" != "$_ul_now_sig" ]; then
        if [ -n "$_ul_kernel_note" ]; then
            printf 'Upload limit: %s — unverified (stale probe result: the policy changed since the probe ran — re-probe pending); %s\n' "$_ul_configured" "$_ul_kernel_note"
        else
            printf 'Upload limit: %s — unverified (stale probe result: the policy changed since the probe ran — re-probe pending)\n' "$_ul_configured"
        fi
        return 0
    fi
    _ul_fraction=$(scgkeg_get_config "$SCGKEG_DATA_DIR/offload.probe" fraction_percent 2>/dev/null || true)
    _ul_pref=$(scgkeg_get_config "$SCGKEG_DATA_DIR/offload.probe" pref 2>/dev/null || true)
    _ul_police=$(scgkeg_get_config "$SCGKEG_DATA_DIR/offload.probe" police_bytes 2>/dev/null || true)
    _ul_rx=$(scgkeg_get_config "$SCGKEG_DATA_DIR/offload.probe" iface_rx_bytes 2>/dev/null || true)
    _ul_reason=$(scgkeg_get_config "$SCGKEG_DATA_DIR/offload.probe" reason 2>/dev/null || true)
    _ul_dropped=$(scgkeg_get_config "$SCGKEG_DATA_DIR/offload.probe" police_dropped 2>/dev/null || true)
    _ul_pkts=$(scgkeg_get_config "$SCGKEG_DATA_DIR/offload.probe" police_pkts 2>/dev/null || true)
    # The probe verdict describes what was measured, not what is installed
    # right now. A limit the kernel does not hold at the recorded rate is not
    # enforced, whatever the probe said; a limit that cannot be read is not
    # evidence of anything.
    if [ -n "$_ul_kbps" ] && [ "$_ul_kernel_ok" != "1" ]; then
        if [ "$_ul_kernel_missing" = "1" ]; then
            printf 'Upload limit: %s — NOT enforced: %s\n' "$_ul_configured" "$_ul_kernel_note"
        else
            printf 'Upload limit: %s — unconfirmed (%s)\n' "$_ul_configured" "$_ul_kernel_note"
        fi
        return 0
    fi
    _ul_ipv6=$(scgkeg_get_config "$SCGKEG_DATA_DIR/offload.probe" ipv6_caveat 2>/dev/null || true)
    _ul_ipv6_note=""
    if [ "$_ul_ipv6" = "1" ]; then
        _ul_ipv6_note="; IPv6 traffic is unshaped, so the fraction is a lower bound for total upload"
    fi
    case "$_ul_verdict" in
        enforced)
            if [ -n "$_ul_reason" ]; then _ul_reason_text=" ($_ul_reason)"; else _ul_reason_text=""; fi
            if [ -n "$_ul_dropped" ] && [ "$_ul_dropped" -gt 0 ] 2>/dev/null; then
                _ul_let_through=$(scgkeg_let_through "${_ul_police:-0}" "$_ul_dropped" "${_ul_pkts:-0}")
                printf 'Upload limit: %s — enforced%s (probe: offered %s B, let-through ≈ %s B, %s packets dropped, pref %s%s)\n' "$_ul_configured" "$_ul_reason_text" "${_ul_police:-?}" "${_ul_let_through:-?}" "$_ul_dropped" "${_ul_pref:-?}" "$_ul_ipv6_note"
            else
                printf 'Upload limit: %s — enforced%s (probe: police saw %s%% of the upload, pref %s%s)\n' "$_ul_configured" "$_ul_reason_text" "${_ul_fraction:-?}" "${_ul_pref:-?}" "$_ul_ipv6_note"
            fi
            ;;
        bypassed)
            printf 'Upload limit: %s — NOT enforced (bypassed): police saw %s%% of the upload (police +%s B of interface +%s B, pref %s%s); the police stays installed — it only caps the non-offloaded residue\n' "$_ul_configured" "${_ul_fraction:-?}" "${_ul_police:-?}" "${_ul_rx:-?}" "${_ul_pref:-?}" "$_ul_ipv6_note"
            ;;
        partial)
            printf 'Upload limit: %s — NOT enforced (partial): police saw %s%% of the upload (police +%s B of interface +%s B, pref %s%s); the police stays installed — it only caps the traffic that reaches it\n' "$_ul_configured" "${_ul_fraction:-?}" "${_ul_police:-?}" "${_ul_rx-?}" "${_ul_pref:-?}" "$_ul_ipv6_note"
            ;;
        inconclusive)
            printf 'Upload limit: %s — unverified (%s — run a speed test, then re-probe)\n' "$_ul_configured" "${_ul_reason:-not enough traffic to judge}"
            ;;
        *)
            printf 'Upload limit: %s — unverified (unrecognised probe verdict: %s)\n' "$_ul_configured" "${_ul_verdict:-<empty>}"
            ;;
    esac
    return 0
}
# --- fq_codel leaf qdiscs ------------------------------------------------
# Every HTB class this module installs (the default class 1:10 and each
# per-device class 1:1xx) gets a fq_codel leaf qdisc, so the queue that
# builds up under a limit is managed by an AQM instead of growing
# unbounded (the v1.3.3-mv1 diagnostic showed ~182 KB HTB backlog /
# ~1.6 s queueing at 880 kbit/s with no leaf). A leaf lives at parent
# <classid> with handle <minor>:, e.g. class 1:10 carries
# `qdisc fq_codel 10: parent 1:10`. The leaf is best-effort and
# capability-gated: on a kernel without fq_codel the class still works
# without one. SCGKEG_FQ_CODEL_OVERRIDE forces the capability (1 =
# supported, 0 = unsupported) for tests; the engine records the probed
# outcome in data/qos.fq_codel.

# The handle a leaf qdisc takes under CLASSID ("1:10" -> "10:").
scgkeg_leaf_handle_for() {
    printf '%s:\n' "${1#*:}"
}

# True when `tc qdisc show` lists a fq_codel leaf under CLASSID on IFACE.
# The root line of a default fq_codel qdisc has no parent field, so it
# can never match here.
scgkeg_leaf_fq_codel_ok() {
    leaf_iface="${1:-}"
    leaf_class="${2:-}"
    scgkeg_valid_iface "$leaf_iface" || return 1
    [ -n "$leaf_class" ] || return 1
    scgkeg_tc qdisc show dev "$leaf_iface" 2>/dev/null | scgkeg_strip_noise | \
        "$SCGKEG_AWK" -v id="$leaf_class" '
            $1 == "qdisc" && $2 == "fq_codel" && $4 == "parent" && $5 == id { found = 1 }
            END { exit !found }'
}

# Number of fq_codel leaves parented under an HTB class (1:*) on IFACE.
scgkeg_fq_codel_leaf_count() {
    count_iface="${1:-}"
    scgkeg_valid_iface "$count_iface" || return 1
    scgkeg_tc qdisc show dev "$count_iface" 2>/dev/null | scgkeg_strip_noise | \
        "$SCGKEG_AWK" '
            $1 == "qdisc" && $2 == "fq_codel" && $4 == "parent" && $5 ~ /^1:/ { n++ }
            END { print n + 0 }'
}
# --- Per-device counter parsers (V2-A) -------------------------------------
# The two helpers below read a `tc -s` listing on stdin and print one row per
# kernel object the module owns. They are pure parsers: the caller runs tc
# once per direction and resolves the rows to MACs. Both spellings of the
# u32 match are understood: the dotted `match ip src 10.0.0.5/32` that
# `tc -p` prints and the hex `match 0aee02d9/ffffffff` of the default
# output. Interval expressions ({8}) are avoided: some old awks do not
# support them.
#
# Parse `tc -s class show` and print one `classid|bytes` line per device
# class (minor in SCGKEG_DEVICE_MINOR_BASE..MAX). The root and global
# classes are ignored; a class with no Sent line produces no row.
scgkeg_class_counters() {
    "$SCGKEG_AWK" -v base="$SCGKEG_DEVICE_MINOR_BASE" \
        -v max="$SCGKEG_DEVICE_MINOR_MAX" '
        /^class htb 1:/ {
            cur = ""
            if ($3 ~ /^1:[0-9]+$/) {
                split($3, a, ":")
                if (a[2] + 0 >= base && a[2] + 0 <= max) cur = $3
            }
        }
        /^ Sent [0-9]+ bytes/ && cur != "" {
            print cur "|" $2
            cur = ""
        }'
}

# Parse `tc -s filter show dev IF ingress` and print one
# `prio|src_ip|bytes|drops` line per per-device police slot (prio
# SCGKEG_INGRESS_PRIO_MIN..MAX). Sent bytes are the bytes the police saw
# (Branch S, confirmed on-device 2026-12-07); `bytes` here is the estimated
# delivered bytes — seen minus dropped packets at the mean seen-packet
# size — and `drops` is the packet count the police dropped, reported
# separately. The estimate overstates delivered bytes slightly on the
# assumption that dropped packets skew larger, the safe direction for a
# quota. The catch-all slot
# (pref 999) and netd's BPF slots (pref 2/3) are outside the range and never
# produce a row. A block with no Sent line (no counters) produces no row.
scgkeg_ingress_counters() {
    "$SCGKEG_AWK" -v min="$SCGKEG_INGRESS_PRIO_MIN" \
        -v max="$SCGKEG_INGRESS_PRIO_MAX" '
        /^filter / {
            pref = ""; src = ""
            for (i = 1; i <= NF; i++) {
                if ($i == "pref" || $i == "prio") pref = $(i + 1)
            }
        }
        {
            for (i = 1; i <= NF; i++) {
                if ($i == "src" && $(i + 1) ~ /^[0-9][0-9.]*(\/[0-9]+)?$/) {
                    src = $(i + 1)
                    sub(/\/.*/, "", src)
                } else if ($i == "match" && $(i + 1) ~ /^[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]\/ffffffff$/) {
                    h = tolower($(i + 1))
                    sub(/\/.*/, "", h)
                    src = ""
                    for (k = 1; k <= 7; k += 2) {
                        pair = substr(h, k, 2)
                        v = 0
                        for (j = 1; j <= 2; j++) {
                            c = substr(pair, j, 1)
                            v = v * 16 + index("0123456789abcdef", c) - 1
                        }
                        src = src (src == "" ? "" : ".") v
                    }
                }
            }
        }
        /^ Sent [0-9]+ bytes/ {
            if (pref != "" && pref + 0 >= min && pref + 0 <= max && src != "" && src != "0.0.0.0") {
                drops = 0
                for (i = 1; i <= NF; i++) {
                    if ($i == "(dropped" || $i == "dropped") drops = $(i + 1) + 0
                }
                # Branch S: Sent counts seen bytes, so report estimated
                # delivered bytes — seen minus dropped packets at the mean
                # seen-packet size. Guards: never below 0, never above
                # the seen bytes; no seen packets means no estimate.
                delivered = $2
                if (drops > 0 && $4 + 0 > 0) {
                    delivered = int($2 - drops * ($2 / $4))
                    if (delivered < 0) delivered = 0
                    if (delivered > $2) delivered = $2
                }
                print pref "|" src "|" delivered "|" drops
            }
            pref = ""; src = ""
        }'
}

# --- Single-writer lock --------------------------------------------------
# The supervisor, the WebUI bridge and a hand-run command all read-modify-write
# the same state files. One directory lock with stale-owner recovery stops two
# writers from interleaving. A child process that inherits SCGKEG_LOCK_HELD=1
# is already covered by its parent's lock.
# shellcheck disable=SC2120 # $1 is an optional timeout override; every
# current caller relies on SCGKEG_LOCK_TIMEOUT instead.
scgkeg_lock_take() {
    lock_timeout="${1:-${SCGKEG_LOCK_TIMEOUT:-20}}"
    [ "${SCGKEG_LOCK_HELD:-}" = "1" ] && return 0
    "$SCGKEG_MKDIR" -p "$SCGKEG_RUN_DIR" 2>/dev/null || true
    lock_waited=0
    while ! "$SCGKEG_MKDIR" "$SCGKEG_LOCK_DIR" 2>/dev/null; do
        lock_holder=$("$SCGKEG_CAT" "$SCGKEG_LOCK_DIR/pid" 2>/dev/null | "$SCGKEG_SED" -n '1p')
        if [ -n "$lock_holder" ] && scgkeg_valid_uint "$lock_holder" && \
            ! "$SCGKEG_KILL" -0 "$lock_holder" 2>/dev/null; then
            "$SCGKEG_RM" -rf "$SCGKEG_LOCK_DIR" 2>/dev/null || true
            scgkeg_log "removed stale state lock held by pid $lock_holder"
            continue
        fi
        if [ "$lock_waited" -ge "$lock_timeout" ]; then
            scgkeg_log "state lock timeout after ${lock_timeout}s"
            return 1
        fi
        "$SCGKEG_SLEEP" 1
        lock_waited=$((lock_waited + 1))
    done
    printf '%s\n' "$$" > "$SCGKEG_LOCK_DIR/pid" 2>/dev/null || true
    SCGKEG_LOCK_HELD=1
    export SCGKEG_LOCK_HELD
    return 0
}

scgkeg_lock_release() {
    [ "${SCGKEG_LOCK_HELD:-}" = "1" ] || return 0
    lock_holder=$("$SCGKEG_CAT" "$SCGKEG_LOCK_DIR/pid" 2>/dev/null | "$SCGKEG_SED" -n '1p')
    if [ "$lock_holder" = "$$" ]; then
        "$SCGKEG_RM" -rf "$SCGKEG_LOCK_DIR" 2>/dev/null || true
    fi
    SCGKEG_LOCK_HELD=0
    export SCGKEG_LOCK_HELD
    return 0
}

# --- Supervisor liveness --------------------------------------------------
# The supervisor (service.sh) records its PID and a heartbeat epoch in the
# run dir. These helpers let doctor.sh and qos_engine.sh tell a live
# supervisor from a dead one without signalling anything themselves.
scgkeg_service_pid() {
    _svc_pid=$("${SCGKEG_CAT:-cat}" "$SCGKEG_RUN_DIR/service.pid" 2>/dev/null | "${SCGKEG_SED:-sed}" -n '1p')
    case "$_svc_pid" in
        ''|*[!0-9]*) return 1 ;;
    esac
    "${SCGKEG_KILL:-kill}" -0 "$_svc_pid" 2>/dev/null || return 1
    [ -r "/proc/$_svc_pid/cmdline" ] || return 1
    _svc_cmdline=$("${SCGKEG_CAT:-cat}" "/proc/$_svc_pid/cmdline" 2>/dev/null || true)
    case "$_svc_cmdline" in
        *service.sh*) printf '%s\n' "$_svc_pid" ;;
        *) return 1 ;;
    esac
}

scgkeg_service_heartbeat_age() {
    [ -f "$SCGKEG_RUN_DIR/service.heartbeat" ] || return 1
    _svc_hb=$("${SCGKEG_CAT:-cat}" "$SCGKEG_RUN_DIR/service.heartbeat" 2>/dev/null | "${SCGKEG_SED:-sed}" -n '1p')
    case "$_svc_hb" in
        ''|*[!0-9]*) return 1 ;;
    esac
    _svc_now=$(scgkeg_now 2>/dev/null || true)
    case "$_svc_now" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "$_svc_now" -ge "$_svc_hb" ] || return 1
    printf '%s\n' "$((_svc_now - _svc_hb))"
}

scgkeg_service_interval() {
    _svc_interval=30
    if [ -f "$SCGKEG_CONFIG_DIR/settings.conf" ]; then
        _svc_configured=$("${SCGKEG_SED:-sed}" -n 's/^interval=//p' "$SCGKEG_CONFIG_DIR/settings.conf" 2>/dev/null | "${SCGKEG_SED:-sed}" -n '1p')
        case "$_svc_configured" in
            ''|*[!0-9]*) : ;;
            *)
                if [ "$_svc_configured" -ge 10 ] && [ "$_svc_configured" -le 3600 ]; then
                    _svc_interval="$_svc_configured"
                fi
            ;;
        esac
    fi
    printf '%s\n' "$_svc_interval"
}

scgkeg_service_stale_threshold() {
    _svc_interval=$(scgkeg_service_interval)
    printf '%s\n' "$((_svc_interval * 2 + 120))"
}

# Runtime environment detection (C-C1, scripts/discovery.sh): functions
# only — sourcing it never runs detection. Every worker that sources
# common.sh gets the recorded-environment helpers and the resolved
# SCGKEG_GETPROP / SCGKEG_UNAME / ... command variables.
# shellcheck disable=SC1090
[ -f "$SCGKEG_ROOT/scripts/discovery.sh" ] && . "$SCGKEG_ROOT/scripts/discovery.sh"


return 0 2>/dev/null || exit 0
