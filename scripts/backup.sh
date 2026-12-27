#!/system/bin/sh
# SCGKEG — export and import the module's state as one text file.
#
# Every file this module keeps is plain text: settings, the rate policy, the
# device rows, the bindings, groups. That means a backup needs no archive
# tool, no compression and no binary format - one file with a header and a
# marker per file, readable by a person and diffable by git.
#
#   SCGKEG-BACKUP 1
#   created=2026-12-25 17:00:00
#   --- file: data/global.conf
#   LIMIT_KPS=512
#   --- end
#
# The version on the first line is the schema. An import refuses a version it
# does not know rather than guessing, and refuses any name that is not a plain
# relative path inside config/ or data/, so a crafted file cannot write
# anywhere else on the device.
#
# Usage:
#   backup.sh export [FILE]     write the backup (default: stdout)
#   backup.sh verify FILE       check a backup without writing anything
#   backup.sh import FILE       restore a backup, keeping the current state
#   backup.sh list              which files a backup would contain
#
# An import always copies the current state to data/backup-<stamp>/ first, so
# a restore that turns out wrong can be undone by restoring that copy. The
# import is not atomic across files - no filesystem here offers that - so the
# backup taken first is the guarantee, not the import itself.
#
# An import replaces every file the backup carries and leaves the files it does
# not carry exactly as they are: it is a replacement of the listed state, not a
# merge and not a wipe. It says so in its output, and a test holds it to that.
#
# An import that could not restore something never reports success. Every entry
# it skipped is named with the reason, and the exit status is non-zero, so a
# script that runs it cannot read a partial restore as a complete one.
#
# The export reads every file under the module's single-writer lock, so one
# backup is one moment in time rather than a set of files collected across
# different ones.

set -u

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" 2>/dev/null && pwd)
[ -n "$SCRIPT_DIR" ] || SCRIPT_DIR=/data/adb/modules/scgkeg/scripts
SCGKEG_ROOT=${SCGKEG_ROOT:-$(dirname "$SCRIPT_DIR")}
export SCGKEG_ROOT
. "$SCRIPT_DIR/common.sh"

SCHEMA=1

# The files a backup carries. A whitelist, not a directory walk: a backup is
# the state the module means to keep, not every temporary file that happens to
# be lying in data/.
backup_names() {
    printf '%s\n' \
        config/settings.conf \
        data/global.conf \
        data/global.up.conf \
        data/qos.devices \
        data/qos.devices.v6 \
        data/qos.devices.up \
        data/qos.devices.up.v6 \
        data/qos.owner \
        data/qos.owner.up \
        data/device.bind \
        data/groups.conf \
        data/group-members.conf \
        data/group-rates.conf
}

