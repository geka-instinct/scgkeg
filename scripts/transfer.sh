#!/system/bin/sh
# SCGKEG — moving the module's state between devices, or out and back.
#
# The backup in database.sh answers one need: this device, a mistake, restore
# the newest copy. It lives under the state directory and keeps five
# generations. This answers the other need: a file the user can carry to
# another phone, keep for a year, and read. The bundle is plain text on
# purpose, so it can be opened in any text viewer and checked by eye before
# anything is imported from it.
#
# Usage:
#   transfer.sh export [FILE]          write a bundle of the state files
#   transfer.sh inspect FILE           read a bundle's header, change nothing
#   transfer.sh import FILE [--force]  replace the state files from a bundle
#
# What a bundle carries: the settings, the limits, the device bindings, the
# timers, the quotas, the groups and the per-device analytics totals. Those
# are the things a user would be annoyed to set again by hand.
#
# What it does not carry, and will not:
#   - the audit trail and the debug log: the history of one device, and the
#     audit trail names who asked for each change;
#   - the analytics samples: large, and a time series from two devices mixed
#     into one would read as a single device's history;
#   - the pre-apply snapshot and the client snapshot: engine state describing
#     what is running right now, not what was configured;
#   - any token, password or key file.
# A bundle is meant to be carried around, so nothing in it should be worth
# stealing.
#
# The format is line-oriented:
#
#   SCGKEG-STATE 1
#   module=scgkeg
#   version=v1.6.1
#   versionCode=161001
#   schema=1
#   created=2026-12-25T18:55:00Z
#   files=14
#   >>>FILE global.conf 3 <sha256>
#   LIMIT_KPS=512
#   ...
#   >>>END global.conf
#   ...
#   >>>ENDSCGKEG
#   >>>SUM <sha256 of everything above>
#
# The per-file checksum catches a bundle damaged in transit; the trailer
# checksum catches a truncated download. Neither is a signature: a bundle
# someone edited by hand and re-checksummed will import. That is deliberate —
# the user is allowed to edit their own settings — and it is why import backs
# up what it replaces before it writes.

set -u

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" 2>/dev/null && pwd)
[ -n "$SCRIPT_DIR" ] || SCRIPT_DIR=/data/adb/modules/scgkeg/scripts
SCGKEG_ROOT=${SCGKEG_ROOT:-$(dirname "$SCRIPT_DIR")}
export SCGKEG_ROOT
. "$SCRIPT_DIR/common.sh"

MAGIC='SCGKEG-STATE'
FORMAT=1
SCHEMA_VERSION=1
BUNDLE_SUM_PREFIX='>>>SUM'

# One list, in one place: a later branch that adds a state file adds its name
# here and the bundle, the checksum and the import all follow.
PORTABLE_FILES="global.conf devices.conf qos.devices settings.conf device.bind \
timers.conf global.up.conf qos.devices.up quotas.conf quotas.state \
analytics.devices qos.devices.v6 qos.devices.up.v6 devices.v6 \
groups.conf group-members.conf group-rates.conf"

OUT_DIR="${SCGKEG_DIAG_DIR:-/sdcard/Download}"

module_value() {
    [ -f "$SCGKEG_ROOT/module.prop" ] || return 0
    "$SCGKEG_SED" -n "s/^$1=//p" "$SCGKEG_ROOT/module.prop" 2>/dev/null | "$SCGKEG_HEAD" -n 1
}

