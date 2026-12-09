#!/system/bin/sh
# SCGKEG — traffic analytics and bounded history
# Author: GEKA (@GEKA_EP)
# Channel: https://t.me/SCGKEG
#
# Commands:
#   sample                 collect one interface sample and fold it into today
#   status                 show the latest sample and the rates it implies
#   history [daily|raw]    print retained history
#   history devices-weekly [mac]
#                          print per-device usage aggregated by Monday-start
#                          week (V2-C), one row per week+MAC
#   prune                  apply retention limits
#
# Only kernel interface counters are recorded. Aggregate interface bytes are
# never presented as per-device usage; per-device accounting needs tc class
# statistics (see docs/ARCHITECTURE.md). The weekly view (V2-C) reads the
# per-device daily rows V2-A folds into data/analytics.devices
# (day|mac|down|up|drops, 62-day retention, PR #5); it is a window over those
# retained rows, not a separate store, so it prints nothing until V2-A lands.
#   history devices        print the per-device daily rows (V2-A)
#   devices                print today's per-device rows (V2-A)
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
# Per-device daily rows, written by the V2-A accounting (PR #5):
# day|mac|down_bytes|up_bytes|up_drops. The weekly view only reads this file.
DEVICES_DAILY_FILE="$SCGKEG_DATA_DIR/analytics.devices"
QOS_ENGINE="$ROOTDIR/scripts/qos_engine.sh"
DEVICES_LAST_FILE="$SCGKEG_RUN_DIR/analytics.devices.last"
RETENTION_RAW=86400
# The daily rows are what a quota total is summed from, and the longest quota
# window is a monthly one: cycle day 1 through the 31st is 31 days. At 30 days
# the oldest day of that window had already been pruned, so a monthly usage
# figure could read low with nothing to show for it. 62 days covers the
# current window and the previous one (docs/ARCHITECTURE.md V2-C), so the
# monthly total is exact and the previous month stays readable.
#
# Lowering this number fails six assertions in tests/test_analytics.sh, and
# the comment says so because they are a file away from here:
#   - "daily retention outlives the longest monthly quota window" reads this
#     value and requires at least 32 days;
#   - "a row 31 days old survives prune, so a monthly total is exact" writes a
#     row dated 31 days before the faked today and requires prune to keep it.
#     Prune keeps a row whose day is on or after the cutoff, so a 30-day
#     window drops that row;
#   - the weekly view derives its own cutoff from this same value, so "row
#     exactly at the retention cutoff is included" and the three weekly
#     assertions that carry that week's row fail with it: the Monday-start
#     aggregation and the two MAC filters.
# Change the tests deliberately or not at all.
RETENTION_DAILY=5356800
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
# (mac|dl_class|dl_bytes|up_prio|up_bytes|up_drops). A download counter
# that went backwards — a qdisc rebuild zeroes the counters — or a
# class/prio that changed re-baselines that direction instead of
# counting as negative usage or a huge jump. The upload counter is
# different: up_bytes is the COMPUTED let-through estimate (Sent minus
# dropped packets at the mean packet size), and that estimate is not
# monotonic — a burst of drops can lower it while the raw Sent counter
# still rises. So a nonzero dip in up_bytes is estimator noise, not a
# rebuild: delta 0 and the old baseline is kept, so the recovery is not
# counted as new usage. Only a prio change or a reset of up_bytes to
# zero re-baselines the upload direction. A MAC whose bind row is gone
# (limit removed) drops out of the last file; a MAC whose bind row
# survives but whose class or filter is temporarily absent keeps its
# baseline row, so the next sample after the class returns re-baselines
# instead of jumping.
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
            elif [ "$up_prio" = "$prev_up_prio" ] && scgkeg_valid_uint "$prev_up_bytes" \
                && [ "$up_bytes" -gt 0 ] && [ "$up_bytes" -lt "$prev_up_bytes" ]; then
                # Computed up_bytes dipped without resetting: the
                # let-through estimate is not monotonic (a burst of drops
                # can lower it while raw Sent still rises), so this is
                # estimator noise, not a rebuild. Delta 0, and keep the
                # old baseline: adopting the dipped value would count the
                # recovery as new usage. Only a prio change or a reset to
                # zero re-baselines (Theodorus, PR #33 review). The drops
                # baseline is kept with it, so the drops that arrived with
                # the dip are still counted when the bytes recover.
                up_bytes="$prev_up_bytes"
                if scgkeg_valid_uint "$prev_up_drops"; then
                    up_drops="$prev_up_drops"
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
    # Per-device daily rows share the daily retention, which has to outlive
    # the longest quota window (a month) or a monthly total reads low. Same
    # pruning discipline as analytics.daily. The last-sample snapshot is not
    # pruned: it is a baseline, not history.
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