path_for() {
    case "$1" in
        config/*) printf '%s/%s\n' "$SCGKEG_CONFIG_DIR" "${1#config/}" ;;
        data/*) printf '%s/%s\n' "$SCGKEG_DATA_DIR" "${1#data/}" ;;
        *) return 1 ;;
    esac
}

# A name is safe when it is a plain relative path in one of the two known
# directories: no leading slash, no parent hop, no second slash beyond the
# prefix.
name_ok() {
    case "$1" in
        ''|/*|*..*|*'|'*) return 1 ;;
        config/*|data/*) ;;
        *) return 1 ;;
    esac
    _rest=${1#*/}
    case "$_rest" in */*) return 1 ;; esac
    return 0
}

# Only a name this build itself exports may be written back. The whitelist is
# the format: without this, any flat file under data/ is a legal entry, so a
# crafted backup can rewrite the audit trail, a probe verdict, the fair-share
# ceiling or the version guard's own record, and the pre-import copy would not
# cover what it wrote.
name_exported() {
    for _known in $(backup_names); do
        [ "$_known" = "$1" ] && return 0
    done
    return 1
}

do_export() {
    out=${1:-}
    # The whole snapshot is taken under the same lock a writer takes, so no
    # file in the backup is read while something else is rewriting it, and all
    # of them come from one moment instead of from a spread of them.
    if ! scgkeg_lock_take; then
        # No lock, no backup: a snapshot taken while a writer is mid-change is
        # exactly the file set this is meant not to produce.
        printf 'backup.sh: the state is locked by another writer, so no backup was taken\n' >&2
        return 1
    fi
    _export_took=1
    stamp=$("$SCGKEG_DATE" -u '+%Y-%m-%d %H:%M:%S' 2>/dev/null || printf 'unknown')
    # A path means write there; no path means print, and printing still needs
    # a staging file so a failed read cannot leave half a backup on stdout.
    if [ -n "$out" ]; then tmp="$out.tmp"; else tmp="$SCGKEG_RUN_DIR/export.$$"; fi
    {
        printf 'SCGKEG-BACKUP %s\n' "$SCHEMA"
        printf 'created=%s\n' "$stamp"
        for name in $(backup_names); do
            target=$(path_for "$name") || continue
            [ -f "$target" ] || continue
            printf -- '--- file: %s\n' "$name"
            "$SCGKEG_CAT" "$target" 2>/dev/null || true
            printf '\n'
        done
        printf -- '--- end\n'
    } > "$tmp" 2>/dev/null || { scgkeg_lock_release; return 1; }
    scgkeg_lock_release
    if [ -n "$out" ]; then
        "$SCGKEG_MV" -f "$tmp" "$out" 2>/dev/null || return 1
        "$SCGKEG_CHMOD" 0600 "$out" 2>/dev/null || true
        printf 'wrote %s\n' "$out"
    else
        "$SCGKEG_CAT" "$tmp" 2>/dev/null
        "$SCGKEG_RM" -f "$tmp" 2>/dev/null || true
    fi
    return 0
}

# The creation stamp, read and checked in one place. The format carries it, so
# a backup without one, or with a stamp that is not a date, is refused rather
# than carried as a field nothing looks at.
created_stamp() {
    _stamp_file=$1
    _stamp=$("$SCGKEG_SED" -n '2s/^created=//p' "$_stamp_file" 2>/dev/null)
    case "$_stamp" in
        [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' '[0-9][0-9]:[0-9][0-9]:[0-9][0-9]) printf '%s\n' "$_stamp" ;;
        '')
            printf 'backup.sh: the backup has no created= stamp on its second line\n' >&2
            return 1
            ;;
        *)
            printf 'backup.sh: the created= stamp is not a date: %s\n' "$_stamp" >&2
            return 1
            ;;
    esac
}

# Reads a backup and prints "<name>|<lines>" for each file, refusing anything
# malformed. Used by both verify and import so the two agree by construction.
parse_backup() {
    file=$1
    [ -f "$file" ] || { printf 'backup.sh: no such file: %s\n' "$file" >&2; return 1; }
    header=$("$SCGKEG_HEAD" -n 1 "$file" 2>/dev/null)
    case "$header" in
        "SCGKEG-BACKUP $SCHEMA") ;;
        "SCGKEG-BACKUP "*) printf 'backup.sh: this backup is version %s and this build understands %s\n' "${header#SCGKEG-BACKUP }" "$SCHEMA" >&2; return 1 ;;
        *) printf 'backup.sh: not a backup file (first line is not a header)\n' >&2; return 1 ;;
    esac
    if ! "$SCGKEG_GREP" -q '^--- end$' "$file" 2>/dev/null; then
        printf 'backup.sh: the file has no end marker, so it is truncated\n' >&2
        return 1
    fi
    created_stamp "$file" >/dev/null || return 1
    "$SCGKEG_AWK" '
        /^--- file: / {
            if (name != "") print name "|" lines
            name = substr($0, 11)
            lines = 0
            next
        }
        /^--- end$/ {
            if (name != "") print name "|" lines
            name = ""
            exit
        }
        { if (name != "") lines++ }
    ' "$file" 2>/dev/null
}

do_verify() {
    file=${1:-}
    [ -n "$file" ] || { printf 'backup.sh: verify needs a file\n' >&2; return 2; }
    entries=$(parse_backup "$file") || return 1
    [ -n "$entries" ] || { printf 'backup.sh: the backup carries no files\n' >&2; return 1; }
    printf 'created: %s\n' "$(created_stamp "$file")"
    _bad=0
    while IFS='|' read -r name lines; do
        [ -n "$name" ] || continue
        if ! name_ok "$name"; then
            printf 'backup.sh: refusing an unsafe file name: %s\n' "$name" >&2
            _bad=1
            continue
        fi
        if ! name_exported "$name"; then
            printf 'backup.sh: refusing a file this build does not export: %s\n' "$name" >&2
            _bad=1
            continue
        fi
        printf '%s: %s lines\n' "$name" "$lines"
    done <<ENTRIES
$entries
ENTRIES
    [ "$_bad" -eq 0 ] || return 1
    return 0
}

do_import() {
    file=${1:-}
    [ -n "$file" ] || { printf 'backup.sh: import needs a file\n' >&2; return 2; }
    # The structure is checked here, and every entry is then handled one by
    # one: an entry this import cannot restore is named with its reason and the
    # run ends non-zero, rather than the whole file being refused with nothing
    # said about which entry was the problem.
    parse_backup "$file" >/dev/null || return 1
    stamp=$("$SCGKEG_DATE" -u '+%Y%m%d-%H%M%S' 2>/dev/null || printf 'unknown')
    keep="$SCGKEG_DATA_DIR/backup-$stamp"
    "$SCGKEG_MKDIR" -p "$keep" 2>/dev/null || return 1
    # Keep what is there now, so a wrong restore can itself be undone.
    for name in $(backup_names); do
        target=$(path_for "$name") || continue
        [ -f "$target" ] || continue
        "$SCGKEG_CP" "$target" "$keep/$(basename "$target")" 2>/dev/null || true
    done
    "$SCGKEG_CHMOD" 0700 "$keep" 2>/dev/null || true
    printf 'current state saved to %s\n' "$keep"

    # Split the backup into one temporary file per entry, then move each into
    # place: a half-written policy file is worse than a failed import.
    stage="$SCGKEG_RUN_DIR/import.$$"
    "$SCGKEG_RM" -rf "$stage" 2>/dev/null || true
    "$SCGKEG_MKDIR" -p "$stage" 2>/dev/null || return 1
    "$SCGKEG_AWK" -v dir="$stage" '
        /^--- file: / { name = substr($0, 11); out = dir "/" ++n; print name > (out ".name"); next }
        /^--- end$/ { exit }
        { if (name != "") print > out }
    ' "$file" 2>/dev/null || { "$SCGKEG_RM" -rf "$stage"; return 1; }

    restored=0
    skipped=0
    skipped_list=""
    for namefile in "$stage"/*.name; do
        [ -f "$namefile" ] || continue
        name=$("$SCGKEG_CAT" "$namefile" 2>/dev/null)
        body=${namefile%.name}
        if ! name_ok "$name"; then
            skipped=$((skipped + 1))
            skipped_list="$skipped_list\n  $name: the name is not a plain file in config/ or data/"
            continue
        fi
        if ! name_exported "$name"; then
            skipped=$((skipped + 1))
            skipped_list="$skipped_list\n  $name: this build does not export that file, so it is not restored"
            continue
        fi
        target=$(path_for "$name") || {
            skipped=$((skipped + 1))
            skipped_list="$skipped_list\n  $name: the name is outside config/ and data/"
            continue
        }
        if [ -f "$body" ]; then
            if ! { "$SCGKEG_CP" "$body" "$target.import" 2>/dev/null && "$SCGKEG_MV" -f "$target.import" "$target" 2>/dev/null; }; then
                skipped=$((skipped + 1))
                skipped_list="$skipped_list\n  $name: the write failed"
                continue
            fi
        else
            if ! { : > "$target.import" 2>/dev/null && "$SCGKEG_MV" -f "$target.import" "$target" 2>/dev/null; }; then
                skipped=$((skipped + 1))
                skipped_list="$skipped_list\n  $name: an empty file could not be written"
                continue
            fi
        fi
        "$SCGKEG_CHMOD" 0600 "$target" 2>/dev/null || true
        restored=$((restored + 1))
    done
    "$SCGKEG_RM" -rf "$stage" 2>/dev/null || true
    printf 'restored %s files\n' "$restored"
    printf 'the restore replaced the files in this backup; every file it does not carry is left as it was\n'
    if [ "$skipped" -gt 0 ]; then
        # A partial restore is a failure, not a success with a note: the list
        # comes out by name and with the reason, and the status says so.
        printf 'skipped %s entries:\n%b\n' "$skipped" "$skipped_list" >&2
        printf 'backup.sh: the restore is incomplete\n' >&2
        return 1
    fi
    printf 'the policy on disk changed, so run qos_engine.sh reconcile to make the kernel match it\n'
    return 0
}

case "${1:-export}" in
    export) do_export "${2:-}" ;;
    verify) do_verify "${2:-}" ;;
    import) do_import "${2:-}" ;;
    list) backup_names ;;
    *)
        printf 'Usage: %s {export [FILE]|verify FILE|import FILE|list}\n' "$0" >&2
        exit 2
        ;;
esac