# A name from the list, to the file it lives in. Nothing else is ever written
# or read, so an edited bundle cannot point the import at another path.
portable_path() {
    case "$1" in
        settings.conf) printf '%s/%s\n' "$SCGKEG_CONFIG_DIR" "$1" ;;
        ''|*/*|*..*) return 1 ;;
        *)
            case " $(printf '%s' "$PORTABLE_FILES" | "$SCGKEG_TR" '\n' ' ') " in
                *" $1 "*) printf '%s/%s\n' "$SCGKEG_DATA_DIR" "$1" ;;
                *) return 1 ;;
            esac
            ;;
    esac
}

hash_file() {
    [ -n "${SCGKEG_SHA256SUM:-}" ] && [ -x "$SCGKEG_SHA256SUM" ] || return 1
    "$SCGKEG_SHA256SUM" "$1" 2>/dev/null | "$SCGKEG_CUT" -d' ' -f1
}

hash_stdin() {
    [ -n "${SCGKEG_SHA256SUM:-}" ] && [ -x "$SCGKEG_SHA256SUM" ] || return 1
    "$SCGKEG_SHA256SUM" 2>/dev/null | "$SCGKEG_CUT" -d' ' -f1
}

line_count() {
    "$SCGKEG_WC" -l < "$1" 2>/dev/null | "$SCGKEG_TR" -d ' '
}

# ---------------------------------------------------------------------------
# export
# ---------------------------------------------------------------------------
bundle_export() {
    out=${1:-}
    if [ -z "$out" ]; then
        stamp=$("$SCGKEG_DATE" -u '+%Y%m%d-%H%M%S' 2>/dev/null)
        [ -n "$stamp" ] || stamp=unknown
        out="$OUT_DIR/scgkeg-state-$stamp.txt"
    fi
    out_dir=$(dirname "$out")
    "$SCGKEG_MKDIR" -p "$out_dir" 2>/dev/null || true
    part="$out.part.$$"
    : > "$part" || { printf 'transfer.sh: cannot write %s\n' "$part" >&2; return 1; }

    count=0
    for name in $PORTABLE_FILES; do
        path=$(portable_path "$name") || continue
        [ -f "$path" ] || continue
        count=$((count + 1))
    done

    {
        printf '%s %s\n' "$MAGIC" "$FORMAT"
        printf 'module=scgkeg\n'
        printf 'version=%s\n' "$(module_value version)"
        printf 'versionCode=%s\n' "$(module_value versionCode)"
        printf 'schema=%s\n' "$SCHEMA_VERSION"
        printf 'created=%s\n' "$("$SCGKEG_DATE" -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null)"
        printf 'files=%s\n' "$count"
    } > "$part" || { "$SCGKEG_RM" -f "$part"; return 1; }

    written=0
    for name in $PORTABLE_FILES; do
        path=$(portable_path "$name") || continue
        [ -f "$path" ] || continue
        lines=$(line_count "$path")
        [ -n "$lines" ] || lines=0
        sum=$(hash_file "$path") || sum=unavailable
        {
            printf '>>>FILE %s %s %s\n' "$name" "$lines" "$sum"
            "$SCGKEG_CAT" "$path" 2>/dev/null
            # A file whose last line has no newline would otherwise glue the
            # closing marker onto the value. Command substitution eats a
            # trailing newline, so an empty answer means one was there.
            if [ -n "$("$SCGKEG_TAIL" -c 1 "$path" 2>/dev/null)" ]; then
                printf '\n'
            fi
            printf '>>>END %s\n' "$name"
        } >> "$part" || { "$SCGKEG_RM" -f "$part"; return 1; }
        written=$((written + 1))
    done

    printf '>>>ENDSCGKEG\n' >> "$part" || { "$SCGKEG_RM" -f "$part"; return 1; }
    sum=$(hash_stdin < "$part") || sum=unavailable
    printf '%s %s\n' "$BUNDLE_SUM_PREFIX" "$sum" >> "$part" || { "$SCGKEG_RM" -f "$part"; return 1; }

    "$SCGKEG_CHMOD" 0600 "$part" 2>/dev/null || true
    "$SCGKEG_MV" -f "$part" "$out" 2>/dev/null || { "$SCGKEG_RM" -f "$part"; return 1; }
    scgkeg_log "state bundle exported: $out files=$written"
    scgkeg_audit transfer.export "files=$written path=$out"
    printf 'Exported %s files to %s\n' "$written" "$out"
    if [ "$sum" = "unavailable" ]; then
        printf 'Note: sha256sum is not available here, so this bundle carries no checksum and import will refuse it.\n'
    fi
    printf 'This bundle holds settings and history, never a token: it is safe to keep, and it is still your data.\n'
}

# ---------------------------------------------------------------------------
# reading a bundle
# ---------------------------------------------------------------------------
bundle_meta() {
    # bundle_meta FILE KEY
    "$SCGKEG_SED" -n "s/^$2=//p" "$1" 2>/dev/null | "$SCGKEG_HEAD" -n 1
}

bundle_verify_sum() {
    # Prints nothing, returns 0 when the trailer matches the body.
    file=$1
    last=$("$SCGKEG_TAIL" -n 1 "$file" 2>/dev/null)
    case "$last" in
        "$BUNDLE_SUM_PREFIX "*) ;;
        *) printf 'the bundle has no closing checksum, so it is incomplete\n'; return 1 ;;
    esac
    want=${last#"$BUNDLE_SUM_PREFIX" }
    if [ "$want" = "unavailable" ]; then
        printf 'the bundle was written without a checksum, so it cannot be verified\n'
        return 1
    fi
    got=$("$SCGKEG_SED" '$d' "$file" 2>/dev/null | hash_stdin)
    if [ -z "$got" ]; then
        printf 'sha256sum is not available here, so the bundle cannot be verified\n'
        return 1
    fi
    if [ "$got" != "$want" ]; then
        printf 'the bundle checksum does not match its contents (expected %s, got %s)\n' "$want" "$got"
        return 1
    fi
    return 0
}

bundle_header_ok() {
    file=$1
    first=$("$SCGKEG_HEAD" -n 1 "$file" 2>/dev/null)
    if [ "$first" != "$MAGIC $FORMAT" ]; then
        printf 'this is not a bundle this version can read (first line: %s)\n' "$first"
        return 1
    fi
    schema=$(bundle_meta "$file" schema)
    if [ "$schema" != "$SCHEMA_VERSION" ]; then
        printf 'the bundle was written by schema %s and this module reads schema %s; importing it would guess at keys this version does not know\n' "${schema:-unknown}" "$SCHEMA_VERSION"
        return 1
    fi
    return 0
}

bundle_newer_than_module() {
    file=$1
    theirs=$(bundle_meta "$file" versionCode)
    mine=$(module_value versionCode)
    case "$theirs" in ''|*[!0-9]*) return 1 ;; esac
    case "$mine" in ''|*[!0-9]*) return 1 ;; esac
    [ "$theirs" -gt "$mine" ]
}

bundle_list_files() {
    "$SCGKEG_SED" -n 's/^>>>FILE \([^ ]*\) .*/\1/p' "$1" 2>/dev/null
}

