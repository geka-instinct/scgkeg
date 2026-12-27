#!/system/bin/sh
# SCGKEG — take a backup when the module changes under the user's feet.
#
# A module update replaces the code and can change the shape of the state. The
# user does not expect to lose their policy because they tapped update, and
# nothing in the update process asks them first. So the first start after a
# version change writes a backup of the state as it was, before anything else
# in the cycle reads or writes it.
#
# The version seen last is kept in data/version.seen. A missing file is a fresh
# install: there is nothing to preserve, so nothing is written and no backup is
# made. Three backups are kept, oldest removed first, so a device that updates
# often does not slowly fill its data directory.
#
# Usage:
#   upgrade_guard.sh check     run at start: back up if the version changed
#   upgrade_guard.sh status    the version seen last, and the backups on disk
#
# Exit 0 in every ordinary case, including "nothing to do": a guard that fails
# the supervisor cycle because a backup could not be written would be worse
# than the backup it skipped. The reason is logged instead.

set -u

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" 2>/dev/null && pwd)
[ -n "$SCRIPT_DIR" ] || SCRIPT_DIR=/data/adb/modules/scgkeg/scripts
SCGKEG_ROOT=${SCGKEG_ROOT:-$(dirname "$SCRIPT_DIR")}
export SCGKEG_ROOT
. "$SCRIPT_DIR/common.sh"

SEEN_FILE="$SCGKEG_DATA_DIR/version.seen"
BACKUP_DIR="$SCGKEG_DATA_DIR/backups"
KEEP=3

module_version() {
    [ -f "$SCGKEG_ROOT/module.prop" ] || return 1
    "$SCGKEG_SED" -n 's/^version=//p' "$SCGKEG_ROOT/module.prop" 2>/dev/null | "$SCGKEG_HEAD" -n 1
}

cmd_check() {
    version=$(module_version) || return 0
    [ -n "$version" ] || return 0
    seen=$("$SCGKEG_CAT" "$SEEN_FILE" 2>/dev/null | "$SCGKEG_HEAD" -n 1)
    if [ "$seen" = "$version" ]; then
        return 0
    fi
    if [ -z "$seen" ]; then
        # First run after install: nothing of the user's to preserve yet.
        printf '%s\n' "$version" > "$SEEN_FILE" 2>/dev/null || true
        "$SCGKEG_CHMOD" 0600 "$SEEN_FILE" 2>/dev/null || true
        return 0
    fi
    "$SCGKEG_MKDIR" -p "$BACKUP_DIR" 2>/dev/null || {
        scgkeg_log "upgrade: could not create $BACKUP_DIR, no backup taken"
        printf '%s\n' "$version" > "$SEEN_FILE" 2>/dev/null || true
        return 0
    }
    target="$BACKUP_DIR/pre-$seen-to-$version.txt"
    if "$SCGKEG_SH" "$SCRIPT_DIR/backup.sh" export "$target" >/dev/null 2>&1; then
        scgkeg_log "upgrade: $seen -> $version, state backed up to $target"
        scgkeg_audit upgrade.backup "$seen->$version"
    else
        scgkeg_log "WARNING: upgrade $seen -> $version, the state backup failed"
        scgkeg_audit upgrade.backup-failed "$seen->$version"
    fi
    # Keep the newest KEEP backups, remove the rest by name (the names carry
    # the versions, not a timestamp, so sort by modification time instead).
    count=$("$SCGKEG_LS" -1 "$BACKUP_DIR" 2>/dev/null | "$SCGKEG_WC" -l | "$SCGKEG_TR" -d ' ')
    case "$count" in ''|*[!0-9]*) count=0 ;; esac
    if [ "$count" -gt "$KEEP" ]; then
        "$SCGKEG_LS" -1t "$BACKUP_DIR" 2>/dev/null | "$SCGKEG_TAIL" -n +$((KEEP + 1)) | while IFS= read -r old; do
            [ -n "$old" ] || continue
            "$SCGKEG_RM" -f "$BACKUP_DIR/$old" 2>/dev/null || true
        done
    fi
    printf '%s\n' "$version" > "$SEEN_FILE" 2>/dev/null || true
    "$SCGKEG_CHMOD" 0600 "$SEEN_FILE" 2>/dev/null || true
    return 0
}

cmd_status() {
    printf 'version seen: %s\n' "$("$SCGKEG_CAT" "$SEEN_FILE" 2>/dev/null || printf 'none')"
    printf 'module version: %s\n' "$(module_version || printf 'unknown')"
    if [ -d "$BACKUP_DIR" ]; then
        printf 'backups:\n'
        "$SCGKEG_LS" -1 "$BACKUP_DIR" 2>/dev/null | while IFS= read -r name; do printf '  %s\n' "$name"; done
    else
        printf 'backups: none\n'
    fi
}

case "${1:-check}" in
    check) cmd_check ;;
    status) cmd_status ;;
    *)
        printf 'Usage: %s {check|status}\n' "$0" >&2
        exit 2
        ;;
esac
