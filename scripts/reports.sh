#!/system/bin/sh
# SCGKEG — reports over what the module already recorded.
#
# The analytics file holds one row per day and device: down bytes, up bytes and
# upload drops. That is enough to answer the questions people actually ask -
# who used the most, and how does this period compare with the one before it -
# without sampling anything new and without touching the kernel.
#
# Usage:
#   reports.sh top [DAYS] [COUNT]   the heaviest devices over the last DAYS days
#   reports.sh periods [DAYS]       this period against the one before it
#   reports.sh csv [DAYS]           the same rows as CSV, for a spreadsheet
#
# DAYS defaults to 7 and COUNT to 10. Days are UTC, like every other day
# boundary in the module. Sizes are printed for a person (KiB, MiB, GiB); the
# CSV keeps raw bytes so a spreadsheet does not have to parse a unit.
#
# Everything here is read-only: no writes, no locks, no sampling. A missing
# file is an empty report with a sentence saying so, not an error, because a
# fresh install genuinely has nothing to report.

set -u

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" 2>/dev/null && pwd)
[ -n "$SCRIPT_DIR" ] || SCRIPT_DIR=/data/adb/modules/scgkeg/scripts
SCGKEG_ROOT=${SCGKEG_ROOT:-$(dirname "$SCRIPT_DIR")}
export SCGKEG_ROOT
. "$SCRIPT_DIR/common.sh"

DATA_FILE="${SCGKEG_REPORTS_FILE:-$SCGKEG_DATA_DIR/analytics.devices}"

# Bytes to a short human form. awk has no log10 in every build, so the
# thresholds are compared directly.
human_bytes() {
    "$SCGKEG_AWK" -v b="${1:-0}" 'BEGIN {
        if (b >= 1073741824) printf "%.2f GiB", b / 1073741824;
        else if (b >= 1048576) printf "%.1f MiB", b / 1048576;
        else if (b >= 1024) printf "%.0f KiB", b / 1024;
        else printf "%d B", b;
    }'
}

# The first day that belongs to the window: today minus DAYS-1 days, in UTC.
window_start() {
    days=${1:-7}
    case "$days" in ''|*[!0-9]*) days=7 ;; esac
    [ "$days" -ge 1 ] || days=1
    today=$("$SCGKEG_DATE" -u '+%Y-%m-%d' 2>/dev/null) || return 1
    "$SCGKEG_AWK" -v t="$today" -v n="$days" 'BEGIN {
        split(t, d, "-"); y = d[1] + 0; m = d[2] + 0; day = d[3] + 0
        # Days since the epoch, so the subtraction is calendar-correct.
        a = int((14 - m) / 12); yy = y + 4800 - a; mm = m + 12 * a - 3
        jdn = day + int((153 * mm + 2) / 5) + 365 * yy + int(yy / 4) - int(yy / 100) + int(yy / 400) - 32045
        jdn = jdn - (n - 1)
        a = jdn + 32044; b = int((4 * a + 3) / 146097); c = a - int(146097 * b / 4)
        d2 = int((4 * c + 3) / 1461); e = c - int(1461 * d2 / 4); m2 = int((5 * e + 2) / 153)
        out_day = e - int((153 * m2 + 2) / 5) + 1
        out_month = m2 + 3 - 12 * int(m2 / 10)
        out_year = 100 * b + d2 - 4800 + int(m2 / 10)
        printf "%04d-%02d-%02d\n", out_year, out_month, out_day
    }'
}

cmd_top() {
    days=${1:-7}
    count=${2:-10}
    case "$count" in ''|*[!0-9]*) count=10 ;; esac
    start=$(window_start "$days") || return 1
    if [ ! -f "$DATA_FILE" ]; then
        printf 'no per-device usage recorded yet\n'
        return 0
    fi
    # The read is separated from the formatting so its own exit code survives:
    # a pipeline would report the last command's status, and an unreadable file
    # would then look like a week with no usage.
    rows=$("$SCGKEG_AWK" -F'|' -v start="$start" '
        $1 >= start { down[$2] += $3; up[$2] += $4; drops[$2] += $5 }
        END { for (m in down) printf "%s|%d|%d|%d\n", m, down[m], up[m], drops[m] }
    ' "$DATA_FILE" 2>/dev/null) || {
        printf 'could not read the usage file, so this is not a report of no usage\n' >&2
        return 1
    }
    out=$(printf '%s\n' "$rows" | "$SCGKEG_SORT" -t'|' -k2,2nr | "$SCGKEG_HEAD" -n "$count")
    if [ -z "$out" ]; then
        printf 'no per-device usage in the last %s days\n' "$days"
        return 0
    fi
    printf 'device|down|up|drops\n'
    printf '%s\n' "$out" | while IFS='|' read -r mac down up drops; do
        printf '%s|%s|%s|%s\n' "$mac" "$(human_bytes "$down")" "$(human_bytes "$up")" "$drops"
    done
}