# ---------------------------------------------------------------------------
# inspect
# ---------------------------------------------------------------------------
bundle_inspect() {
    file=$1
    [ -f "$file" ] || { printf 'transfer.sh: no such bundle: %s\n' "$file" >&2; return 1; }
    printf 'Bundle: %s\n' "$file"
    printf '  written by:  %s %s (versionCode %s)\n' \
        "$(bundle_meta "$file" module)" "$(bundle_meta "$file" version)" "$(bundle_meta "$file" versionCode)"
    printf '  created:     %s\n' "$(bundle_meta "$file" created)"
    printf '  schema:      %s\n' "$(bundle_meta "$file" schema)"
    printf '  files:       %s\n' "$(bundle_meta "$file" files)"
    if bundle_verify_sum "$file" >/dev/null 2>&1; then
        printf '  checksum:    matches\n'
    else
        printf '  checksum:    DOES NOT MATCH\n'
        bundle_verify_sum "$file" | "$SCGKEG_SED" 's/^/               /'
    fi
    printf '  contents:\n'
    for name in $(bundle_list_files "$file"); do
        lines=$("$SCGKEG_SED" -n "s/^>>>FILE $name \([0-9]*\) .*/\1/p" "$file" 2>/dev/null | "$SCGKEG_HEAD" -n 1)
        printf '    %-22s %s lines\n' "$name" "${lines:-?}"
    done
    if bundle_header_ok "$file" >/dev/null 2>&1; then
        printf 'This version can import it.\n'
    else
        printf 'This version will refuse it: '
        bundle_header_ok "$file"
    fi
    if bundle_newer_than_module "$file"; then
        printf 'It comes from a newer module than the one installed here; import needs --force.\n'
    fi
}

