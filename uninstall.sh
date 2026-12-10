#!/system/bin/sh
# SCGKEG — KernelSU / KernelSU-Next uninstall cleanup
# Author: GEKA (@GEKA_EP)
# Channel: https://t.me/SCGKEG
#
# Conservative by design: the QoS engine removes only rules it recorded as its
# own. If the engine is missing, network state is left untouched rather than
# guessed at with a broad tc flush.

case "$0" in
    */*) MODDIR=${0%/*} ;;
    *) MODDIR=. ;;
esac
# This script sits at the module root, so MODDIR *is* the module root.
ROOTDIR=$MODDIR
[ -n "$ROOTDIR" ] || ROOTDIR=.
SCRIPTDIR="$ROOTDIR/scripts"

STATE_DIR="${SCGKEG_STATE_DIR:-/data/adb/ksu/scgkeg}"
RUN_DIR="$STATE_DIR/run"
LOG_DIR="$STATE_DIR/log"
LOG_FILE="$LOG_DIR/uninstall.log"
STOP_FILE="$RUN_DIR/stop"
LOCK_DIR="$RUN_DIR/service.lock"
PID_FILE="$RUN_DIR/service.pid"
HEARTBEAT_FILE="$RUN_DIR/service.heartbeat"
QOS="$SCRIPTDIR/qos_engine.sh"
PORTAL="$SCRIPTDIR/portal.sh"

KSU_BUSYBOX="/data/adb/ksu/bin/busybox"
if [ -x "$KSU_BUSYBOX" ]; then
    PATH="/data/adb/ksu/bin:/data/adb/ksu/bin/ksu:$PATH"
    export PATH
fi

mkdir -p "$RUN_DIR" "$LOG_DIR" 2>/dev/null || true

# Resolve `date` the way common.sh does (PATH, then the system locations,
# then KernelSU BusyBox): this script runs before common.sh is available,
# and a missing `date` used to silently empty every log timestamp (audit
# 13.7). When no date binary exists at all the timestamp is the literal
# string "no-date", so the gap is visible instead of silent.
BOOT_DATE=$(command -v date 2>/dev/null || true)
if [ -z "$BOOT_DATE" ]; then
    for _date_path in /system/bin/date /system/xbin/date /vendor/bin/date; do
        if [ -x "$_date_path" ]; then BOOT_DATE="$_date_path"; break; fi
    done
fi
if [ -z "$BOOT_DATE" ] && [ -x "$KSU_BUSYBOX" ]; then
    # shellcheck disable=SC2086 # word-splitting the applet list is intended
    for _bb_applet in $("$KSU_BUSYBOX" --list 2>/dev/null || true); do
        [ "$_bb_applet" = "date" ] && BOOT_DATE="$KSU_BUSYBOX date"
    done
fi
unset _date_path _bb_applet

# Timestamp for log lines (UTC, C-C12): the resolved `date`, or "no-date"
# when none exists.
boot_stamp() {
    if [ -n "$BOOT_DATE" ]; then
        # shellcheck disable=SC2086 # BOOT_DATE may be "busybox date"
        $BOOT_DATE -u '+%Y-%m-%d %H:%M:%S' 2>/dev/null || printf 'no-date\n'
    else
        printf 'no-date\n'
    fi
}

log() {
    printf '[%s] %s\n' "$(boot_stamp)" "$*" >> "$LOG_FILE" 2>/dev/null || true
}

run_sh() {
    script="$1"
    shift
    [ -f "$script" ] || return 127
    if [ -x "$KSU_BUSYBOX" ]; then
        ASH_STANDALONE=1 "$KSU_BUSYBOX" sh "$script" "$@"
    else
        "${SCGKEG_SH:-/system/bin/sh}" "$script" "$@"
    fi
}

# Supervisor interval, from settings.conf with the same [10, 3600]
# clamp as service.sh; the uninstall deadline is INTERVAL + 30 s.
INTERVAL=30
if [ -f "$STATE_DIR/config/settings.conf" ]; then
    configured=$(sed -n 's/^interval=//p' "$STATE_DIR/config/settings.conf" 2>/dev/null | sed -n '1p')
    case "$configured" in
        ''|*[!0-9]*) : ;;
        *) [ "$configured" -ge 10 ] && [ "$configured" -le 3600 ] && INTERVAL="$configured" ;;
    esac
fi

# Test-only deadline override (unset in production).
DEADLINE=$((INTERVAL + 30))
case "$SCGKEG_UNINSTALL_DEADLINE_SECS" in
    ''|*[!0-9]*) : ;;
    *) DEADLINE="$SCGKEG_UNINSTALL_DEADLINE_SECS" ;;
esac

# Resolve kill to a real executable when one exists on PATH: dash's
# command -v kill only finds the builtin, so a mock kill earlier in
# PATH would never be found. Fall back to the builtin name.
KILL_CMD=""
_old_ifs="$IFS"
IFS=:
for _kill_dir in $PATH; do
    if [ -x "$_kill_dir/kill" ]; then
        KILL_CMD="$_kill_dir/kill"
        break
    fi
done
IFS="$_old_ifs"
if [ -z "$KILL_CMD" ]; then
    # shellcheck disable=SC2209 # fall back to the shell builtin kill
    KILL_CMD=kill
fi
log "uninstall cleanup started; module=$ROOTDIR"

# Stop the supervisor and verify it is actually dead before touching
# state (audit 3.6): the old code only waited for the lock dir and
# then proceeded even with a live supervisor.
: > "$STOP_FILE" 2>/dev/null || log "WARNING: could not create stop marker"

_sup_pid=""
if [ -f "$PID_FILE" ]; then
    _sup_pid=$(sed -n '1p' "$PID_FILE" 2>/dev/null || true)
fi
_sup_alive=0
case "$_sup_pid" in
    ''|*[!0-9]*) _sup_pid="" ;;
    *)
        if "$KILL_CMD" -0 "$_sup_pid" 2>/dev/null; then
            if [ -r "/proc/$_sup_pid/cmdline" ]; then
                if tr '\0' ' ' < "/proc/$_sup_pid/cmdline" 2>/dev/null | grep -q 'service.sh'; then
                    _sup_alive=1
                fi
            fi
        fi
        ;;
esac

if [ "$_sup_alive" = "1" ]; then
    log "stopping service supervisor (pid $_sup_pid)"
    "$KILL_CMD" -TERM "$_sup_pid" 2>/dev/null || true
    _waited=0
    while [ "$_waited" -lt "$DEADLINE" ]; do
        if ! "$KILL_CMD" -0 "$_sup_pid" 2>/dev/null && [ ! -d "$LOCK_DIR" ]; then
            break
        fi
        sleep 1
        _waited=$((_waited + 1))
    done
    if "$KILL_CMD" -0 "$_sup_pid" 2>/dev/null || [ -d "$LOCK_DIR" ]; then
        log "service supervisor (pid $_sup_pid) did not stop within ${DEADLINE}s; sending KILL"
        "$KILL_CMD" -KILL "$_sup_pid" 2>/dev/null || true
        _waited=0
        while [ "$_waited" -lt 10 ]; do
            if ! "$KILL_CMD" -0 "$_sup_pid" 2>/dev/null && [ ! -d "$LOCK_DIR" ]; then
                break
            fi
            sleep 1
            _waited=$((_waited + 1))
        done
    fi
    if "$KILL_CMD" -0 "$_sup_pid" 2>/dev/null || [ -d "$LOCK_DIR" ]; then
        log "ERROR: service supervisor (pid $_sup_pid) is still running; refusing to remove state"
        exit 1
    fi
    log "service supervisor stopped"
elif [ -d "$LOCK_DIR" ]; then
    # No PID file (old supervisor): wait on the lock dir alone.
    _waited=0
    while [ -d "$LOCK_DIR" ] && [ "$_waited" -lt "$DEADLINE" ]; do
        sleep 1
        _waited=$((_waited + 1))
    done
    if [ -d "$LOCK_DIR" ]; then
        log "WARNING: service lock remained after ${DEADLINE}s; continuing conservatively"
        else
        log "service supervisor stopped"
    fi
fi

# The captive portal gate first, while its state record still exists: the
# record holds the interface the jump was installed on, and a gate left in
# FORWARD after the state is gone is the case that leaves a hotspot unable to
# pass traffic until the next reboot.
if [ -f "$PORTAL" ]; then
    if run_sh "$PORTAL" down >> "$LOG_FILE" 2>&1; then
        log "captive portal gate removed"
    else
        log "WARNING: portal down returned non-zero; the gate may stay until reboot"
    fi
else
    log "WARNING: portal.sh is missing; a captive portal gate would stay until reboot"
fi

CLEANUP_OK=0
if [ -f "$QOS" ]; then
    if run_sh "$QOS" cleanup >> "$LOG_FILE" 2>&1; then
        CLEANUP_OK=1
        log "owned QoS cleanup completed"
    else
        log "WARNING: QoS cleanup returned non-zero; no broad tc flush performed"
    fi
else
    log "WARNING: qos_engine.sh is missing; leaving traffic-control state untouched"
fi

# The supervisor is verified dead: remove the stop file, the PID and
# heartbeat files and any lock leftovers (re-check the PID first).
if [ -n "$_sup_pid" ]; then
    if "$KILL_CMD" -0 "$_sup_pid" 2>/dev/null; then
        log "ERROR: service supervisor (pid $_sup_pid) is alive again; refusing to remove state"
        exit 1
    fi
fi
rm -f "$STOP_FILE" "$RUN_DIR/module_root" "$PID_FILE" "$HEARTBEAT_FILE" 2>/dev/null || true
rm -rf "$LOCK_DIR" 2>/dev/null || true
# The recorded policy is the only way to remove rules later. If cleanup did not
# succeed, keep it: a stale qdisc with no record is worse than a small leftover
# folder, and the user can reinstall and run cleanup again.
if [ "$CLEANUP_OK" = "1" ]; then
    if rm -rf "$STATE_DIR" 2>/dev/null; then
        :
    else
        log "WARNING: could not remove persistent state directory $STATE_DIR"
    fi
else
    printf 'cleanup failed at %s\n' "$(boot_stamp)" > "$RUN_DIR/cleanup.pending" 2>/dev/null || true
    log "state kept at $STATE_DIR because traffic-control cleanup did not complete; reinstall and run cleanup again"
fi

exit 0
