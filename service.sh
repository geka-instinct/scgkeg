#!/system/bin/sh
# SCGKEG — KernelSU / KernelSU-Next late-start service supervisor
# Author: GEKA (@GEKA_EP)
# Channel: https://t.me/SCGKEG
#
# One supervisor process. Each worker runs as its own process so a failure is
# contained and logged instead of taking the loop down. The loop interval is
# configurable (settings.conf: interval, default 30 s); the old hard-coded 5 s
# re-applied the whole qdisc every five seconds, which dropped packets and
# rewrote flash constantly.

case "$0" in
    */*) MODDIR=${0%/*} ;;
    *) MODDIR=. ;;
esac
# This script sits at the module root, so MODDIR *is* the module root.
ROOTDIR=$MODDIR
[ -n "$ROOTDIR" ] || ROOTDIR=.
SCRIPTDIR="$ROOTDIR/scripts"

KSU_BUSYBOX="/data/adb/ksu/bin/busybox"
if [ -x "$KSU_BUSYBOX" ]; then
    PATH="/data/adb/ksu/bin:/data/adb/ksu/bin/ksu:$PATH"
    export PATH
fi

STATE_DIR="${SCGKEG_STATE_DIR:-/data/adb/ksu/scgkeg}"
RUN_DIR="$STATE_DIR/run"
LOG_DIR="$STATE_DIR/log"
LOG_FILE="$LOG_DIR/service.log"
LOCK_DIR="$RUN_DIR/service.lock"
STOP_FILE="$RUN_DIR/stop"
PID_FILE="$RUN_DIR/service.pid"
HEARTBEAT_FILE="$RUN_DIR/service.heartbeat"

SCGKEG_ROOT="$ROOTDIR"
SCGKEG_STATE_DIR="$STATE_DIR"
SCGKEG_LOG_FILE="$LOG_FILE"
export SCGKEG_ROOT SCGKEG_STATE_DIR SCGKEG_LOG_FILE

mkdir -p "$RUN_DIR" "$LOG_DIR" 2>/dev/null || exit 1

COMMON="$SCRIPTDIR/common.sh"
if [ -f "$COMMON" ]; then
    # shellcheck disable=SC1090
    . "$COMMON" 2>/dev/null || true
fi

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

supervisor_alive() {
    _pid="$1"
    case "$_pid" in
        '' | *[!0-9]*) return 1 ;;
    esac
    kill -0 "$_pid" 2>/dev/null || return 1
    [ -r "/proc/$_pid/cmdline" ] || return 1
    tr '\0' ' ' < "/proc/$_pid/cmdline" 2>/dev/null | grep -q 'service.sh'
}

write_pid() {
    printf '%s\n' "$$" > "$PID_FILE" 2>/dev/null || true
    chmod 0600 "$PID_FILE" 2>/dev/null || true
}

write_heartbeat() {
    _now=""
    if command -v scgkeg_now >/dev/null 2>&1; then
        _now="$(scgkeg_now 2>/dev/null)" || _now=""
    fi
    if [ -z "$_now" ]; then
                if [ -n "$BOOT_DATE" ]; then
                    # shellcheck disable=SC2086 # BOOT_DATE may be "busybox date"
                    _now=$($BOOT_DATE +%s 2>/dev/null || true)
         fi
    fi
    [ -n "$_now" ] || return 0
    printf '%s\n' "$_now" > "$HEARTBEAT_FILE" 2>/dev/null || true
    chmod 0600 "$HEARTBEAT_FILE" 2>/dev/null || true
}

cleanup() {
    # Ownership-checked and idempotent: only remove the lock, PID file,
    # heartbeat and stop file when this process owns them, so a second instance that failed to take the lock never deletes the running
    # supervisor's lock (T2). The signal traps exit; EXIT alone only cleans up (T1).
    if [ -n "$probe_pid" ]; then
        if kill -0 "$probe_pid" 2>/dev/null; then
            kill -TERM "$probe_pid" 2>/dev/null || true
            wait "$probe_pid" 2>/dev/null || true
        fi
        probe_pid=""
    fi
    _owned=0
    if [ "$LOCK_OWNED" = "1" ]; then
        _owned=1
    fi
    if [ -f "$PID_FILE" ]; then
        _pid=$(sed -n '1p' "$PID_FILE" 2>/dev/null || true)
        if [ "$_pid" = "$$" ]; then
            _owned=1
        fi
    fi
    if [ "$_owned" = "1" ]; then
        rm -rf "$LOCK_DIR" 2>/dev/null || true
        rm -f "$PID_FILE" "$HEARTBEAT_FILE" "$STOP_FILE" 2>/dev/null || true
        LOCK_OWNED=""
    fi
    log "service supervisor stopped"
}
LOCK_OWNED=""
probe_pid=""

if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    # Stale-lock recovery: a lock whose PID is dead, or is not a
    # supervisor, is left over from a crashed run; remove it and retry
    # once. A live supervisor, or a lock with no PID file at all, is
    # left alone.
    _stale_pid=""
    if [ -f "$PID_FILE" ]; then
        _stale_pid=$(sed -n '1p' "$PID_FILE" 2>/dev/null || true)
    fi
    if [ -z "$_stale_pid" ]; then
        log "another service supervisor is already running (no pid file); exiting"
        exit 0
    elif supervisor_alive "$_stale_pid"; then
        log "another service supervisor is already running (pid $_stale_pid)"
        exit 0
    else
        log "removing stale service lock (pid $_stale_pid)"
        rm -rf "$LOCK_DIR" 2>/dev/null || true
        rm -f "$PID_FILE" "$HEARTBEAT_FILE" 2>/dev/null || true
        if ! mkdir "$LOCK_DIR" 2>/dev/null; then
            log "another service supervisor is already running; exiting"
            exit 0
        fi
    fi
fi
LOCK_OWNED=1
write_pid
write_heartbeat
# The traps are registered only after the lock is taken and the PID is
# written, so a second instance that fails the lock exits without
# running cleanup (T2). The signal traps exit; EXIT alone only cleans up (T1).
# LOCK_OWNED and probe_pid are set above; the trap line references them.
# shellcheck disable=SC2154
trap cleanup EXIT
trap 'cleanup; exit 143' INT TERM HUP


boot_wait=0
while [ "$("${SCGKEG_GETPROP:-getprop}" sys.boot_completed 2>/dev/null)" != "1" ] && [ "$boot_wait" -lt 90 ]; do
    sleep 2
    boot_wait=$((boot_wait + 2))
done

if [ "$(id -u 2>/dev/null)" != "0" ]; then
    log "ERROR: service is not running as root; refusing privileged operations"
    exit 1
fi

INTERVAL=30
if [ -f "$STATE_DIR/config/settings.conf" ]; then
    configured=$(sed -n 's/^interval=//p' "$STATE_DIR/config/settings.conf" 2>/dev/null | sed -n '1p')
    case "$configured" in
        ''|*[!0-9]*) : ;;
        *) [ "$configured" -ge 10 ] && [ "$configured" -le 3600 ] && INTERVAL="$configured" ;;
    esac
fi

HOTSPOT="$SCRIPTDIR/hotspot.sh"
QOS="$SCRIPTDIR/qos_engine.sh"
DEVICES="$SCRIPTDIR/device_manager.sh"
ANALYTICS="$SCRIPTDIR/analytics.sh"
TIMERS="$SCRIPTDIR/timers.sh"
SCHEDULE_TICK="$SCRIPTDIR/schedule_tick.sh"
FAIRSHARE="$SCRIPTDIR/fairshare.sh"
UPGRADE_GUARD="$SCRIPTDIR/upgrade_guard.sh"
QUOTAS="$SCRIPTDIR/quotas.sh"
OFFLOAD="$SCRIPTDIR/offload.sh"
PROBE="$SCRIPTDIR/datapath_probe.sh"
PORTAL="$SCRIPTDIR/portal.sh"

log "service supervisor started; module=$ROOTDIR boot_wait=${boot_wait}s interval=${INTERVAL}s"

last_iface=""
last_problem=""
while [ ! -e "$STOP_FILE" ]; do
    write_pid
    write_heartbeat
    # Reap a probe from the previous cycle if it finished; a live probe
    # is left alone.
    if [ -n "$probe_pid" ]; then
        _probe_dead=0
        if [ -r "/proc/$probe_pid/stat" ]; then
            _probe_state=$(sed -n 's/^.*) \([A-Za-z]\).*/\1/p' "/proc/$probe_pid/stat" 2>/dev/null || true)
            [ "$_probe_state" = "Z" ] && _probe_dead=1
        elif ! kill -0 "$probe_pid" 2>/dev/null; then
            _probe_dead=1
        fi
        if [ "$_probe_dead" = "1" ]; then
            wait "$probe_pid" 2>/dev/null || true
            probe_pid=""
        fi
    fi
    
    if [ -f "$HOTSPOT" ]; then
        run_sh "$HOTSPOT" reconcile >> "$LOG_FILE" 2>&1
        rc=$?
        iface=""
        [ -f "$RUN_DIR/active_iface" ] && iface=$(sed -n '1p' "$RUN_DIR/active_iface" 2>/dev/null)
        if [ "$rc" -ne 0 ]; then
            [ "$last_problem" = "no-interface" ] || log "no hotspot interface right now; waiting"
            last_problem="no-interface"
            last_iface=""
        else
            if [ "$iface" != "$last_iface" ]; then
                log "hotspot interface active: $iface"
                last_iface="$iface"
            fi
            last_problem=""
            if [ -f "$DEVICES" ]; then
                run_sh "$DEVICES" refresh >> "$LOG_FILE" 2>&1 || log "device refresh returned non-zero"
            fi
            # A module update can change the shape of the state, and the user
            # is never asked before it happens. The guard writes a backup the
            # first time a new version runs, before anything below reads the
            # files. It is silent when the version has not changed.
            if [ -f "$UPGRADE_GUARD" ]; then
                run_sh "$UPGRADE_GUARD" check >> "$LOG_FILE" 2>&1 || log "upgrade guard returned non-zero"
            fi
            # Expire due timers before the reconcile, so a limit whose timer ran
            # out while the phone was off is never re-applied.
            if [ -f "$TIMERS" ]; then
                run_sh "$TIMERS" tick >> "$LOG_FILE" 2>&1 || log "timer tick returned non-zero"
            fi
            # Schedules before the reconcile, for the same reason timers are:
            # a window that started or ended while the phone was off must be
            # settled before the policy is reconciled against the kernel. The
            # pass is silent when no window changes, so it costs one test and
            # one read per cycle.
            if [ -f "$SCHEDULE_TICK" ]; then
                run_sh "$SCHEDULE_TICK" run >> "$LOG_FILE" 2>&1 || log "schedule tick returned non-zero"
            fi
            # Fair sharing follows the devices every cycle, after the windows
            # are settled and before the reconcile, so a device that joined or
            # left is counted before the policy is written.
            if [ -f "$FAIRSHARE" ]; then
                run_sh "$FAIRSHARE" tick >> "$LOG_FILE" 2>&1 || log "fairshare tick returned non-zero"
            fi
            if [ -f "$QOS" ]; then
                run_sh "$QOS" reconcile >> "$LOG_FILE" 2>&1 || log "qos reconcile returned non-zero"
            fi
            if [ -f "$OFFLOAD" ]; then
                run_sh "$OFFLOAD" ensure >> "$LOG_FILE" 2>&1 || true
            fi
            if [ -f "$ANALYTICS" ]; then
                run_sh "$ANALYTICS" sample >> "$LOG_FILE" 2>&1 || true
            fi
            if [ -f "$PROBE" ]; then
                # The upload capability probe (U1): runs once after a
                # limit is applied and client traffic has flowed, in the
                # background so the supervisor loop never waits for its
                # 30 s window. It only records a verdict; it never
                # blocks or changes an apply.
                (exec "${SCGKEG_SH:-/system/bin/sh}" "$PROBE" auto >> "$LOG_FILE" 2>&1) &
                                probe_pid=$!
                fi
            # Quotas run last: they evaluate the fresh counters the sample
            # just folded, after timers and the QoS reconcile have settled.
            if [ -f "$QUOTAS" ]; then
                run_sh "$QUOTAS" tick >> "$LOG_FILE" 2>&1 || true
            fi
        fi
    else
        log "WARNING: hotspot.sh is missing from $SCRIPTDIR"
    fi

    # The captive portal is ticked every cycle, with or without a hotspot:
    # with one it re-arms a dead server, without one it takes a leftover gate
    # down instead of leaving the next hotspot half-broken.
    if [ -f "$PORTAL" ]; then
        run_sh "$PORTAL" tick >> "$LOG_FILE" 2>&1 || log "portal tick returned non-zero"
    fi

        # Sleep in 1 s slices so a stop request is noticed within ~1 s at
    # any interval instead of only after the whole INTERVAL.
    _slept=0
    while [ "$_slept" -lt "$INTERVAL" ] && [ ! -e "$STOP_FILE" ]; do
        sleep 1
        _slept=$((_slept + 1))
        done
    done
    

exit 0
