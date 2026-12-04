#!/system/bin/sh
# SCGKEG — traffic analytics and bounded history
# Author: GEKA (@GEKA_EP)
# Channel: https://t.me/SCGKEG
#
# Commands:
#   sample                 collect one interface sample and fold it into today
#   status                 show the latest sample and the rates it implies
#   history [daily|raw]    print retained history
#   prune                  apply retention limits
#
# Only kernel interface counters are recorded. Aggregate interface bytes are
# never presented as per-device usage; per-device accounting needs tc class
# statistics (see docs/ARCHITECTURE.md).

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
HOTSPOT="$ROOTDIR/scripts/hotspot.sh"
if [ ! -f "$COMMON" ]; then
    printf 'analytics.sh: common.sh is missing\n' >&2
    exit 1
fi
# shellcheck disable=SC1090
. "$COMMON" || exit 1
scgkeg_init_state || exit 1

RAW_FILE="$SCGKEG_DATA_DIR/analytics.samples"
DAILY_FILE="$SCGKEG_DATA_DIR/analytics.daily"
LAST_FILE="$SCGKEG_RUN_DIR/analytics.last"
PRUNE_MARK="$SCGKEG_RUN_DIR/analytics.pruned"
RETENTION_RAW=86400
RETENTION_DAILY=2592000
PRUNE_INTERVAL=3600

iface_from_state() {
    if [ -f "$HOTSPOT" ]; then
        iface=$(scgkeg_run "$HOTSPOT" detect 2>/dev/null || true)
        scgkeg_iface_exists "$iface" && { printf '%s\n' "$iface"; return 0; }
    fi
    if [ -f "$SCGKEG_RUN_DIR/active_iface" ]; then
        iface=$(scgkeg_trim "$("$SCGKEG_CAT" "$SCGKEG_RUN_DIR/active_iface" 2>/dev/null)")
        scgkeg_iface_exists "$iface" && { printf '%s\n' "$iface"; return 0; }
    fi
    return 1
}

SYS_CLASS_NET="${SCGKEG_SYS_CLASS_NET:-/sys/class/net}"

read_counters() {
    iface="$1"
    rx_file="$SYS_CLASS_NET/$iface/statistics/rx_bytes"
    tx_file="$SYS_CLASS_NET/$iface/statistics/tx_bytes"
    [ -r "$rx_file" ] && [ -r "$tx_file" ] || return 1
    rx=$("$SCGKEG_CAT" "$rx_file" 2>/dev/null)
    tx=$("$SCGKEG_CAT" "$tx_file" 2>/dev/null)
    scgkeg_valid_uint "$rx" || return 1
    scgkeg_valid_uint "$tx" || return 1
    printf '%s|%s\n' "$rx" "$tx"
}

today() {
    # UTC day, via the single definition in common.sh (scgkeg_epoch_ymd):
    # the old local `date '+%Y-%m-%d'` folded a sample taken at 00:30 local
    # (UTC+2) into the wrong day — it is 22:30 UTC the previous day, and the
    # log line for the same instant carries the UTC date. Returns 'unknown'
    # when the clock cannot be read, as before.
    now=$(scgkeg_now 2>/dev/null || true)
    scgkeg_valid_uint "$now" || { printf 'unknown\n'; return 0; }
    scgkeg_epoch_ymd "$now" 2>/dev/null || printf 'unknown\n'
}

# Fold deltas into one row per day+interface instead of appending a row per
# sample (the old "daily" file grew without bound and was never aggregated).
add_to_daily() {
    day="$1"
    iface="$2"
    rx_delta="$3"
    tx_delta="$4"
    temp="${DAILY_FILE}.new.$$"
    # shellcheck disable=SC2034 # set in a loop, kept for clarity
    found=0
    if [ -f "$DAILY_FILE" ]; then
        "$SCGKEG_AWK" -F'|' -v d="$day" -v i="$iface" -v rx="$rx_delta" -v tx="$tx_delta" '
            BEGIN { OFS = "|" }
            {
                if ($1 == d && $2 == i) { $3 = $3 + rx; $4 = $4 + tx; hit = 1 }
                print
            }
            END { if (!hit) print d, i, rx, tx }
        ' "$DAILY_FILE" > "$temp" 2>/dev/null || return 1
    else
        printf '%s|%s|%s|%s\n' "$day" "$iface" "$rx_delta" "$tx_delta" > "$temp" || return 1
    fi
    "$SCGKEG_CHMOD" 0600 "$temp" 2>/dev/null || true
    "$SCGKEG_MV" -f "$temp" "$DAILY_FILE" 2>/dev/null
}

prune() {
    now=$(scgkeg_now)
    if [ -f "$RAW_FILE" ]; then
        "$SCGKEG_AWK" -F'|' -v cutoff=$((now - RETENTION_RAW)) '
            NF == 4 && $1 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ && $4 ~ /^[0-9]+$/ && $1 >= cutoff' "$RAW_FILE" \
            > "${RAW_FILE}.new" 2>/dev/null || true
        [ -f "${RAW_FILE}.new" ] && "$SCGKEG_MV" -f "${RAW_FILE}.new" "$RAW_FILE" 2>/dev/null || true
    fi
    if [ -f "$DAILY_FILE" ]; then
        cutoff_day=$(scgkeg_epoch_ymd "$((now - RETENTION_DAILY))" 2>/dev/null || printf '')
        if [ -n "$cutoff_day" ]; then
            "$SCGKEG_AWK" -F'|' -v cutoff="$cutoff_day" '$1 >= cutoff' "$DAILY_FILE" \
                > "${DAILY_FILE}.new" 2>/dev/null || true
            [ -f "${DAILY_FILE}.new" ] && "$SCGKEG_MV" -f "${DAILY_FILE}.new" "$DAILY_FILE" 2>/dev/null || true
        fi
    fi
    printf '%s\n' "$now" > "${PRUNE_MARK}.new" 2>/dev/null && \
        "$SCGKEG_MV" -f "${PRUNE_MARK}.new" "$PRUNE_MARK" 2>/dev/null || true
}

