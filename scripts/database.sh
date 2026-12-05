#!/system/bin/sh
# SCGKEG — versioned persistence layer
# Author: GEKA (@GEKA_EP)
# Channel: https://t.me/SCGKEG
#
# Commands:
#   init                 initialize state files
#   get FILE KEY         read one KEY=value entry
#   set FILE KEY VALUE   atomically replace one entry
#   delete FILE KEY      atomically remove one entry
#   list FILE            print a state file
#   backup               create a timestamped backup
#   repair               restore the newest valid backup
#   migrate              ensure the current schema marker exists
#
# Line-oriented and BusyBox friendly. Values are escaped for newlines,
# backslashes and the field separator, and are never evaluated as shell code.

case "$0" in
    */*) MODDIR=${0%/*} ;;
    *) MODDIR=. ;;
esac
# ${MODDIR%/*} leaves a bare "scripts" unchanged when the script is invoked
# with a relative path, so handle both shapes explicitly.
case "$MODDIR" in
    */*) ROOTDIR=${MODDIR%/*} ;;
    *) ROOTDIR=. ;;
esac
[ -n "$ROOTDIR" ] || ROOTDIR=.
SCGKEG_ROOT="$ROOTDIR"
export SCGKEG_ROOT

COMMON="$ROOTDIR/scripts/common.sh"
[ -f "$COMMON" ] || { printf 'database.sh: common.sh is missing\n' >&2; exit 1; }
# shellcheck disable=SC1090
. "$COMMON" || exit 1
scgkeg_init_state || exit 1

SCHEMA_VERSION=1
SCHEMA_FILE="$SCGKEG_CONFIG_DIR/schema.version"
BACKUP_DIR="$SCGKEG_STATE_DIR/backup"

# The pre-apply snapshot (data/qos.snapshot) is engine state, not
# versioned config: it describes the policy in force before one apply,
# and a stale snapshot must never roll back a newer policy. It is not in
# valid_file on purpose — backup/repair never touch it.
valid_file() {
    case "$1" in
        global|global.conf) printf '%s/global.conf\n' "$SCGKEG_DATA_DIR" ;;
        devices|devices.conf) printf '%s/devices.conf\n' "$SCGKEG_DATA_DIR" ;;
        qos|qos.devices) printf '%s/qos.devices\n' "$SCGKEG_DATA_DIR" ;;
        device.bind) printf '%s/device.bind\n' "$SCGKEG_DATA_DIR" ;;
        timers.conf) printf '%s/timers.conf\n' "$SCGKEG_DATA_DIR" ;;
        global.up.conf) printf '%s/global.up.conf\n' "$SCGKEG_DATA_DIR" ;;
        qos.devices.up) printf '%s/qos.devices.up\n' "$SCGKEG_DATA_DIR" ;;
        quotas.conf) printf '%s/quotas.conf\n' "$SCGKEG_DATA_DIR" ;;
        quotas.state) printf '%s/quotas.state\n' "$SCGKEG_DATA_DIR" ;;
        qos.devices.v6) printf '%s/qos.devices.v6\n' "$SCGKEG_DATA_DIR" ;;
        qos.devices.up.v6) printf '%s/qos.devices.up.v6\n' "$SCGKEG_DATA_DIR" ;;
        devices.v6) printf '%s/devices.v6\n' "$SCGKEG_DATA_DIR" ;;
        analytics.devices) printf '%s/analytics.devices\n' "$SCGKEG_DATA_DIR" ;;
        settings|settings.conf) printf '%s/settings.conf\n' "$SCGKEG_CONFIG_DIR" ;;
        *) return 1 ;;
    esac
}

valid_key() {
    case "${1:-}" in
        ''|*[!A-Za-z0-9._-]*) return 1 ;;
        [0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

escape_value() {
    printf '%s' "$1" | "$SCGKEG_SED" 's/\\/\\\\/g; s/|/\\p/g; s/\r/\\r/g; s/\n/\\n/g'
}

unescape_value() {
    printf '%s\n' "$1" | "$SCGKEG_SED" 's/\\p/|/g; s/\\n/\n/g; s/\\r/\r/g; s/\\\\/\\/g'
}

init_db() {
    "$SCGKEG_MKDIR" -p "$SCGKEG_CONFIG_DIR" "$SCGKEG_DATA_DIR" "$BACKUP_DIR" || return 1
    [ -f "$SCHEMA_FILE" ] || printf '%s\n' "$SCHEMA_VERSION" > "$SCHEMA_FILE" || return 1
    for file in global.conf devices.conf qos.devices settings.conf; do
        target=$(valid_file "$file") || return 1
        [ -e "$target" ] || : > "$target" || return 1
        "$SCGKEG_CHMOD" 0600 "$target" 2>/dev/null || true
    done
    "$SCGKEG_CHMOD" 0600 "$SCHEMA_FILE" 2>/dev/null || true
    scgkeg_log "database initialized: schema=$SCHEMA_VERSION"
}

get_value() {
    target=$(valid_file "${1:-}") || return 2
    valid_key "${2:-}" || return 2
    [ -f "$target" ] || return 1
    value=$("$SCGKEG_SED" -n "s/^${2}=//p" "$target" 2>/dev/null | "$SCGKEG_SED" -n '1p')
    [ -n "$value" ] || return 1
    unescape_value "$value"
}

set_value() {
    target=$(valid_file "${1:-}") || return 2
    key="${2:-}"
    value="${3:-}"
    valid_key "$key" || return 2
    init_db >/dev/null 2>&1 || return 1
    temp="${target}.new.$$"
    if [ -f "$target" ]; then
        "$SCGKEG_AWK" -F'=' -v key="$key" '$1 != key' "$target" > "$temp" || return 1
    else
        : > "$temp" || return 1
    fi
    escaped=$(escape_value "$value")
    printf '%s=%s\n' "$key" "$escaped" >> "$temp" || { "$SCGKEG_RM" -f "$temp"; return 1; }
    "$SCGKEG_CHMOD" 0600 "$temp" 2>/dev/null || true
    "$SCGKEG_MV" -f "$temp" "$target" 2>/dev/null || return 1
    scgkeg_log "database value updated: file=$1 key=$key"
}

delete_value() {
    target=$(valid_file "${1:-}") || return 2
    valid_key "${2:-}" || return 2
    [ -f "$target" ] || return 0
    temp="${target}.new.$$"
    "$SCGKEG_AWK" -F'=' -v key="$2" '$1 != key' "$target" > "$temp" || return 1
    "$SCGKEG_CHMOD" 0600 "$temp" 2>/dev/null || true
    "$SCGKEG_MV" -f "$temp" "$target" 2>/dev/null || return 1
    scgkeg_log "database value deleted: file=$1 key=$2"
}

backup() {
    init_db >/dev/null 2>&1 || return 1
    stamp=$(scgkeg_now)
    dir="$BACKUP_DIR/$stamp"
    "$SCGKEG_MKDIR" -p "$dir" || return 1
    for file in global.conf devices.conf qos.devices settings.conf device.bind timers.conf global.up.conf qos.devices.up quotas.conf quotas.state analytics.devices qos.devices.v6 qos.devices.up.v6 devices.v6; do
        target=$(valid_file "$file") || return 1
        [ -f "$target" ] && "$SCGKEG_CP" -f "$target" "$dir/$file" 2>/dev/null || true
    done
    printf '%s\n' "$SCHEMA_VERSION" > "$dir/schema.version" || return 1
    "$SCGKEG_CHMOD" 0700 "$dir" 2>/dev/null || true
    scgkeg_log "database backup created: $dir"
    prune_backups
    printf 'Backup created: %s\n' "$dir"
}

prune_backups() {
    [ -d "$BACKUP_DIR" ] || return 0
    dirs=$("$SCGKEG_LS" -1dt "$BACKUP_DIR"/* 2>/dev/null || true)
    count=0
    for dir in $dirs; do
        count=$((count + 1))
        [ "$count" -gt 5 ] && "$SCGKEG_RM" -rf "$dir" 2>/dev/null || true
    done
}

repair() {
    newest=$("$SCGKEG_LS" -1dt "$BACKUP_DIR"/* 2>/dev/null | "$SCGKEG_SED" -n '1p')
    [ -d "$newest" ] || return 1
    [ -f "$newest/schema.version" ] || return 1
    [ "$("$SCGKEG_CAT" "$newest/schema.version" 2>/dev/null)" = "$SCHEMA_VERSION" ] || return 1
    for file in global.conf devices.conf qos.devices settings.conf device.bind timers.conf global.up.conf qos.devices.up quotas.conf quotas.state analytics.devices qos.devices.v6 qos.devices.up.v6 devices.v6; do
        source="$newest/$file"
        target=$(valid_file "$file") || return 1
        [ -f "$source" ] || continue
        "$SCGKEG_CP" -f "$source" "${target}.repair" 2>/dev/null || return 1
        "$SCGKEG_CHMOD" 0600 "${target}.repair" 2>/dev/null || true
        "$SCGKEG_MV" -f "${target}.repair" "$target" 2>/dev/null || return 1
    done
    scgkeg_log "database repaired from backup: $newest"
    printf 'Restored from %s\n' "$newest"
}

migrate() {
    init_db || return 1
    current=$("$SCGKEG_CAT" "$SCHEMA_FILE" 2>/dev/null || printf 0)
    case "$current" in
        1) return 0 ;;
        *)
            scgkeg_warn "unknown database schema: $current"
            backup >/dev/null 2>&1 || true
            printf '%s\n' "$SCHEMA_VERSION" > "${SCHEMA_FILE}.new" || return 1
            "$SCGKEG_CHMOD" 0600 "${SCHEMA_FILE}.new" 2>/dev/null || true
            "$SCGKEG_MV" -f "${SCHEMA_FILE}.new" "$SCHEMA_FILE" 2>/dev/null || return 1
            ;;
    esac
}

case "${1:-init}" in
    init) init_db ;;
    get) get_value "${2:-}" "${3:-}" ;;
    set) set_value "${2:-}" "${3:-}" "${4:-}" ;;
    delete) delete_value "${2:-}" "${3:-}" ;;
    list) target=$(valid_file "${2:-}") || exit 2; "$SCGKEG_CAT" "$target" 2>/dev/null || true ;;
    backup) backup ;;
    repair) repair ;;
    migrate) migrate ;;
    *)
        printf 'Usage: %s {init|get FILE KEY|set FILE KEY VALUE|delete FILE KEY|list FILE|backup|repair|migrate}\n' "$0" >&2
        exit 2
        ;;
esac