# ---------------------------------------------------------------------------
# import
# ---------------------------------------------------------------------------
bundle_import() {
    file=$1
    force=${2:-}
    [ -f "$file" ] || { printf 'transfer.sh: no such bundle: %s\n' "$file" >&2; return 1; }

    bundle_header_ok "$file" || return 1
    bundle_verify_sum "$file" || return 1
    if bundle_newer_than_module "$file"; then
        if [ "$force" != "--force" ]; then
            printf 'This bundle was written by a newer module (%s, versionCode %s) than the one installed (%s, versionCode %s).\n' \
                "$(bundle_meta "$file" version)" "$(bundle_meta "$file" versionCode)" \
                "$(module_value version)" "$(module_value versionCode)"
            printf 'Importing it would drop the keys this version does not know about. Re-run with --force if that is what you want.\n'
            return 1
        fi
        printf 'Forcing an import from a newer module: keys this version does not know will not be kept.\n'
    fi

    names=$(bundle_list_files "$file")
    if [ -z "$names" ]; then
        printf 'the bundle carries no state files\n'
        return 1
    fi
    work="$SCGKEG_RUN_DIR/import.$$"
    extract="$work/extract"
    rollback="$work/rollback"
    "$SCGKEG_RM" -rf "$work" 2>/dev/null || true
    "$SCGKEG_MKDIR" -p "$extract" "$rollback" || { printf 'transfer.sh: cannot create %s\n' "$work" >&2; return 1; }

    # The names are read from a file, never expanded: a name is data from an
    # untrusted file, and word splitting or a glob would turn it into more
    # names than the bundle announced.
    printf '%s\n' "$names" > "$work/names" || { "$SCGKEG_RM" -rf "$work"; return 1; }

    # Nothing is written until every name has passed. The check has to happen
    # inside the extractor, not only over the list of names it announces: a
    # marker line with no fields after the name is invisible to that list, and
    # an extractor that trusts the marker would write to whatever path it
    # names. A bundle is a file someone can hand you, so every marker is
    # checked against the list of files this module keeps, and a marker that
    # does not match is the end of the whole bundle.
    allowed=" $(printf '%s' "$PORTABLE_FILES" | "$SCGKEG_TR" '\n' ' ') "
    "$SCGKEG_AWK" -v dir="$extract" -v allowed="$allowed" '
        function refuse(why) {
            printf "transfer.sh: %s\n", why > "/dev/stderr"
            bad = 1
            exit 3
        }
        /^>>>FILE / {
            if (NF != 4) refuse("a file marker in the bundle is malformed")
            name = $2
            if (name !~ /^[A-Za-z0-9][A-Za-z0-9._-]*$/) refuse("a file name in the bundle is not a plain name: " name)
            if (index(allowed, " " name " ") == 0) refuse("the bundle names a file this module does not keep (" name ")")
            if (open != "") refuse("a file block in the bundle was not closed: " open)
            open = name
            next
        }
        /^>>>END / {
            if (NF != 2 || $2 != open) refuse("a closing marker does not match the file it closes")
            open = ""
            next
        }
        /^>>>ENDSCGKEG$/ { open = ""; next }
        /^>>>SUM / { open = ""; next }
        open != "" { print > (dir "/" open) }
        END { if (bad) exit 3 }
    ' "$file" || { printf 'transfer.sh: cannot read the bundle; refusing the whole bundle\n' >&2; "$SCGKEG_RM" -rf "$work"; return 1; }

    # Belt and braces: whatever is in the extract directory must be a name
    # this module keeps, or the bundle goes back.
    for extracted in "$extract"/*; do
        [ -e "$extracted" ] || continue
        case "${extracted##*/}" in
            ''|*/*|*..*|*[!A-Za-z0-9._-]*) printf 'transfer.sh: refusing a bundle that extracted an unexpected name\n' >&2; "$SCGKEG_RM" -rf "$work"; return 1 ;;
        esac
        portable_path "${extracted##*/}" >/dev/null || {
            printf 'transfer.sh: refusing a bundle that extracted an unexpected name (%s)\n' "${extracted##*/}" >&2
            "$SCGKEG_RM" -rf "$work"
            return 1
        }
    done

    while IFS= read -r name; do
        [ -n "$name" ] || continue
        want=$("$SCGKEG_SED" -n "s/^>>>FILE $name [0-9]* \([^ ]*\)$/\1/p" "$file" 2>/dev/null | "$SCGKEG_HEAD" -n 1)
        [ -f "$extract/$name" ] || { printf 'the bundle announces %s but does not carry it\n' "$name"; "$SCGKEG_RM" -rf "$work"; return 1; }
        if [ "$want" != "unavailable" ] && [ -n "$want" ]; then
            got=$(hash_file "$extract/$name")
            if [ "$got" != "$want" ]; then
                printf 'the contents of %s do not match the checksum the bundle gives for it\n' "$name"
                "$SCGKEG_RM" -rf "$work"
                return 1
            fi
        fi
    done < "$work/names"

    # A target that is not a regular file (a directory left by a bad restore,
    # say) would swallow the replace; refuse before touching anything.
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        path=$(portable_path "$name")
        if [ -e "$path" ] && [ ! -f "$path" ]; then
            printf '%s is not a regular file; refusing to replace it\n' "$path"
            "$SCGKEG_RM" -rf "$work"
            return 1
        fi
    done < "$work/names"

    "$SCGKEG_MKDIR" -p "$SCGKEG_CONFIG_DIR" "$SCGKEG_DATA_DIR" 2>/dev/null || true

    # Keep a copy of what is about to be replaced, then take a database backup
    # as well, so the user has a restore point with or without this script.
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        path=$(portable_path "$name")
        [ -f "$path" ] && "$SCGKEG_CP" -f "$path" "$rollback/$name" 2>/dev/null
    done < "$work/names"
    "${SCGKEG_SH:-/system/bin/sh}" "$SCRIPT_DIR/database.sh" backup >/dev/null 2>&1 || \
        printf 'Warning: the usual database backup could not be written; the copy in %s is the restore point.\n' "$rollback"

    changed=0
    replaced=''
    created=''
    same=''
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        path=$(portable_path "$name")
        if [ -f "$path" ] && "$SCGKEG_CMP" -s "$extract/$name" "$path" 2>/dev/null; then
            same="$same $name"
            continue
        fi
        if "$SCGKEG_CP" -f "$extract/$name" "$path.import.$$" 2>/dev/null \
            && "$SCGKEG_CHMOD" 0600 "$path.import.$$" 2>/dev/null \
            && "$SCGKEG_MV" -f "$path.import.$$" "$path" 2>/dev/null; then
            changed=$((changed + 1))
            if [ -f "$rollback/$name" ]; then
                replaced="$replaced $name"
            else
                created="$created $name"
            fi
        else
            printf 'transfer.sh: could not write %s; putting back what was there\n' "$path"
            "$SCGKEG_RM" -f "$path.import.$$" 2>/dev/null || true
            while IFS= read -r back; do
                [ -n "$back" ] || continue
                bpath=$(portable_path "$back")
                [ -f "$rollback/$back" ] || continue
                "$SCGKEG_CP" -f "$rollback/$back" "$bpath" 2>/dev/null || true
            done < "$work/names"
            "$SCGKEG_RM" -rf "$work"
            return 1
        fi
    done < "$work/names"
    "$SCGKEG_RM" -rf "$work"

    scgkeg_log "state bundle imported: $file changed=$changed"
    scgkeg_audit transfer.import "changed=$changed from=$(bundle_meta "$file" version)"
    printf 'Imported %s file(s); %s unchanged.\n' "$changed" "$(printf '%s' "$same" | "$SCGKEG_WC" -w | "$SCGKEG_TR" -d ' ')"
    [ -n "$replaced" ] && printf '  replaced:%s\n' "$replaced"
    [ -n "$created" ] && printf '  created:%s\n' "$created"
    # The honest part: state on disk is not rules in the kernel.
    printf 'The state on disk is now this bundle. The rules the engine is running were not touched:\n'
    printf 'apply the limit again (or restart the service) before you judge shaping by what the devices get.\n'
}

case "${1:-}" in
    export) bundle_export "${2:-}" ;;
    inspect) bundle_inspect "${2:-}" ;;
    import) bundle_import "${2:-}" "${3:-}" ;;
    *)
        printf 'Usage: %s {export [FILE]|inspect FILE|import FILE [--force]}\n' "$0" >&2
        exit 2
        ;;
esac