maybe_prune() {
    now=$(scgkeg_now)
    last=$(scgkeg_trim "$("$SCGKEG_CAT" "$PRUNE_MARK" 2>/dev/null || true)")
    scgkeg_valid_uint "$last" || { prune; return 0; }
    [ $((now - last)) -ge "$PRUNE_INTERVAL" ] && prune
    return 0
}

sample() {
    iface=$(iface_from_state 2>/dev/null || true)
    [ -n "$iface" ] || { scgkeg_warn "analytics sample skipped: no hotspot interface"; return 1; }
    counters=$(read_counters "$iface" 2>/dev/null) || {
        scgkeg_warn "analytics sample skipped: counters unavailable for $iface"
        return 1
    }
    rx=${counters%%"|"*}
    tx=${counters#*"|"}
    now=$(scgkeg_now)
    # A half-read counter must never reach the samples file: it would shift
    # every later field and poison the chart.
    scgkeg_valid_uint "$rx" && scgkeg_valid_uint "$tx" || {
        scgkeg_warn "analytics sample skipped: counters for $iface are not numeric"
        return 1
    }
    printf '%s|%s|%s|%s\n' "$now" "$iface" "$rx" "$tx" >> "$RAW_FILE" || return 1

    if [ -f "$LAST_FILE" ]; then
        IFS='|' read -r last_ts last_iface last_rx last_tx < "$LAST_FILE"
        if [ "$last_iface" = "$iface" ] && scgkeg_valid_uint "$last_ts" && \
            scgkeg_valid_uint "$last_rx" && scgkeg_valid_uint "$last_tx" && [ "$now" -gt "$last_ts" ]; then
            rx_delta=0
            tx_delta=0
            [ "$rx" -ge "$last_rx" ] && rx_delta=$((rx - last_rx))
            [ "$tx" -ge "$last_tx" ] && tx_delta=$((tx - last_tx))
            add_to_daily "$(today)" "$iface" "$rx_delta" "$tx_delta" || true
        fi
    fi

    printf '%s|%s|%s|%s\n' "$now" "$iface" "$rx" "$tx" > "${LAST_FILE}.new" || return 1
    "$SCGKEG_CHMOD" 0600 "${LAST_FILE}.new" 2>/dev/null || true
    "$SCGKEG_MV" -f "${LAST_FILE}.new" "$LAST_FILE" 2>/dev/null || return 1
    "$SCGKEG_CHMOD" 0600 "$RAW_FILE" "$DAILY_FILE" "$LAST_FILE" 2>/dev/null || true
    maybe_prune
    printf 'Sampled %s\n' "$iface"
}

# Rows are counted as non-empty lines: a file whose last line has no trailing
# newline must not report one row fewer than it holds.
count_rows() {
    [ -f "$1" ] || { printf '0\n'; return 0; }
    "$SCGKEG_AWK" 'NF { n++ } END { print n + 0 }' "$1" 2>/dev/null
}

status() {
    if [ -f "$LAST_FILE" ]; then
        IFS='|' read -r ts iface rx tx < "$LAST_FILE"
        # The counters are absolute totals since boot; the daily row below is
        # the sum of the deltas since midnight. They are different quantities,
        # so they are labelled instead of being printed as if they should match.
        printf 'Interface: %s\nTimestamp: %s\nRX bytes: %s\nTX bytes: %s\n' "$iface" "$ts" "$rx" "$tx"
        now=$(scgkeg_now)
        age=$((now - ts))
        printf 'Sample age: %ss\n' "$age"
        if [ -f "$DAILY_FILE" ]; then
            printf 'Today:\n'
            day=$(today)
            "$SCGKEG_AWK" -F'|' -v d="$day" -v i="$iface" '$1 == d && $2 == i {
                printf "  RX %.2f MiB, TX %.2f MiB\n", $3 / 1048576, $4 / 1048576 }' "$DAILY_FILE" 2>/dev/null
        fi
    else
        printf 'No analytics samples recorded.\n'
    fi
    printf 'Raw samples: %s\nDaily rows: %s\n' \
        "$(count_rows "$RAW_FILE")" "$(count_rows "$DAILY_FILE")"
}

case "${1:-status}" in
    sample) sample ;;
    status) status ;;
    history)
        case "${2:-daily}" in
            daily) "$SCGKEG_CAT" "$DAILY_FILE" 2>/dev/null || true ;;
            raw) "$SCGKEG_CAT" "$RAW_FILE" 2>/dev/null || true ;;
            *) printf 'Usage: %s history {raw|daily}\n' "$0" >&2; exit 2 ;;
        esac
        ;;
    prune) prune ;;
    *)
        printf 'Usage: %s {sample|status|history [raw|daily]|prune}\n' "$0" >&2
        exit 2
        ;;
esac
