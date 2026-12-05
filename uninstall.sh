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

STATE_DIR="/data/adb/ksu/scgkeg"
RUN_DIR="$STATE_DIR/run"
LOG_DIR="$STATE_DIR/log"
LOG_FILE="$LOG_DIR/uninstall.log"
STOP_FILE="$RUN_DIR/stop"
LOCK_DIR="$RUN_DIR/service.lock"
QOS="$SCRIPTDIR/qos_engine.sh"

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
        /system/bin/sh "$script" "$@"
    fi
}

log "uninstall cleanup started; module=$ROOTDIR"

: > "$STOP_FILE" 2>/dev/null || log "WARNING: could not create stop marker"

waited=0
while [ -d "$LOCK_DIR" ] && [ "$waited" -lt 10 ]; do
    sleep 1
    waited=$((waited + 1))
done

if [ -d "$LOCK_DIR" ]; then
    log "WARNING: service lock remained after ${waited}s; continuing conservatively"
else
    log "service supervisor stopped"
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

rm -f "$STOP_FILE" "$RUN_DIR/module_root" 2>/dev/null || true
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