cmd_periods() {
    days=${1:-7}
    case "$days" in ''|*[!0-9]*) days=7 ;; esac
    start=$(window_start "$days") || return 1
    if [ ! -f "$DATA_FILE" ]; then
        printf 'no per-device usage recorded yet\n'
        return 0
    fi
    # The period before this one ends the day before it starts.
    prev_end=$("$SCGKEG_AWK" -v s="$start" 'BEGIN {
        split(s, d, "-"); y = d[1] + 0; m = d[2] + 0; day = d[3] + 0
        a = int((14 - m) / 12); yy = y + 4800 - a; mm = m + 12 * a - 3
        jdn = day + int((153 * mm + 2) / 5) + 365 * yy + int(yy / 4) - int(yy / 100) + int(yy / 400) - 32045 - 1
        a = jdn + 32044; b = int((4 * a + 3) / 146097); c = a - int(146097 * b / 4)
        d2 = int((4 * c + 3) / 1461); e = c - int(1461 * d2 / 4); m2 = int((5 * e + 2) / 153)
        out_day = e - int((153 * m2 + 2) / 5) + 1
        out_month = m2 + 3 - 12 * int(m2 / 10)
        out_year = 100 * b + d2 - 4800 + int(m2 / 10)
        printf "%04d-%02d-%02d\n", out_year, out_month, out_day
    }')
    prev_start=$("$SCGKEG_AWK" -v s="$prev_end" -v n="$days" 'BEGIN {
        split(s, d, "-"); y = d[1] + 0; m = d[2] + 0; day = d[3] + 0
        a = int((14 - m) / 12); yy = y + 4800 - a; mm = m + 12 * a - 3
        jdn = day + int((153 * mm + 2) / 5) + 365 * yy + int(yy / 4) - int(yy / 100) + int(yy / 400) - 32045 - (n - 1)
        a = jdn + 32044; b = int((4 * a + 3) / 146097); c = a - int(146097 * b / 4)
        d2 = int((4 * c + 3) / 1461); e = c - int(1461 * d2 / 4); m2 = int((5 * e + 2) / 153)
        out_day = e - int((153 * m2 + 2) / 5) + 1
        out_month = m2 + 3 - 12 * int(m2 / 10)
        out_year = 100 * b + d2 - 4800 + int(m2 / 10)
        printf "%04d-%02d-%02d\n", out_year, out_month, out_day
    }')
    "$SCGKEG_AWK" -F'|' -v start="$start" -v prev_start="$prev_start" -v prev_end="$prev_end" '
        {
            if ($1 >= start) { now += $3 + $4; now_days[$1] = 1 }
            else if ($1 >= prev_start && $1 <= prev_end) { before += $3 + $4; before_days[$1] = 1 }
        }
        END {
            printf "this period (%s to today): %d bytes over %d days\n", start, now, length(now_days)
            printf "the one before (%s to %s): %d bytes over %d days\n", prev_start, prev_end, before, length(before_days)
        }
    ' "$DATA_FILE" 2>/dev/null | while IFS= read -r line; do
        # Re-print each line with the human size appended, without losing the
        # raw number: a reader wants both, and a test wants the raw one.
        raw=$(printf '%s' "$line" | "$SCGKEG_SED" -n 's/.*: \([0-9][0-9]*\) bytes.*/\1/p')
        printf '%s (%s)\n' "$line" "$(human_bytes "${raw:-0}")"
    done
}

cmd_csv() {
    days=${1:-7}
    start=$(window_start "$days") || return 1
    printf 'day,mac,down_bytes,up_bytes,up_drops\n'
    [ -f "$DATA_FILE" ] || return 0
    "$SCGKEG_AWK" -F'|' -v start="$start" '$1 >= start { printf "%s,%s,%s,%s,%s\n", $1, $2, $3, $4, $5 }' "$DATA_FILE" 2>/dev/null || {
        printf 'could not read the usage file, so this is not an empty export\n' >&2
        return 1
    }
}

case "${1:-top}" in
    top) shift; cmd_top "${1:-7}" "${2:-10}" ;;
    periods) shift; cmd_periods "${1:-7}" ;;
    csv) shift; cmd_csv "${1:-7}" ;;
    *)
        printf 'Usage: %s {top [DAYS] [COUNT]|periods [DAYS]|csv [DAYS]}\n' "$0" >&2
        exit 2
        ;;
esac
