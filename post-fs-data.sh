#!/system/bin/sh
# SCGKEG — KernelSU / KernelSU-Next early-boot initialization
# Author: GEKA (@GEKA_EP)
# Channel: https://t.me/SCGKEG
#
# Filesystem preparation only. Android networking is not ready this early, so
# no interface probing and no tc work happens here; the late-start service owns
# runtime reconciliation.

case "$0" in
    */*) MODDIR=${0%/*} ;;
    *) MODDIR=. ;;
esac
# This script sits at the module root, so MODDIR *is* the module root.
ROOTDIR=$MODDIR
[ -n "$ROOTDIR" ] || ROOTDIR=.

STATE_DIR="/data/adb/ksu/scgkeg"
CONFIG_DIR="$STATE_DIR/config"
DATA_DIR="$STATE_DIR/data"
RUN_DIR="$STATE_DIR/run"
LOG_DIR="$STATE_DIR/log"
BACKUP_DIR="$STATE_DIR/backup"

KSU_BUSYBOX="/data/adb/ksu/bin/busybox"
if [ -x "$KSU_BUSYBOX" ]; then
    PATH="/data/adb/ksu/bin:/data/adb/ksu/bin/ksu:$PATH"
    export PATH
fi

mkdir -p "$CONFIG_DIR" "$DATA_DIR" "$RUN_DIR" "$LOG_DIR" "$BACKUP_DIR" 2>/dev/null || exit 1

LOG_FILE="$LOG_DIR/boot.log"
log() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" "$*" >> "$LOG_FILE" 2>/dev/null || true
}

chmod 0700 "$STATE_DIR" "$CONFIG_DIR" "$DATA_DIR" "$RUN_DIR" "$LOG_DIR" "$BACKUP_DIR" 2>/dev/null || true
chmod 0600 "$LOG_FILE" 2>/dev/null || true

if [ ! -f "$CONFIG_DIR/schema.version" ]; then
    printf '1\n' > "$CONFIG_DIR/schema.version" 2>/dev/null || {
        log "ERROR: unable to create schema.version"
        exit 1
    }
    chmod 0600 "$CONFIG_DIR/schema.version" 2>/dev/null || true
fi

for state_file in global.conf devices.conf qos.devices; do
    if [ ! -e "$DATA_DIR/$state_file" ]; then
        : > "$DATA_DIR/$state_file" 2>/dev/null || {
            log "ERROR: unable to create $DATA_DIR/$state_file"
            exit 1
        }
        chmod 0600 "$DATA_DIR/$state_file" 2>/dev/null || true
    fi
done

rm -f "$RUN_DIR/stop" 2>/dev/null || true
rm -rf "$RUN_DIR/service.lock" 2>/dev/null || true

printf '%s\n' "$ROOTDIR" > "$RUN_DIR/module_root" 2>/dev/null || true
chmod 0600 "$RUN_DIR/module_root" 2>/dev/null || true

missing=""
for script in common.sh hotspot.sh qos_engine.sh device_manager.sh analytics.sh database.sh doctor.sh webui_job.sh; do
    [ -f "$ROOTDIR/scripts/$script" ] || missing="$missing $script"
done
[ -z "$missing" ] || log "WARNING: missing module scripts:$missing"

log "post-fs-data initialization complete; module=$ROOTDIR"
exit 0
