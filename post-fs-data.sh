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

# Timestamp for log lines: the resolved `date`, or "no-date" when none exists.
boot_stamp() {
    if [ -n "$BOOT_DATE" ]; then
        # shellcheck disable=SC2086 # BOOT_DATE may be "busybox date"
        $BOOT_DATE '+%Y-%m-%d %H:%M:%S' 2>/dev/null || printf 'no-date\n'
    else
        printf 'no-date\n'
    fi
}

log() {
    printf '[%s] %s\n' "$(boot_stamp)" "$*" >> "$LOG_FILE" 2>/dev/null || true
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
for script in common.sh hotspot.sh qos_engine.sh device_manager.sh analytics.sh database.sh doctor.sh; do
    [ -f "$ROOTDIR/scripts/$script" ] || missing="$missing $script"
done
[ -z "$missing" ] || log "WARNING: missing module scripts:$missing"

log "post-fs-data initialization complete; module=$ROOTDIR"
exit 0
