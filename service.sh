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

STATE_DIR="/data/adb/ksu/scgkeg"
RUN_DIR="$STATE_DIR/run"
LOG_DIR="$STATE_DIR/log"
LOG_FILE="$LOG_DIR/service.log"
LOCK_DIR="$RUN_DIR/service.lock"
STOP_FILE="$RUN_DIR/stop"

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
        /system/bin/sh "$script" "$@"
    fi
}

cleanup() {
    rm -rf "$LOCK_DIR" 2>/dev/null || true
    rm -f "$STOP_FILE" 2>/dev/null || true
    log "service supervisor stopped"
}

trap cleanup EXIT INT TERM HUP

if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    log "another service supervisor is already running; exiting"
    exit 0
fi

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
QUOTAS="$SCRIPTDIR/quotas.sh"
OFFLOAD="$SCRIPTDIR/offload.sh"
PROBE="$SCRIPTDIR/datapath_probe.sh"

log "service supervisor started; module=$ROOTDIR boot_wait=${boot_wait}s interval=${INTERVAL}s"

last_iface=""
last_problem=""
while [ ! -e "$STOP_FILE" ]; do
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
            # Expire due timers before the reconcile, so a limit whose timer ran
            # out while the phone was off is never re-applied.
            if [ -f "$TIMERS" ]; then
                run_sh "$TIMERS" tick >> "$LOG_FILE" 2>&1 || log "timer tick returned non-zero"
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
                run_sh "$PROBE" auto >> "$LOG_FILE" 2>&1 &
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

    sleep "$INTERVAL"
done

exit 0
