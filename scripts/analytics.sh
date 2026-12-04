#!/system/bin/sh
# SCGKEG — traffic analytics and bounded history
# Author: GEKA (@GEKA_EP)
# Channel: https://t.me/SCGKEG
#
# Commands:
#   sample                 collect one interface sample and fold it into today
#   status                 show the latest sample and the rates it implies
#   history [daily|raw]    print retained history
#   history devices        print the per-device daily rows (V2-A)
#   devices                print today's per-device rows (V2-A)
#   prune                  apply retention limits
#
# Interface totals are still the interface totals and are never presented as
# per-device usage. Per-device accounting (V2-A) reads the kernel counters
# the module owns — HTB class bytes for download, ingress police bytes for
# upload — via `qos_engine.sh device-counters`, keys them by MAC, and folds
# them into analytics.devices (see docs/ARCHITECTURE.md).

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
QOS_ENGINE="$ROOTDIR/scripts/qos_engine.sh"
DEVICES_DAILY_FILE="$SCGKEG_DATA_DIR/analytics.devices"
DEVICES_LAST_FILE="$SCGKEG_RUN_DIR/analytics.devices.last"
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
    "$SCGKEG_DATE" '+%Y-%m-%d' 2>/dev/null || printf 'unknown'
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

# Fold per-device deltas into one row per day+MAC (V2-A), mirroring
# add_to_daily: the row is updated in place with the same atomic-write
# discipline (temp + mv 0600). Rows are
#   day|mac|down_bytes|up_bytes|up_drops
# where down_bytes is the download bytes the HTB class passed and up_bytes
# the upload bytes the ingress police let through; up_drops is the packet
# count the police dropped, kept separate from usage.
add_to_devices_daily() {
    day="$1"
    mac="$2"
    dl_delta="$3"
    up_delta="$4"
    drops_delta="$5"
    temp="${DEVICES_DAILY_FILE}.new.$$"
    if [ -f "$DEVICES_DAILY_FILE" ]; then
        "$SCGKEG_AWK" -F'|' -v d="$day" -v m="$mac" -v dl="$dl_delta" -v up="$up_delta" -v dr="$drops_delta" '
            BEGIN { OFS = "|" }
            {
                if ($1 == d && $2 == m) { $3 = $3 + dl; $4 = $4 + up; $5 = $5 + dr; hit = 1 }
                print
            }
            END { if (!hit) print d, m, dl, up, dr }
        ' "$DEVICES_DAILY_FILE" > "$temp" 2>/dev/null || return 1
    else
        printf '%s|%s|%s|%s|%s\n' "$day" "$mac" "$dl_delta" "$up_delta" "$drops_delta" > "$temp" || return 1
    fi
    "$SCGKEG_CHMOD" 0600 "$temp" 2>/dev/null || true
    "$SCGKEG_MV" -f "$temp" "$DEVICES_DAILY_FILE" 2>/dev/null
}

