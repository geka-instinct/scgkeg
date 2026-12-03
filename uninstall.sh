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
ROOTDIR=${MODDIR%/*}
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

log() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" "$*" >> "$LOG_FILE" 2>/dev/null || true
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

if [ -f "$QOS" ]; then
    if run_sh "$QOS" cleanup >> "$LOG_FILE" 2>&1; then
        log "owned QoS cleanup completed"
    else
        log "WARNING: QoS cleanup returned non-zero; no broad tc flush performed"
    fi
else
    log "WARNING: qos_engine.sh is missing; leaving traffic-control state untouched"
fi

rm -f "$STOP_FILE" "$RUN_DIR/module_root" 2>/dev/null || true
rm -rf "$LOCK_DIR" 2>/dev/null || true

if rm -rf "$STATE_DIR" 2>/dev/null; then
    :
else
    log "WARNING: could not remove persistent state directory $STATE_DIR"
fi

exit 0
