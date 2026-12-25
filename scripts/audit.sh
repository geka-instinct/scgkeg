#!/system/bin/sh
# SCGKEG — read the audit trail.
#
# Every command that changes state writes one line through scgkeg_audit()
# (scripts/common.sh). This script only reads it back; it never writes and
# never clears, because a trail someone can quietly edit or empty is not a
# trail. Rotation is the only thing that ever removes a line, and it keeps one
# previous generation.
#
# Line layout, one record per line:
#
#   [2026-12-25 16:28:00] webui | qos.apply-global | 2048 rmnet_data0
#
#   [UTC timestamp]        same time base as the rest of the module
#   source                 cli, webui, timer, schedule or groups
#   action                 dotted name, stable enough to filter on
#   detail                 what it was applied to
#
# Usage:
#   audit.sh show [N]        last N records, newest first (default 20)
#   audit.sh history [N]     last N records, oldest first (default 20)
#   audit.sh count           how many records are on disk
#   audit.sh since <ts>      records newer than an ISO timestamp, e.g.
#                            "2026-12-25 00:00:00" or "2026-12-25"
#   audit.sh source <name>   only records from one source
#   audit.sh path            where the file lives
#
# Reading is cheap and safe: no lock, no write. A record that a caller could
# not write is simply absent, so an empty answer means "nothing recorded",
# not "nothing happened" — the engine's own status is the source of truth for
# the current state, this is the history of how it got there.

set -u

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" 2>/dev/null && pwd)
[ -n "$SCRIPT_DIR" ] || SCRIPT_DIR=/data/adb/modules/scgkeg/scripts
SCGKEG_ROOT=${SCGKEG_ROOT:-$(dirname "$SCRIPT_DIR")}
export SCGKEG_ROOT
. "$SCRIPT_DIR/common.sh"

# Every record on disk, oldest first: the previous generation first, so a
# plain read is in the order things happened. Missing files are not an error.
audit_all() {
    for f in "$SCGKEG_AUDIT_FILE.1" "$SCGKEG_AUDIT_FILE"; do
        [ -f "$f" ] || continue
        "$SCGKEG_CAT" "$f" 2>/dev/null || true
    done
}

audit_count() {
    n=0
    for f in "$SCGKEG_AUDIT_FILE.1" "$SCGKEG_AUDIT_FILE"; do
        [ -f "$f" ] || continue
        c=$("$SCGKEG_WC" -l < "$f" 2>/dev/null | "$SCGKEG_TR" -d ' ')
        case "$c" in ''|*[!0-9]*) continue ;; esac
        n=$((n + c))
    done
    printf '%s\n' "$n"
}

# String comparison works because the timestamp is fixed width and UTC.
audit_filter_since() {
    want=$1
    audit_all | "$SCGKEG_AWK" -v want="$want" '
        /^\[/ {
            ts = substr($0, 2, 19)
            if (ts >= want) print $0
        }'
}

# The source is the second field: skip "[timestamp] " (22 characters), then
# read up to the next " | ". index() rather than a regex split, because " | "
# as a regex is just a single space.
audit_filter_source() {
    want=$1
    audit_all | "$SCGKEG_AWK" -v want="$want" '
        /^\[/ {
            rest = substr($0, 23)
            i = index(rest, " | ")
            if (i == 0) next
            if (substr(rest, 1, i - 1) == want) print $0
        }'
}

audit_show() {
    n=${1:-20}
    case "$n" in ''|*[!0-9]*) n=20 ;; esac
    audit_all | "$SCGKEG_TAIL" -n "$n" 2>/dev/null \
        | "$SCGKEG_AWK" '{ a[NR] = $0 } END { for (i = NR; i > 0; i--) print a[i] }'
}

audit_history() {
    n=${1:-20}
    case "$n" in ''|*[!0-9]*) n=20 ;; esac
    audit_all | "$SCGKEG_TAIL" -n "$n" 2>/dev/null
}

case "${1:-show}" in
    show) audit_show "${2:-20}" ;;
    history) audit_history "${2:-20}" ;;
    count) audit_count ;;
    since)
        [ $# -ge 2 ] || { printf 'audit.sh: since needs a timestamp\n' >&2; exit 2; }
        audit_filter_since "$2"
        ;;
    source)
        [ $# -ge 2 ] || { printf 'audit.sh: source needs a name\n' >&2; exit 2; }
        audit_filter_source "$2"
        ;;
    path) printf '%s\n' "$SCGKEG_AUDIT_FILE" ;;
    *)
        printf 'Usage: %s {show [N]|history [N]|count|since TIMESTAMP|source NAME|path}\n' "$0" >&2
        exit 2
        ;;
esac