# Sample the per-device counters and fold the deltas into analytics.devices.
# Best-effort by design: it never fails the interface sample, and a device
# with no counters (no limit, BusyBox tc) simply has no per-device row.
# Deltas are taken against run/analytics.devices.last
# (mac|dl_class|dl_bytes|up_prio|up_bytes|up_drops). A counter that went
# backwards — a qdisc rebuild zeroes the counters — or a class/prio that
# changed re-baselines that direction instead of counting as negative
# usage or a huge jump. A MAC whose bind row is gone (limit removed) drops
# out of the last file; a MAC whose bind row survives but whose class or
# filter is temporarily absent keeps its baseline row, so the next sample
# after the class returns re-baselines instead of jumping.
sample_devices() {
    iface="$1"
    [ -f "$QOS_ENGINE" ] || return 1
    counters=$(scgkeg_run "$QOS_ENGINE" device-counters "$iface" 2>/dev/null) || {
        scgkeg_warn "per-device sample skipped: counters unavailable for $iface"
        return 1
    }
    [ -n "$counters" ] || return 0

    day=$(today)
    tmp_last="${DEVICES_LAST_FILE}.new.$$"
    : > "$tmp_last" || return 1
    # MACs that still have a bind row: their baseline survives a tick where
    # the class or filter is temporarily absent.
    bind_macs=""
    if [ -f "$SCGKEG_DATA_DIR/device.bind" ]; then
        bind_macs=$("$SCGKEG_AWK" -F'|' '$2 ~ /^[0-9A-Fa-f][0-9A-Fa-f](:[0-9A-Fa-f][0-9A-Fa-f])+$/ { if (!seen[tolower($2)]++) printf "%s ", tolower($2) }' "$SCGKEG_DATA_DIR/device.bind" 2>/dev/null || true)
    fi
    seen_macs=""
    while IFS='|' read -r mac dl_class dl_bytes up_prio up_bytes up_drops; do
        [ -n "$mac" ] || continue
        scgkeg_valid_uint "$dl_bytes" || dl_bytes=0
        scgkeg_valid_uint "$up_bytes" || up_bytes=0
        scgkeg_valid_uint "$up_drops" || up_drops=0
        prev_dl_class="-"; prev_dl_bytes=""; prev_up_prio="-"; prev_up_bytes=""; prev_up_drops=""
        if [ -f "$DEVICES_LAST_FILE" ]; then
            prev=$("$SCGKEG_AWK" -F'|' -v m="$mac" '$1 == m { print; exit }' "$DEVICES_LAST_FILE" 2>/dev/null)
            if [ -n "$prev" ]; then
                # shellcheck disable=SC2034 # _pm is the MAC, already known
                IFS='|' read -r _pm prev_dl_class prev_dl_bytes prev_up_prio prev_up_bytes prev_up_drops <<PREV_EOF
$prev
PREV_EOF
            fi
        fi
        dl_delta=0
        up_delta=0
        drops_delta=0
        if [ -n "$prev_dl_bytes" ] && [ "$dl_class" != "-" ] && [ "$prev_dl_class" != "-" ]; then
            if [ "$dl_class" = "$prev_dl_class" ] && scgkeg_valid_uint "$prev_dl_bytes" && [ "$dl_bytes" -ge "$prev_dl_bytes" ]; then
                dl_delta=$((dl_bytes - prev_dl_bytes))
            fi
            # Otherwise the class was rebuilt or replaced: re-baseline, delta 0.
        fi
        if [ -n "$prev_up_bytes" ] && [ "$up_prio" != "-" ] && [ "$prev_up_prio" != "-" ]; then
            if [ "$up_prio" = "$prev_up_prio" ] && scgkeg_valid_uint "$prev_up_bytes" && [ "$up_bytes" -ge "$prev_up_bytes" ]; then
                up_delta=$((up_bytes - prev_up_bytes))
                if scgkeg_valid_uint "$prev_up_drops" && [ "$up_drops" -ge "$prev_up_drops" ]; then
                    drops_delta=$((up_drops - prev_up_drops))
                fi
            fi
            # Otherwise the filter was rebuilt or replaced: re-baseline, delta 0.
        fi
        if [ "$dl_delta" -gt 0 ] || [ "$up_delta" -gt 0 ] || [ "$drops_delta" -gt 0 ]; then
            add_to_devices_daily "$day" "$mac" "$dl_delta" "$up_delta" "$drops_delta" || true
        fi
        printf '%s|%s|%s|%s|%s|%s\n' "$mac" "$dl_class" "$dl_bytes" "$up_prio" "$up_bytes" "$up_drops" >> "$tmp_last"
        seen_macs="$seen_macs $mac"
    done <<COUNTERS_EOF
$counters
COUNTERS_EOF
    # Baselines for bound MACs that had no counter row this tick (class or
    # filter temporarily absent): keep them, so the next sample after the
    # class returns re-baselines instead of jumping.
    if [ -f "$DEVICES_LAST_FILE" ] && [ -n "$bind_macs" ]; then
        while IFS='|' read -r mac dl_class dl_bytes up_prio up_bytes up_drops; do
            [ -n "$mac" ] || continue
            case " $seen_macs " in
                *" $mac "*) continue ;;
            esac
            case " $bind_macs " in
                *" $mac "*) printf '%s|%s|%s|%s|%s|%s\n' "$mac" "$dl_class" "$dl_bytes" "$up_prio" "$up_bytes" "$up_drops" >> "$tmp_last" ;;
            esac
        done < "$DEVICES_LAST_FILE"
    fi
    "$SCGKEG_CHMOD" 0600 "$tmp_last" 2>/dev/null || true
    "$SCGKEG_MV" -f "$tmp_last" "$DEVICES_LAST_FILE" 2>/dev/null || return 1
    return 0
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
    # Per-device daily rows share the daily retention: 30 days, same pruning
    # discipline as analytics.daily. The last-sample snapshot is not pruned:
    # it is a baseline, not history.
    if [ -f "$DEVICES_DAILY_FILE" ]; then
        cutoff_day=$(scgkeg_epoch_ymd "$((now - RETENTION_DAILY))" 2>/dev/null || printf '')
        if [ -n "$cutoff_day" ]; then
            "$SCGKEG_AWK" -F'|' -v cutoff="$cutoff_day" '$1 >= cutoff' "$DEVICES_DAILY_FILE" \
                > "${DEVICES_DAILY_FILE}.new" 2>/dev/null || true
            [ -f "${DEVICES_DAILY_FILE}.new" ] && "$SCGKEG_MV" -f "${DEVICES_DAILY_FILE}.new" "$DEVICES_DAILY_FILE" 2>/dev/null || true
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
    # Per-device accounting is best-effort: it must never fail the interface
    # sample, and a device with no counters simply has no per-device row.
    sample_devices "$iface" || true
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
    # Per-device usage today, kept separate from the interface totals above:
    # the two are different quantities and must never be read as each other.
    if [ -f "$DEVICES_DAILY_FILE" ]; then
        printf 'Per-device today:\n'
        day=$(today)
        rows=$("$SCGKEG_AWK" -F'|' -v d="$day" '$1 == d {
                printf "  %s down %.2f MiB, up %.2f MiB (%s dropped)\n", $2, $3 / 1048576, $4 / 1048576, $5; n++ }
            END { if (n == 0) print "  no device usage recorded today" }' "$DEVICES_DAILY_FILE" 2>/dev/null)
        printf '%s\n' "$rows"
    fi
    printf 'Raw samples: %s\nDaily rows: %s\nPer-device rows: %s\n' \
        "$(count_rows "$RAW_FILE")" "$(count_rows "$DAILY_FILE")" "$(count_rows "$DEVICES_DAILY_FILE")"
}

case "${1:-status}" in
    sample) sample ;;
    status) status ;;
    devices)
        day=$(today)
        [ -f "$DEVICES_DAILY_FILE" ] && "$SCGKEG_AWK" -F'|' -v d="$day" '$1 == d' "$DEVICES_DAILY_FILE" 2>/dev/null || true
        ;;
    history)
        case "${2:-daily}" in
            daily) "$SCGKEG_CAT" "$DAILY_FILE" 2>/dev/null || true ;;
            raw) "$SCGKEG_CAT" "$RAW_FILE" 2>/dev/null || true ;;
            devices) "$SCGKEG_CAT" "$DEVICES_DAILY_FILE" 2>/dev/null || true ;;
            *) printf 'Usage: %s history {raw|daily|devices}\n' "$0" >&2; exit 2 ;;
        esac
        ;;
    prune) prune ;;
    *)
        printf 'Usage: %s {sample|status|devices|history [raw|daily|devices]|prune}\n' "$0" >&2
        exit 2
        ;;
esac