# Weekly per-device history (V2-C). Aggregates the retained per-device
# daily rows (data/analytics.devices, day|mac|down|up|drops) into one row
# per Monday-start week and MAC:
#   week_start|mac|down_bytes|up_bytes|up_drops|days
# where week_start is the Monday (YYYY-MM-DD) of the week and days is the
# number of daily rows folded in — so a partial week (a device seen on 2
# of 7 days, or a week at the retention edge) is visible as such instead
# of looking like a full week. An optional MAC argument restricts the view
# to one device. Only rows inside the retention window are counted,
# the same window prune() applies, so a week at the edge never mixes a
# pruned day back in. Weeks are computed by pure awk date arithmetic
# (days-from-civil / civil-from-days, the inverse of scgkeg_epoch_ymd):
# Android's toybox date has no portable day-of-week option, and the view
# must not depend on the date(1) flavour. Rows that fail validation
# (bad day, non-numeric bytes, a day that does not round-trip, e.g. Feb 30)
# are skipped, never counted. A missing devices file prints nothing.
devices_weekly() {
    mac_filter="${1:-}"
    [ -f "$DEVICES_DAILY_FILE" ] || return 0
    now=$(scgkeg_now)
    cutoff_day=$(scgkeg_epoch_ymd "$((now - RETENTION_DAILY))" 2>/dev/null || printf '')
    tmp="${DEVICES_DAILY_FILE}.weekly.$$"
    "$SCGKEG_AWK" -F'|' -v cutoff="$cutoff_day" -v want="$mac_filter" '
        function days_from_civil(y, m, d,    yy, era, yoe, doy, doe) {
            yy = y - (m <= 2)
            era = int(yy / 400)
            yoe = yy - era * 400
            doy = int((153 * (m + (m > 2 ? -3 : 9)) + 2) / 5) + d - 1
            doe = yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy
            return era * 146097 + doe - 719468
        }
        function civil_from_days(z,    era, doe, yoe, y, doy, mp, d, m) {
            z += 719468
            era = int(z / 146097); doe = z - era * 146097
            yoe = int((doe - int(doe / 1460) + int(doe / 36524) - int(doe / 146096)) / 365)
            y = yoe + era * 400
            doy = doe - (365 * yoe + int(yoe / 4) - int(yoe / 100))
            mp = int((5 * doy + 2) / 153)
            d = doy - int((153 * mp + 2) / 5) + 1
            m = mp < 10 ? mp + 3 : mp - 9
            if (m <= 2) y++
            return sprintf("%04d-%02d-%02d", y, m, d)
        }
        NF == 5 && $1 ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/ \
            && $2 != "" && $3 ~ /^[0-9]+$/ && $4 ~ /^[0-9]+$/ && $5 ~ /^[0-9]+$/ \
            && (cutoff == "" || $1 >= cutoff) \
            && (want == "" || tolower($2) == tolower(want)) {
            split($1, p, "-")
            days = days_from_civil(p[1] + 0, p[2] + 0, p[3] + 0)
            # A day that does not round-trip is not a real calendar day.
            if (civil_from_days(days) != $1) next
            # 1970-01-01 was a Thursday, so Monday-based weekday is (days+3)%7.
            week = civil_from_days(days - ((days + 3) % 7))
            key = week "|" $2
            down[key] += $3; up[key] += $4; drops[key] += $5; ndays[key]++
        }
        END {
            for (k in down) {
                split(k, a, "|")
                printf "%s|%s|%d|%d|%d|%d\n", a[1], a[2], down[k], up[k], drops[k], ndays[k]
            }
        }
    ' "$DEVICES_DAILY_FILE" > "$tmp" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
    if scgkeg_cmd_usable "$SCGKEG_SORT"; then
        LC_ALL=C "$SCGKEG_SORT" "$tmp" 2>/dev/null || "$SCGKEG_CAT" "$tmp" 2>/dev/null
    else
        "$SCGKEG_CAT" "$tmp" 2>/dev/null
    fi
    rm -f "$tmp" 2>/dev/null
    return 0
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
            devices-weekly) devices_weekly "${3:-}" ;;
            devices) "$SCGKEG_CAT" "$DEVICES_DAILY_FILE" 2>/dev/null || true ;;
            *) printf 'Usage: %s history {raw|daily|devices|devices-weekly [mac]}\n' "$0" >&2; exit 2 ;;
        esac
        ;;
    prune) prune ;;
    *)
        printf 'Usage: %s {sample|status|devices|history [raw|daily|devices|devices-weekly [mac]]|prune}\n' "$0" >&2
        exit 2
        ;;
esac
