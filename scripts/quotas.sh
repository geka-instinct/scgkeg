#!/system/bin/sh
# SCGKEG — daily quotas per device (V2-B)
# Author: GEKA (@GEKA_EP)
# Channel: https://t.me/SCGKEG
#
# Commands:
#   set MAC PERIOD DOWN_BYTES UP_BYTES ACTION [THROTTLE_KBPS] [CYCLE_START_DAY]
#                              define a quota (0 bytes = unlimited)
#   get MAC                    print the quota definition and state for one MAC
#   list                       print every quota definition
#   usage MAC                  print usage vs allowance for one MAC
#   status [MAC]               human-readable quota state (all MACs, or one)
#   grant MAC DOWN_BYTES UP_BYTES
#                              add extra bytes for the current cycle only
#   clear MAC                  remove the quota (lifting any active action)
#   tick                       evaluate every quota (run by the supervisor)
#   evaluate MAC               evaluate one quota now
#   active-rate MAC DIRECTION  print the action rate when a quota action is
#                              active (read helper for timers.sh)
#   base-rate MAC DIRECTION    print the rate a quota restore returns to
#                              (read helper for timers.sh)
#
# A quota is keyed by MAC, never by IP: the IP changes on every hotspot
# subnet change, the MAC is the identity. Consumption is read, never
# recomputed, from the per-device daily rows V2-A folds into
# data/analytics.devices (day|mac|down|up|drops) — the quota path never
# computes deltas itself, so a counter reset can only delay an action,
# never cause one. Quotas merge after PR #5 (V2-A); until then the file is
# read when present and a missing file is zero usage.
#
# Download quotas enforce: at 100% the configured action (throttle to a
# rate, or soft-block at 1 kbit/s) is applied through qos_engine.sh
# apply-device, which writes the action rate into the recorded policy
# (data/qos.devices) so reconcile() does not undo it; the rate in force
# before the action is kept in data/quotas.state for the restore.
# Upload quotas are accounting only until the IPA offload bypass is fixed
# on device: the ingress police counters under-count real upload (most of
# it bypasses the filter), so upload usage is a lower bound, labelled
# "policed traffic only", and no upload action is wired. A hard block has
# no primitive in this engine, so `block` is refused; V2-B ships
# throttle + soft-block only.
#
# Periods are calendar periods in UTC, the same day the analytics rows are
# keyed by and the logs are stamped with: daily resets at UTC midnight,
# weekly on Monday 00:00 UTC, monthly on cycle_start_day 00:00 UTC (02:00
# on a UTC+2 phone). The module reads no timezone, so UTC is the only day
# it can know on every device.
# There is no wake mechanism: the reset happens on the first tick after
# the boundary, and the log says whether it was on time or a catch-up.
# The more restrictive of a quota action and a timed limit wins, and each
# restore path consults the other's state (see docs/ARCHITECTURE.md).
# A quota set on a device with no limit installs a counting class (and a
# counting police filter for upload) at the unlimited ceiling, so the
# device's traffic is counted; clearing the quota removes the counting
# objects when no other policy needs them.
# Quotas are IPv4-only: IPv6 traffic is neither counted nor shaped
# (V2-F), and a device that rotates its MAC gets a fresh quota.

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
QOS="$ROOTDIR/scripts/qos_engine.sh"
if [ ! -f "$COMMON" ]; then
    printf 'quotas.sh: common.sh is missing\n' >&2
    exit 1
fi
# shellcheck disable=SC1090
. "$COMMON" || exit 1
umask 077
scgkeg_init_state || exit 1

QUOTAS_CONF="$SCGKEG_DATA_DIR/quotas.conf"
QUOTAS_STATE="$SCGKEG_DATA_DIR/quotas.state"
DEVICES_DAILY="$SCGKEG_DATA_DIR/analytics.devices"
DEVICE_FILE="$SCGKEG_DATA_DIR/qos.devices"
DEVICE_UP_FILE="$SCGKEG_DATA_DIR/qos.devices.up"
BIND_FILE="$SCGKEG_DATA_DIR/device.bind"
CLIENTS_FILE="$SCGKEG_DATA_DIR/clients.snapshot"
TIMERS_FILE=$(scgkeg_timers_file)
SOFT_BLOCK_KBPS=1

# Quota actions go through the engine, which cancels a device timer on a
# manual apply unless SCGKEG_TIMER_INTERNAL is set: a quota action must
# never cancel a running timer (the two coexist; the more restrictive
# rate wins).
qos() {
    SCGKEG_TIMER_INTERNAL=1 scgkeg_run "$QOS" "$@"
}

# Quota events are logged where the diagnostic bundle looks: the
# supervisor tick runs with SCGKEG_LOG_FILE=service.log, which the bundle
# does not include, so outcomes are also written to the data log
# (scgkeg.log) — the same pattern timers.sh expire_log() uses.
quota_log() {
    scgkeg_log "$*"
    data_log="${SCGKEG_LOG_DIR:-}/scgkeg.log"
    [ -n "$data_log" ] && [ "${SCGKEG_LOG_FILE:-}" != "$data_log" ] && \
        printf '[%s] %s\n' "$("$SCGKEG_DATE" -u '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" "$*" >> "$data_log" 2>/dev/null || true
}

# The quota day is the UTC day: the same day the log lines and the
# analytics rows are stamped with (C-C12). A local '+%Y-%m-%d' on UTC+2
# flipped the window at 00:00 local, which is 22:00 UTC, so the rows filed
# under the UTC day fell out of it for two hours every night.
quota_today() {
    "$SCGKEG_DATE" -u '+%Y-%m-%d' 2>/dev/null || printf 'unknown'
}

quota_norm_mac() {
    printf '%s' "${1:-}" | "$SCGKEG_AWK" '{ print tolower($0) }' 2>/dev/null
}

# --- Calendar arithmetic ---------------------------------------------------
# Period windows are compared as calendar dates in UTC, the day the daily
# rows are filed under, so a boundary cannot move with the phone's
# timezone. The day number counts proleptic Gregorian days since
# 1970-01-01 (Howard Hinnant's civil algorithms, the inverse of
# scgkeg_epoch_ymd). No GNU date parsing: Android's date has no portable
# epoch-to-day option.

# Civil day number of a YYYY-MM-DD date.
quota_ymd_days() {
    "$SCGKEG_AWK" -v d="${1:-}" '
        BEGIN {
            n = split(d, p, "-")
            if (n != 3) exit 1
            y = p[1] + 0; m = p[2] + 0; day = p[3] + 0
            if (y < 1 || m < 1 || m > 12 || day < 1 || day > 31) exit 1
            if (m <= 2) y--
            era = int((y >= 0 ? y : y - 399) / 400)
            yoe = y - era * 400
            mp = (m > 2) ? m - 3 : m + 9
            doy = int((153 * mp + 2) / 5) + day - 1
            doe = yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy
            print era * 146097 + doe - 719468
        }' 2>/dev/null
}

# YYYY-MM-DD of a civil day number.
quota_days_ymd() {
    "$SCGKEG_AWK" -v n="${1:-0}" '
        BEGIN {
            z = n + 719468
            era = int((z >= 0 ? z : z - 146096) / 146097)
            doe = z - era * 146097
            yoe = int((doe - int(doe / 1460) + int(doe / 36524) - int(doe / 146096)) / 365)
            y = yoe + era * 400
            doy = doe - (365 * yoe + int(yoe / 4) - int(yoe / 100))
            mp = int((5 * doy + 2) / 153)
            d = doy - int((153 * mp + 2) / 5) + 1
            m = mp < 10 ? mp + 3 : mp - 9
            if (m <= 2) y++
            printf "%04d-%02d-%02d\n", y, m, d
        }' 2>/dev/null
}

quota_days_in_month() {
    "$SCGKEG_AWK" -v y="$1" -v m="$2" 'BEGIN {
        if (m == 2) { leap = (y % 4 == 0 && (y % 100 != 0 || y % 400 == 0)); print leap ? 29 : 28 }
        else if (m == 4 || m == 6 || m == 9 || m == 11) print 30
        else print 31
    }' 2>/dev/null
}

# The period-start date (YYYY-MM-DD) of the period containing TODAY for
# PERIOD with monthly cycle day CYCLE_DAY. Daily starts today, weekly on
# the Monday of this week, monthly on the most recent cycle_start_day
# (clamped to the last day of the month when the month is shorter).
quota_period_start() {
    period="$1"; cycle_day="${2:-1}"; today="${3:-$(quota_today)}"
    case "$period" in
        daily) printf '%s\n' "$today"; return 0 ;;
        weekly)
            today_num=$(quota_ymd_days "$today") || return 1
            # 1970-01-01 was a Thursday: (num + 3) % 7 is 0 on a Monday.
            weekday_mon0=$(( (today_num + 3) % 7 ))
            quota_days_ymd $((today_num - weekday_mon0)) || return 1
            return 0
            ;;
        monthly)
            y=${today%%-*}; rest=${today#*-}; m=${rest%%-*}; d=${rest#*-}
            case "$m" in 0*) m=${m#0} ;; esac
            case "$d" in 0*) d=${d#0} ;; esac
            y=$((y + 0)); m=$((m + 0)); d=$((d + 0))
            cycle_day=$((cycle_day + 0))
            if [ "$d" -ge "$cycle_day" ]; then
                sy=$y; sm=$m
            elif [ "$m" -eq 1 ]; then
                sy=$((y - 1)); sm=12
            else
                sy=$y; sm=$((m - 1))
            fi
            dim=$(quota_days_in_month "$sy" "$sm") || return 1
            [ "$cycle_day" -gt "$dim" ] && cycle_day=$dim
            printf '%04d-%02d-%02d\n' "$sy" "$sm" "$cycle_day"
            return 0
            ;;
    esac
    return 1
}

# Seconds since UTC midnight, for the on-time/catch-up judgement at a
# period boundary: the tick is on time when it runs within one supervisor
# interval of the boundary. UTC, so the number matches the boundary the
# window actually uses.
quota_seconds_since_midnight() {
    h=$("$SCGKEG_DATE" -u '+%H' 2>/dev/null || printf 0)
    mi=$("$SCGKEG_DATE" -u '+%M' 2>/dev/null || printf 0)
    s=$("$SCGKEG_DATE" -u '+%S' 2>/dev/null || printf 0)
    case "$h" in 0*) h=${h#0} ;; esac
    case "$mi" in 0*) mi=${mi#0} ;; esac
    case "$s" in 0*) s=${s#0} ;; esac
    printf '%s\n' $(( (h + 0) * 3600 + (mi + 0) * 60 + (s + 0) )) 2>/dev/null || printf '0\n'
}

quota_supervisor_interval() {
    interval=$(scgkeg_get_config "$SCGKEG_CONFIG_DIR/settings.conf" interval 2>/dev/null || true)
    scgkeg_valid_uint "$interval" && [ "$interval" -ge 10 ] 2>/dev/null && [ "$interval" -le 3600 ] 2>/dev/null \
        && printf '%s\n' "$interval" || printf '30\n'
}

# --- Consumption (a pure reader of the V2-A contract) ----------------------
# Sum the per-device daily rows (day|mac|down|up|drops) for MAC inside the
# window [START, TODAY]. Prints down|up. A missing file is zero usage,
# never an error: the quota tick must keep working before V2-A's sampler
# has written its first row. Deltas are never computed here — that is
# V2-A's job, and re-deriving them would duplicate its reset handling.
quota_usage_bytes() {
    mac="$1"; start="$2"; today="${3:-$(quota_today)}"
    [ -f "$DEVICES_DAILY" ] || { printf '0|0\n'; return 0; }
    "$SCGKEG_AWK" -F'|' -v m="$mac" -v s="$start" -v t="$today" '
        $2 == m && $1 >= s && $1 <= t { dl += $3; up += $4 }
        END { printf "%d|%d\n", dl + 0, up + 0 }' "$DEVICES_DAILY" 2>/dev/null || printf '0|0\n'
}

quota_pct() {
    "$SCGKEG_AWK" -v u="${1:-0}" -v a="${2:-0}" 'BEGIN { printf "%d", (a + 0 > 0) ? (u * 100 / a) : 0 }' 2>/dev/null || printf '0\n'
}

# --- Quota definition and state files --------------------------------------
# quotas.conf rows: mac|period|down_bytes|up_bytes|action|throttle_kbps|cycle_start_day
#   down/up bytes 0 = unlimited; action throttle|soft-block; throttle_kbps
#   is the download rate for throttle (0 for soft-block); cycle_start_day
#   1-31, monthly only, default 1.
# quotas.state rows:
#   mac|down_active|up_active|previous_down|base_down|warn80_down|warn90_down|warn80_up|warn90_up|warn100_up|granted_down|granted_up|counting_down|counting_up|last_period
#   down_active/up_active: whether the action is applied (up_active is
#   always 0 in V2-B: upload actions are gated on the offload fix).
#   previous_down: the recorded download rate in force when the action
#   fired (may be a timed rate); base_down: the rate to restore when no
#   timer is running (the timer's previous when one was, else previous).
#   warn*: once-per-cycle warning markers, cleared at rollover and when
#   usage drops back below the threshold (a grant). granted_*: extra bytes
#   for the current cycle only. counting_*: the counting class/filter was
#   installed by quotas.sh. last_period: the period key of the last
#   evaluation (the period-start date), for rollover detection.
# Both files follow the module's state-file discipline: temp file +
# rename, 0600, registered in database.sh.

quota_conf_row() {
    [ -f "$QUOTAS_CONF" ] || return 1
    "$SCGKEG_AWK" -F'|' -v m="$1" '$1 == m { print; exit }' "$QUOTAS_CONF" 2>/dev/null
}

quota_state_row() {
    [ -f "$QUOTAS_STATE" ] || return 1
    "$SCGKEG_AWK" -F'|' -v m="$1" '$1 == m { print; exit }' "$QUOTAS_STATE" 2>/dev/null
}

quota_conf_write() {
    # $1..$7: mac period down up action throttle cycle_day
    temp="${QUOTAS_CONF}.new.$$"
    if [ -f "$QUOTAS_CONF" ]; then
        "$SCGKEG_AWK" -F'|' -v m="$1" '$1 != m' "$QUOTAS_CONF" > "$temp" 2>/dev/null || : > "$temp"
    else
        : > "$temp" || return 1
    fi
    printf '%s|%s|%s|%s|%s|%s|%s\n' "$1" "$2" "$3" "$4" "$5" "$6" "$7" >> "$temp" || return 1
    "$SCGKEG_CHMOD" 0600 "$temp" 2>/dev/null || true
    "$SCGKEG_MV" -f "$temp" "$QUOTAS_CONF" 2>/dev/null
}

quota_conf_drop() {
    [ -f "$QUOTAS_CONF" ] || return 0
    temp="${QUOTAS_CONF}.new.$$"
    "$SCGKEG_AWK" -F'|' -v m="$1" '$1 != m' "$QUOTAS_CONF" > "$temp" 2>/dev/null || return 1
    "$SCGKEG_MV" -f "$temp" "$QUOTAS_CONF" 2>/dev/null || return 1
    [ -s "$QUOTAS_CONF" ] || "$SCGKEG_RM" -f "$QUOTAS_CONF" 2>/dev/null
    return 0
}

quota_state_write() {
    # The 15 state fields in order; callers pass validated values only.
    temp="${QUOTAS_STATE}.new.$$"
    if [ -f "$QUOTAS_STATE" ]; then
        "$SCGKEG_AWK" -F'|' -v m="$1" '$1 != m' "$QUOTAS_STATE" > "$temp" 2>/dev/null || : > "$temp"
    else
        : > "$temp" || return 1
    fi
    printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
        "$1" "$2" "$3" "$4" "$5" "$6" "$7" "$8" "$9" "${10}" "${11}" "${12}" "${13}" "${14}" "${15}" >> "$temp" || return 1
    "$SCGKEG_CHMOD" 0600 "$temp" 2>/dev/null || true
    "$SCGKEG_MV" -f "$temp" "$QUOTAS_STATE" 2>/dev/null
}

quota_state_drop() {
    [ -f "$QUOTAS_STATE" ] || return 0
    temp="${QUOTAS_STATE}.new.$$"
    "$SCGKEG_AWK" -F'|' -v m="$1" '$1 != m' "$QUOTAS_STATE" > "$temp" 2>/dev/null || return 1
    "$SCGKEG_MV" -f "$temp" "$QUOTAS_STATE" 2>/dev/null || return 1
    [ -s "$QUOTAS_STATE" ] || "$SCGKEG_RM" -f "$QUOTAS_STATE" 2>/dev/null
    return 0
}

# --- Device resolution ------------------------------------------------------
# The IPv4 address MAC uses now: the engine's binding first (a device with
# a limit is bound there), then the neighbour snapshot with the same
# liveness ranking bind_ip_for_mac uses. Prints the address, or nothing
# when the device is away.
quota_ip_for_mac() {
    mac="$1"
    if [ -f "$BIND_FILE" ]; then
        ip=$("$SCGKEG_AWK" -F'|' -v m="$mac" '($1 == "down" || $1 == "up") && tolower($2) == m && $4 != "-" { print $4; exit }' "$BIND_FILE" 2>/dev/null)
        [ -n "$ip" ] && { printf '%s\n' "$ip"; return 0; }
    fi
    [ -f "$CLIENTS_FILE" ] || return 1
    "$SCGKEG_AWK" -F'|' -v m="$mac" '
        tolower($2) == m && ($5 == "" || $5 == "ipv4") && $3 != "FAILED" && $3 != "INCOMPLETE" {
            r = ($3 == "REACHABLE") ? 4 : ($3 == "DELAY") ? 3 : ($3 == "PROBE") ? 2 : 1
            if (r > best) { best = r; ip = $1 }
        }
        END { if (ip != "") print ip; else exit 1 }' "$CLIENTS_FILE" 2>/dev/null
}

# A still-running device timer for IP: prints previous|rate|expires, where
# rate is the timer's own rate (field 6; empty for rows written before
# this chunk added it). Nothing when no timer is running.
quota_timer_for_ip() {
    ip="$1"
    [ -f "$TIMERS_FILE" ] || return 1
    now=$(scgkeg_now) || return 1
    scgkeg_valid_uint "$now" || return 1
    "$SCGKEG_AWK" -F'|' -v k="$ip" -v now="$now" '$1 == "device" && $2 == k && $3 + 0 > now + 0 { printf "%s|%s|%s\n", $5, $6, $3; found = 1; exit } END { exit !found }' "$TIMERS_FILE" 2>/dev/null
}

# The recorded download / upload rate for IP, or `none` when there is no
# limit. The recorded policy is what reconcile() keeps the live class at,
# so it is the live rate for a healthy device.
quota_down_rate_for_ip() {
    [ -f "$DEVICE_FILE" ] || { printf 'none\n'; return 0; }
    kbps=$("$SCGKEG_AWK" -F'|' -v ip="$1" '$1 == ip { print $2; exit }' "$DEVICE_FILE" 2>/dev/null)
    if scgkeg_valid_uint "$kbps"; then printf '%s\n' "$kbps"; else printf 'none\n'; fi
}

quota_up_rate_for_ip() {
    [ -f "$DEVICE_UP_FILE" ] || { printf 'none\n'; return 0; }
    kbps=$("$SCGKEG_AWK" -F'|' -v ip="$1" '$1 == ip { print $2; exit }' "$DEVICE_UP_FILE" 2>/dev/null)
    if scgkeg_valid_uint "$kbps"; then printf '%s\n' "$kbps"; else printf 'none\n'; fi
}

# The rate a quota action applies: the throttle rate, or 1 kbit/s for a
# soft-block. Prints nothing for an unknown action.
quota_action_rate() {
    case "$1" in
        throttle)
            scgkeg_valid_uint "$2" && [ "$2" -gt 0 ] 2>/dev/null && printf '%s\n' "$2"
            ;;
        soft-block) printf '%s\n' "$SOFT_BLOCK_KBPS" ;;
    esac
}

# --- Enforcement ------------------------------------------------------------
# Apply the download quota action for MAC on IP. Records the previous and
# base rates: previous is the live (recorded) rate at fire time — which
# may be a timed rate — and base is the timer's previous when a timer is
# running, else previous. Prints previous|base on success.
quota_fire_down() {
    mac="$1"; ip="$2"; action="$3"; throttle="$4"
    rate=$(quota_action_rate "$action" "$throttle") || return 1
    [ -n "$rate" ] || return 1
    prev=$(quota_down_rate_for_ip "$ip")
    timer=$(quota_timer_for_ip "$ip" 2>/dev/null || true)
    if [ -n "$timer" ]; then
        base=${timer%%|*}
        [ -n "$base" ] || base=none
    else
        base=$prev
    fi
    qos apply-device "$ip" "$rate" >/dev/null 2>&1 || {
        quota_log "ERROR: quota action failed for mac=$mac ip=$ip rate=${rate}kbit/s"
        return 1
    }
    quota_log "quota exceeded: mac=$mac ip=$ip down action=$action rate=${rate}kbit/s previous=${prev}kbit/s"
    printf '%s|%s\n' "$prev" "$base"
    return 0
}

# Rewrite the recorded download policy for IP to RATE (or drop the record
# when RATE is `none`), and the binding with it. Used only when a restore
# could neither apply the rate nor remove the limit: fixing the record
# lets reconcile() repair the live class to the base rate on the next
# cycle, so the device is never left throttled by an expired quota with
# no path back.
quota_fix_recorded_rate() {
    ip="$1"; rate="$2"
    if [ -f "$DEVICE_FILE" ]; then
        temp="${DEVICE_FILE}.new.$$"
        if [ "$rate" = "none" ]; then
            "$SCGKEG_AWK" -F'|' -v ip="$ip" '$1 != ip' "$DEVICE_FILE" > "$temp" 2>/dev/null || return 1
        else
            "$SCGKEG_AWK" -F'|' -v OFS='|' -v ip="$ip" -v r="$rate" '$1 == ip { $2 = r } { print }' "$DEVICE_FILE" > "$temp" 2>/dev/null || return 1
        fi
        "$SCGKEG_CHMOD" 0600 "$temp" 2>/dev/null || true
        "$SCGKEG_MV" -f "$temp" "$DEVICE_FILE" 2>/dev/null || return 1
    fi
    if [ -f "$BIND_FILE" ]; then
        temp="${BIND_FILE}.new.$$"
        if [ "$rate" = "none" ]; then
            "$SCGKEG_AWK" -F'|' -v ip="$ip" '!($1 == "down" && $4 == ip)' "$BIND_FILE" > "$temp" 2>/dev/null || return 1
        else
            "$SCGKEG_AWK" -F'|' -v OFS='|' -v ip="$ip" -v r="$rate" '$1 == "down" && $4 == ip { $3 = r } { print }' "$BIND_FILE" > "$temp" 2>/dev/null || return 1
        fi
        "$SCGKEG_MV" -f "$temp" "$BIND_FILE" 2>/dev/null || return 1
        [ -s "$BIND_FILE" ] || "$SCGKEG_RM" -f "$BIND_FILE" 2>/dev/null
    fi
    return 0
}

# Lift a download quota action for MAC on IP: back to the timer rate when
# a timer is still running, else to the recorded base (or remove the limit
# when there was none). A failed restore removes the device limit instead
# of leaving it throttled by an expired quota; if even that fails, the
# recorded policy is fixed to the base so reconcile() repairs it.
# $1=mac $2=ip $3=previous $4=base
quota_restore_down() {
    mac="$1"; ip="$2"; prev="$3"; base="$4"
    timer=$(quota_timer_for_ip "$ip" 2>/dev/null || true)
    rate=""; why=""
    if [ -n "$timer" ]; then
        timer_rest=${timer#*|}; timer_rate=${timer_rest%%|*}
        # A timer row written before the rate field existed: the live rate
        # when the quota fired was the timer rate.
        rate=${timer_rate:-$prev}
        why="timed limit still running"
    elif [ "$base" != "none" ]; then
        rate=$base; why="quota period ended"
    fi
    if [ -n "$rate" ] && [ "$rate" != "none" ]; then
        if qos apply-device "$ip" "$rate" >/dev/null 2>&1; then
            quota_log "quota restored: mac=$mac ip=$ip rate=${rate}kbit/s ($why)"
            return 0
        fi
        quota_log "WARNING: quota restore for mac=$mac ip=$ip could not restore ${rate}kbit/s; removing the device limit"
    else
        quota_log "quota restored: mac=$mac ip=$ip limit removed (no limit before the quota action)"
    fi
    if qos remove-device "$ip" >/dev/null 2>&1; then
        return 0
    fi
    quota_log "ERROR: quota restore for mac=$mac ip=$ip failed and the device limit could not be removed; fixing the recorded policy so reconcile repairs it"
    quota_fix_recorded_rate "$ip" "$base" || true
    return 1
}

# The device is away, so there is no live class to restore: make the
# recorded policy (the binding) carry the base rate, so the limit follows
# the device back at the base when it returns instead of at the expired
# action rate. $1=mac $2=base (rate or `none`).
quota_park_restore() {
    mac="$1"; base="$2"
    [ -f "$BIND_FILE" ] || return 0
    temp="${BIND_FILE}.new.$$"
    if [ "$base" = "none" ]; then
        "$SCGKEG_AWK" -F'|' -v m="$mac" '!($1 == "down" && tolower($2) == m)' "$BIND_FILE" > "$temp" 2>/dev/null || return 1
    else
        "$SCGKEG_AWK" -F'|' -v OFS='|' -v m="$mac" -v r="$base" '$1 == "down" && tolower($2) == m { $3 = r; $4 = "-" } { print }' "$BIND_FILE" > "$temp" 2>/dev/null || return 1
    fi
    "$SCGKEG_MV" -f "$temp" "$BIND_FILE" 2>/dev/null || return 1
    [ -s "$BIND_FILE" ] || "$SCGKEG_RM" -f "$BIND_FILE" 2>/dev/null
    quota_log "quota restored: mac=$mac device away, parked at ${base}kbit/s for when it returns"
    return 0
}

# Install the counting objects for a device with a quota but no limit, so
# its traffic is counted: a download class (and an upload police filter
# when the quota has an upload allowance) at the unlimited ceiling.
# Best-effort and silent: the tick retries every cycle until it succeeds,
# and doctor.sh warns about a quota with no counters. Sets the counting
# flags in the state row through the caller's variables.
quota_ensure_counting() {
    mac="$1"; ip="$2"; down_bytes="$3"; up_bytes="$4"
    if [ "$down_bytes" != "0" ] && [ -n "$down_bytes" ]; then
        if [ "$(quota_down_rate_for_ip "$ip")" = "none" ]; then
            if qos apply-device "$ip" "$SCGKEG_UNLIMITED_KBPS" >/dev/null 2>&1; then
                counting_down=1
            fi
        fi
    fi
    if [ "$up_bytes" != "0" ] && [ -n "$up_bytes" ]; then
        if [ "$(quota_up_rate_for_ip "$ip")" = "none" ]; then
            if qos apply-device-up "$ip" "$SCGKEG_UNLIMITED_KBPS" >/dev/null 2>&1; then
                counting_up=1
            fi
        fi
    fi
    return 0
}

# --- Evaluation ---------------------------------------------------------------
# Evaluate one quota. The caller holds the state lock. State fields are
# shell variables here (down_active, previous_down, base_down, warn*,
# granted_*, counting_*, last_period) and are written back at the end.
evaluate_mac() {
    mac="$1"
    conf=$(quota_conf_row "$mac") || return 1
    IFS='|' read -r _c_mac period down_bytes up_bytes action throttle_kbps cycle_day <<CONF_EOF
$conf
CONF_EOF
    case "$period" in daily|weekly|monthly) : ;; *) quota_log "WARNING: skipping quota for $mac: unknown period ${period:-<empty>}"; return 1 ;; esac
    scgkeg_valid_uint "$down_bytes" || down_bytes=0
    scgkeg_valid_uint "$up_bytes" || up_bytes=0
    case "$action" in throttle|soft-block) : ;; *) quota_log "WARNING: skipping quota for $mac: unknown action ${action:-<empty>}"; return 1 ;; esac
    scgkeg_valid_uint "$throttle_kbps" || throttle_kbps=0
    scgkeg_valid_uint "$cycle_day" || cycle_day=1

    # Load the state, or start a fresh cycle.
    down_active=0; up_active=0; previous_down=none; base_down=none
    warn80_down=0; warn90_down=0; warn80_up=0; warn90_up=0; warn100_up=0
    granted_down=0; granted_up=0; counting_down=0; counting_up=0; last_period=""
    state=$(quota_state_row "$mac" 2>/dev/null || true)
    if [ -n "$state" ]; then
        IFS='|' read -r _s_mac down_active up_active previous_down base_down warn80_down warn90_down warn80_up warn90_up warn100_up granted_down granted_up counting_down counting_up last_period <<STATE_EOF
$state
STATE_EOF
    fi
    scgkeg_valid_uint "$down_active" || down_active=0
    scgkeg_valid_uint "$up_active" || up_active=0
    scgkeg_valid_uint "$granted_down" || granted_down=0
    scgkeg_valid_uint "$granted_up" || granted_up=0
    scgkeg_valid_uint "$counting_down" || counting_down=0
    scgkeg_valid_uint "$counting_up" || counting_up=0
    [ -n "$previous_down" ] || previous_down=none
    [ -n "$base_down" ] || base_down=none

    today=$(quota_today)
    [ "$today" = "unknown" ] && return 1
    start=$(quota_period_start "$period" "$cycle_day" "$today") || return 1

    # --- Period rollover -------------------------------------------------
    # The reset is a property of the window: yesterday's rows simply fall
    # out of it. What needs doing is restoring an active action, clearing
    # the per-cycle markers and grants, and saying whether the tick caught
    # the boundary on time or after the phone slept through it. The restore
    # itself happens below, in the action step: in the new period usage
    # starts at 0, so an active action is stale and is restored there.
    if [ -n "$last_period" ] && [ "$last_period" != "$start" ]; then
        warn80_down=0; warn90_down=0; warn80_up=0; warn90_up=0; warn100_up=0
        granted_down=0; granted_up=0
        interval=$(quota_supervisor_interval)
        elapsed=$(quota_seconds_since_midnight)
        start_num=$(quota_ymd_days "$start" 2>/dev/null || printf 0)
        today_num=$(quota_ymd_days "$today" 2>/dev/null || printf 0)
        days_late=$((today_num - start_num))
        if [ "$days_late" -eq 0 ] && [ "$elapsed" -le "$interval" ] 2>/dev/null; then
            quota_log "quota reset: mac=$mac period=$period (on time)"
        elif [ "$days_late" -eq 0 ]; then
            quota_log "quota reset: mac=$mac period=$period (catch-up, ${elapsed}s after midnight)"
        else
            quota_log "quota reset: mac=$mac period=$period (catch-up, period started $start)"
        fi
    fi
    last_period=$start

    # --- Usage ------------------------------------------------------------
    usage=$(quota_usage_bytes "$mac" "$start" "$today")
    down_used=${usage%%|*}; up_used=${usage#*|}
    eff_down=$((down_bytes + granted_down))
    eff_up=$((up_bytes + granted_up))
    pct_down=$(quota_pct "$down_used" "$eff_down")
    pct_up=$(quota_pct "$up_used" "$eff_up")

    # --- Warnings, once per cycle per threshold per direction -------------
    # A warning fires when the threshold is crossed and clears when usage
    # drops back below it (a grant), so a re-cross warns again.
    if [ "$down_bytes" != "0" ]; then
        if [ "$pct_down" -ge 80 ] 2>/dev/null; then
            [ "$warn80_down" != "1" ] && quota_log "quota warning: mac=$mac down 80% (used $down_used of $eff_down bytes)"
            warn80_down=1
        else
            warn80_down=0
        fi
        if [ "$pct_down" -ge 90 ] 2>/dev/null; then
            [ "$warn90_down" != "1" ] && quota_log "quota warning: mac=$mac down 90% (used $down_used of $eff_down bytes)"
            warn90_down=1
        else
            warn90_down=0
        fi
    fi
    if [ "$up_bytes" != "0" ]; then
        if [ "$pct_up" -ge 80 ] 2>/dev/null; then
            [ "$warn80_up" != "1" ] && quota_log "quota warning: mac=$mac up 80% (used $up_used of $eff_up bytes, policed traffic only)"
            warn80_up=1
        else
            warn80_up=0
        fi
        if [ "$pct_up" -ge 90 ] 2>/dev/null; then
            [ "$warn90_up" != "1" ] && quota_log "quota warning: mac=$mac up 90% (used $up_used of $eff_up bytes, policed traffic only)"
            warn90_up=1
        else
            warn90_up=0
        fi
        # Upload has no action: at 100% the warning is the whole response,
        # once per cycle, labelled as the lower bound it is.
        if [ "$pct_up" -ge 100 ] 2>/dev/null; then
            [ "$warn100_up" != "1" ] && quota_log "quota warning: mac=$mac up 100% (used $up_used of $eff_up bytes, policed traffic only — no action until the upload offload fix)"
            warn100_up=1
        else
            warn100_up=0
        fi
    fi

    # --- Download action ---------------------------------------------------
    ip=$(quota_ip_for_mac "$mac" 2>/dev/null || true)
    action_rate=$(quota_action_rate "$action" "$throttle_kbps")
    if [ "$down_active" = "1" ]; then
        if [ "$pct_down" -lt 100 ] 2>/dev/null || [ "$down_bytes" = "0" ]; then
            # The period rolled over, or a grant dropped usage below the
            # allowance: the action is stale and is restored.
            if [ -n "$ip" ]; then
                quota_restore_down "$mac" "$ip" "$previous_down" "$base_down" || true
            else
                quota_park_restore "$mac" "$base_down" || true
            fi
            down_active=0; previous_down=none; base_down=none
        elif [ -n "$ip" ]; then
            # Still over the allowance: re-assert when the live class no
            # longer carries the action rate — unless a running timer owns
            # the rate this cycle (its expiry restores the quota rate).
            timer=$(quota_timer_for_ip "$ip" 2>/dev/null || true)
            if [ -z "$timer" ]; then
                recorded=$(quota_down_rate_for_ip "$ip")
                if [ "$recorded" != "$action_rate" ]; then
                    if qos apply-device "$ip" "$action_rate" >/dev/null 2>&1; then
                        quota_log "quota action re-asserted: mac=$mac ip=$ip rate=${action_rate}kbit/s (was ${recorded}kbit/s)"
                    else
                        quota_log "WARNING: quota action for mac=$mac ip=$ip could not be re-asserted at ${action_rate}kbit/s"
                    fi
                fi
            fi
        fi
    elif [ "$down_bytes" != "0" ] && [ "$pct_down" -ge 100 ] 2>/dev/null && [ -n "$ip" ] && [ -n "$action_rate" ]; then
        fired=$(quota_fire_down "$mac" "$ip" "$action" "$throttle_kbps" 2>/dev/null || true)
        if [ -n "$fired" ]; then
            previous_down=${fired%%|*}; base_down=${fired#*|}
            down_active=1
        fi
    fi

    # --- Counting objects ---------------------------------------------------
    # A quota on a device with no limit needs a class to count through.
    # Best-effort here; a failure is silent in the tick (the next cycle
    # retries) and visible in doctor.sh.
    if [ -n "$ip" ]; then
        quota_ensure_counting "$mac" "$ip" "$down_bytes" "$up_bytes"
    fi

    quota_state_write "$mac" "$down_active" "$up_active" "$previous_down" "$base_down" \
        "$warn80_down" "$warn90_down" "$warn80_up" "$warn90_up" "$warn100_up" \
        "$granted_down" "$granted_up" "$counting_down" "$counting_up" "$last_period" || return 1
    return 0
}

# --- Commands -----------------------------------------------------------------

quota_set() {
    mac=$(quota_norm_mac "${1:-}")
    period="${2:-}"
    down_bytes="${3:-}"
    up_bytes="${4:-}"
    action="${5:-}"
    throttle_kbps="${6:-0}"
    cycle_day="${7:-1}"
    scgkeg_valid_mac "$mac" || { printf 'quotas.sh: invalid MAC address: %s\n' "${1:-<empty>}" >&2; return 2; }
    case "$period" in daily|weekly|monthly) : ;; *) printf 'quotas.sh: period must be daily, weekly or monthly: %s\n' "$period" >&2; return 2 ;; esac
    scgkeg_valid_uint "$down_bytes" || { printf 'quotas.sh: download allowance must be a byte count (0 = unlimited): %s\n' "$down_bytes" >&2; return 2; }
    scgkeg_valid_uint "$up_bytes" || { printf 'quotas.sh: upload allowance must be a byte count (0 = unlimited): %s\n' "$up_bytes" >&2; return 2; }
    case "$action" in
        throttle)
            throttle_kbps=$(scgkeg_rate_kbps "$throttle_kbps" 2>/dev/null) || { printf 'quotas.sh: throttle rate is required for action throttle: %s\n' "${6:-<empty>}" >&2; return 2; }
            ;;
        soft-block) throttle_kbps=0 ;;
        block)
            printf 'quotas.sh: action block has no primitive in this engine (no drop/zero-rate path); use throttle or soft-block\n' >&2
            return 2
            ;;
        *) printf 'quotas.sh: action must be throttle or soft-block: %s\n' "$action" >&2; return 2 ;;
    esac
    case "$cycle_day" in
        ''|*[!0-9]*) printf 'quotas.sh: cycle start day must be 1-31: %s\n' "$cycle_day" >&2; return 2 ;;
    esac
    [ "$cycle_day" -ge 1 ] 2>/dev/null && [ "$cycle_day" -le 31 ] 2>/dev/null || { printf 'quotas.sh: cycle start day must be 1-31: %s\n' "$cycle_day" >&2; return 2; }
    if [ "$action" = "throttle" ]; then
        global_rate=$(scgkeg_get_config "$SCGKEG_DATA_DIR/global.conf" LIMIT_KPS 2>/dev/null || true)
        if scgkeg_valid_uint "$global_rate" && [ "$throttle_kbps" -gt "$global_rate" ] 2>/dev/null; then
            printf 'quotas.sh: warning: throttle %skbit/s is above the global limit %skbit/s; the global ceiling wins\n' "$throttle_kbps" "$global_rate" >&2
        fi
    fi
    quota_conf_write "$mac" "$period" "$down_bytes" "$up_bytes" "$action" "$throttle_kbps" "$cycle_day" || return 1
    # Counting objects now, so the first sample after the set already
    # counts; the tick installs them later if the device is away now.
    ip=$(quota_ip_for_mac "$mac" 2>/dev/null || true)
    if [ -n "$ip" ]; then
        counting_down=0; counting_up=0
        quota_ensure_counting "$mac" "$ip" "$down_bytes" "$up_bytes"
        if [ "$counting_down" = "1" ] || [ "$counting_up" = "1" ]; then
            # Keep the flags the tick would have set: the state row is
            # (re)written by the evaluation below, which re-reads them.
            state=$(quota_state_row "$mac" 2>/dev/null || true)
            if [ -n "$state" ]; then
                IFS='|' read -r _sm _sda _sua _spd _sbd _sw80d _sw90d _sw80u _sw90u _sw100u _sgd _sgu _scd _scu _slp <<SET_STATE_EOF
$state
SET_STATE_EOF
                [ "$counting_down" = "1" ] && _scd=1
                [ "$counting_up" = "1" ] && _scu=1
                quota_state_write "$mac" "${_sda:-0}" "${_sua:-0}" "${_spd:-none}" "${_sbd:-none}" "${_sw80d:-0}" "${_sw90d:-0}" "${_sw80u:-0}" "${_sw90u:-0}" "${_sw100u:-0}" "${_sgd:-0}" "${_sgu:-0}" "${_scd:-0}" "${_scu:-0}" "${_slp:-}" || true
            else
                quota_state_write "$mac" 0 0 none none 0 0 0 0 0 0 0 "$counting_down" "$counting_up" "" || true
            fi
        fi
    fi
    # A quota set below current usage fires at once, not a tick later.
    evaluate_mac "$mac" || true
    printf 'Quota set for %s: %s, down %s bytes, up %s bytes, action %s\n' "$mac" "$period" "$down_bytes" "$up_bytes" "$action"
    if [ "$up_bytes" != "0" ]; then
        printf 'Note: upload usage counts policed traffic only (lower bound); no upload action until the upload offload fix.\n'
    fi
    return 0
}

quota_get() {
    mac=$(quota_norm_mac "${1:-}")
    scgkeg_valid_mac "$mac" || { printf 'quotas.sh: invalid MAC address: %s\n' "${1:-<empty>}" >&2; return 2; }
    conf=$(quota_conf_row "$mac") || { printf 'quotas.sh: no quota for %s\n' "$mac" >&2; return 1; }
    printf '%s\n' "$conf"
    state=$(quota_state_row "$mac" 2>/dev/null || true)
    if [ -n "$state" ]; then
        printf 'state|%s\n' "${state#*|}"
    fi
    return 0
}

quota_list() {
    [ -f "$QUOTAS_CONF" ] && "$SCGKEG_CAT" "$QUOTAS_CONF" 2>/dev/null || true
    return 0
}

quota_usage() {
    mac=$(quota_norm_mac "${1:-}")
    scgkeg_valid_mac "$mac" || { printf 'quotas.sh: invalid MAC address: %s\n' "${1:-<empty>}" >&2; return 2; }
    conf=$(quota_conf_row "$mac") || { printf 'quotas.sh: no quota for %s\n' "$mac" >&2; return 1; }
    IFS='|' read -r _u_mac period down_bytes up_bytes action throttle_kbps cycle_day <<USAGE_CONF_EOF
$conf
USAGE_CONF_EOF
    today=$(quota_today)
    start=$(quota_period_start "$period" "${cycle_day:-1}" "$today") || return 1
    usage=$(quota_usage_bytes "$mac" "$start" "$today")
    down_used=${usage%%|*}; up_used=${usage#*|}
    granted_down=0; granted_up=0; down_active=0
    state=$(quota_state_row "$mac" 2>/dev/null || true)
    if [ -n "$state" ]; then
        IFS='|' read -r _u_s down_active _u_ua _u_pd _u_bd _u_w80d _u_w90d _u_w80u _u_w90u _u_w100u granted_down granted_up _u_cd _u_cu _u_lp <<USAGE_STATE_EOF
$state
USAGE_STATE_EOF
    fi
    scgkeg_valid_uint "$granted_down" || granted_down=0
    scgkeg_valid_uint "$granted_up" || granted_up=0
    eff_down=$((down_bytes + granted_down))
    eff_up=$((up_bytes + granted_up))
    printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' "$mac" "$period" "$down_used" "$eff_down" "$(quota_pct "$down_used" "$eff_down")" \
        "$up_used" "$eff_up" "$(quota_pct "$up_used" "$eff_up")" "${down_active:-0}" "$action"
    return 0
}

quota_status() {
    mac="${1:-}"
    if [ -n "$mac" ]; then
        mac=$(quota_norm_mac "$mac")
        scgkeg_valid_mac "$mac" || { printf 'quotas.sh: invalid MAC address: %s\n' "${1:-<empty>}" >&2; return 2; }
        quota_conf_row "$mac" >/dev/null 2>&1 || { printf 'No quota for %s\n' "$mac"; return 0; }
    fi
    [ -f "$QUOTAS_CONF" ] || { printf 'No quotas configured.\n'; return 0; }
    while IFS='|' read -r smac period down_bytes up_bytes action throttle_kbps cycle_day; do
        [ -n "$smac" ] || continue
        [ -n "$mac" ] && [ "$smac" != "$mac" ] && continue
        usage=$(quota_usage "$smac" 2>/dev/null || true)
        if [ -n "$usage" ]; then
            IFS='|' read -r _st_mac _st_period down_used eff_down pct_down up_used eff_up pct_up down_active _st_action <<STATUS_EOF
$usage
STATUS_EOF
        else
            down_used=0; eff_down=$down_bytes; pct_down=0; up_used=0; eff_up=$up_bytes; pct_up=0; down_active=0
        fi
        printf '%s (%s): down %s/%s bytes (%s%%), up %s/%s bytes (%s%%, policed traffic only)' \
            "$smac" "$period" "$down_used" "$eff_down" "$pct_down" "$up_used" "$eff_up" "$pct_up"
        if [ "$down_active" = "1" ]; then
            printf ', action active: %s' "$action"
        else
            printf ', action on exceed: %s' "$action"
        fi
        printf '\n'
    done < "$QUOTAS_CONF"
    printf 'Upload usage counts policed traffic only (lower bound); no upload action until the upload offload fix. Quotas are IPv4-only.\n'
    return 0
}

quota_grant() {
    mac=$(quota_norm_mac "${1:-}")
    add_down="${2:-}"
    add_up="${3:-}"
    scgkeg_valid_mac "$mac" || { printf 'quotas.sh: invalid MAC address: %s\n' "${1:-<empty>}" >&2; return 2; }
    scgkeg_valid_uint "$add_down" || { printf 'quotas.sh: grant must be a byte count: %s\n' "$add_down" >&2; return 2; }
    scgkeg_valid_uint "$add_up" || { printf 'quotas.sh: grant must be a byte count: %s\n' "$add_up" >&2; return 2; }
    quota_conf_row "$mac" >/dev/null 2>&1 || { printf 'quotas.sh: no quota for %s\n' "$mac" >&2; return 1; }
    # Evaluate first: a period rollover clears a grant from the previous
    # cycle before this one is added, and a stale action is restored.
    evaluate_mac "$mac" || true
    state=$(quota_state_row "$mac" 2>/dev/null || true)
    if [ -n "$state" ]; then
        IFS='|' read -r _g_mac down_active up_active previous_down base_down warn80_down warn90_down warn80_up warn90_up warn100_up granted_down granted_up counting_down counting_up last_period <<GRANT_STATE_EOF
$state
GRANT_STATE_EOF
    else
        down_active=0; up_active=0; previous_down=none; base_down=none
        warn80_down=0; warn90_down=0; warn80_up=0; warn90_up=0; warn100_up=0
        granted_down=0; granted_up=0; counting_down=0; counting_up=0; last_period=""
    fi
    scgkeg_valid_uint "$granted_down" || granted_down=0
    scgkeg_valid_uint "$granted_up" || granted_up=0
    granted_down=$((granted_down + add_down))
    granted_up=$((granted_up + add_up))
    quota_state_write "$mac" "${down_active:-0}" "${up_active:-0}" "${previous_down:-none}" "${base_down:-none}" \
        "${warn80_down:-0}" "${warn90_down:-0}" "${warn80_up:-0}" "${warn90_up:-0}" "${warn100_up:-0}" \
        "$granted_down" "$granted_up" "${counting_down:-0}" "${counting_up:-0}" "${last_period:-}" || return 1
    quota_log "quota grant: mac=$mac +${add_down} down bytes, +${add_up} up bytes (this cycle only)"
    # Re-evaluate at once: a grant that drops usage below 100% lifts an
    # active action immediately, not a tick later.
    evaluate_mac "$mac" || true
    printf 'Granted %s down bytes and %s up bytes to %s for this cycle.\n' "$add_down" "$add_up" "$mac"
    return 0
}

quota_clear() {
    mac=$(quota_norm_mac "${1:-}")
    scgkeg_valid_mac "$mac" || { printf 'quotas.sh: invalid MAC address: %s\n' "${1:-<empty>}" >&2; return 2; }
    has_conf=0; has_state=0
    quota_conf_row "$mac" >/dev/null 2>&1 && has_conf=1
    state=$(quota_state_row "$mac" 2>/dev/null || true)
    [ -n "$state" ] && has_state=1
    if [ "$has_conf" = "0" ] && [ "$has_state" = "0" ]; then
        printf 'quotas.sh: no quota for %s\n' "$mac" >&2
        return 1
    fi
    if [ -n "$state" ]; then
        IFS='|' read -r _cl_mac down_active _cl_ua previous_down base_down _cl_w80d _cl_w90d _cl_w80u _cl_w90u _cl_w100u _cl_gd _cl_gu counting_down counting_up _cl_lp <<CLEAR_STATE_EOF
$state
CLEAR_STATE_EOF
    else
        down_active=0; previous_down=none; base_down=none; counting_down=0; counting_up=0
    fi
    ip=$(quota_ip_for_mac "$mac" 2>/dev/null || true)
    restored=0
    if [ "${down_active:-0}" = "1" ]; then
        if [ -n "$ip" ]; then
            quota_restore_down "$mac" "$ip" "${previous_down:-none}" "${base_down:-none}" && restored=1 || restored=0
        else
            quota_park_restore "$mac" "${base_down:-none}" && restored=1 || restored=0
        fi
    else
        restored=1
    fi
    [ "$has_conf" = "1" ] && quota_conf_drop "$mac"
    if [ "$restored" = "1" ]; then
        quota_state_drop "$mac" || true
    else
        # The action could not be lifted: keep the state row so the next
        # tick retries the restore instead of forgetting a live throttle.
        printf 'quotas.sh: warning: the quota action for %s could not be lifted; the state is kept for the next tick\n' "$mac" >&2
    fi
    # Counting objects installed by quotas.sh go away when no other policy
    # needs them: the recorded rate is the unlimited ceiling and no timer
    # is running for the address.
    if [ -n "$ip" ]; then
        if [ "${counting_down:-0}" = "1" ]; then
            recorded=$(quota_down_rate_for_ip "$ip")
            timer=$(quota_timer_for_ip "$ip" 2>/dev/null || true)
            if [ "$recorded" = "$SCGKEG_UNLIMITED_KBPS" ] && [ -z "$timer" ]; then
                qos remove-device "$ip" >/dev/null 2>&1 && quota_log "quota cleared: counting class removed for mac=$mac ip=$ip" || true
            fi
        fi
        if [ "${counting_up:-0}" = "1" ]; then
            recorded_up=$(quota_up_rate_for_ip "$ip")
            if [ "$recorded_up" = "$SCGKEG_UNLIMITED_KBPS" ]; then
                qos remove-device-up "$ip" >/dev/null 2>&1 && quota_log "quota cleared: counting upload filter removed for mac=$mac ip=$ip" || true
            fi
        fi
    fi
    printf 'Quota cleared for %s\n' "$mac"
    [ "$restored" = "1" ] || return 1
    return 0
}

# A state row whose quota is gone (deleted by hand, or a crash between the
# conf and state writes): restore any active action, then drop the row.
# The restore is best-effort — the quota is gone either way.
quota_drop_orphan() {
    mac="$1"
    state=$(quota_state_row "$mac" 2>/dev/null || true)
    [ -n "$state" ] || return 0
    IFS='|' read -r _o_mac down_active _o_ua previous_down base_down _o_w80d _o_w90d _o_w80u _o_w90u _o_w100u _o_gd _o_gu _o_cd _o_cu _o_lp <<ORPHAN_EOF
$state
ORPHAN_EOF
    if [ "${down_active:-0}" = "1" ]; then
        ip=$(quota_ip_for_mac "$mac" 2>/dev/null || true)
        if [ -n "$ip" ]; then
            quota_restore_down "$mac" "$ip" "${previous_down:-none}" "${base_down:-none}" || true
        else
            quota_park_restore "$mac" "${base_down:-none}" || true
        fi
    fi
    quota_state_drop "$mac" || true
    return 0
}

quota_tick() {
    # Orphan state rows first: their restore must not be confused with a
    # live quota's evaluation.
    if [ -f "$QUOTAS_STATE" ]; then
        orphans=$("$SCGKEG_CAT" "$QUOTAS_STATE" 2>/dev/null || true)
        printf '%s\n' "$orphans" | while IFS='|' read -r omac _orest; do
            [ -n "$omac" ] || continue
            quota_conf_row "$omac" >/dev/null 2>&1 && continue
            quota_drop_orphan "$omac" || true
        done
    fi
    [ -f "$QUOTAS_CONF" ] || return 0
    # shellcheck disable=SC2034 # fields are positional; evaluate re-reads the row
    while IFS='|' read -r mac period down up action throttle cycle; do
        [ -n "$mac" ] || continue
        scgkeg_valid_mac "$mac" || { quota_log "WARNING: skipping malformed quota row for ${mac:-<empty>}"; continue; }
        evaluate_mac "$mac" || true
    done < "$QUOTAS_CONF"
    return 0
}

# --- Read helpers for timers.sh ----------------------------------------------
# timers.sh calls these (read-only, no lock) to learn what a quota action
# in force means for its own restore. Both print nothing and return 1
# when no quota action is active for the MAC and direction.

quota_active_rate() {
    mac=$(quota_norm_mac "${1:-}"); dir="${2:-}"
    [ "$dir" = "down" ] || return 1
    state=$(quota_state_row "$mac" 2>/dev/null || true)
    [ -n "$state" ] || return 1
    IFS='|' read -r _a_mac down_active _a_ua _a_pd _a_bd _a_w80d _a_w90d _a_w80u _a_w90u _a_w100u _a_gd _a_gu _a_cd _a_cu _a_lp <<ACTIVE_EOF
$state
ACTIVE_EOF
    [ "${down_active:-0}" = "1" ] || return 1
    conf=$(quota_conf_row "$mac") || return 1
    IFS='|' read -r _a_cmac _a_period _a_down _a_up action throttle_kbps _a_cycle <<ACTIVE_CONF_EOF
$conf
ACTIVE_CONF_EOF
    quota_action_rate "$action" "$throttle_kbps"
}

quota_base_rate() {
    mac=$(quota_norm_mac "${1:-}"); dir="${2:-}"
    [ "$dir" = "down" ] || return 1
    state=$(quota_state_row "$mac" 2>/dev/null || true)
    [ -n "$state" ] || return 1
    IFS='|' read -r _b_mac down_active _b_ua _b_pd base_down _b_w80d _b_w90d _b_w80u _b_w90u _b_w100u _b_gd _b_gu _b_cd _b_cu _b_lp <<BASE_EOF
$state
BASE_EOF
    [ "${down_active:-0}" = "1" ] || return 1
    [ -n "$base_down" ] && [ "$base_down" != "none" ] && printf '%s\n' "$base_down" || printf 'none\n'
    return 0
}

# --- Dispatch ------------------------------------------------------------------
case "${1:-status}" in
    set|grant|clear|tick|evaluate)
        # Mutating commands take the shared state lock first, exactly like
        # timers.sh. A qos() child inherits SCGKEG_LOCK_HELD=1, so its own
        # lock take is a no-op and this cannot deadlock with it.
        if ! scgkeg_lock_take; then
            printf 'quotas.sh: another SCGKEG operation is holding the state lock\n' >&2
            exit 1
        fi
        trap 'scgkeg_lock_release' EXIT INT TERM HUP
        ;;
esac

case "${1:-status}" in
    set) quota_set "${2:-}" "${3:-}" "${4:-}" "${5:-}" "${6:-}" "${7:-}" "${8:-}" && scgkeg_audit quotas.set "${2:-} ${3:-} ${4:-} ${5:-} ${6:-}" ;;
    get) quota_get "${2:-}" ;;
    list) quota_list ;;
    usage) quota_usage "${2:-}" ;;
    status) quota_status "${2:-}" ;;
    grant) quota_grant "${2:-}" "${3:-}" "${4:-}" && scgkeg_audit quotas.grant "${2:-} ${3:-} ${4:-}" ;;
    clear) quota_clear "${2:-}" && scgkeg_audit quotas.clear "${2:-}" ;;
    tick) quota_tick ;;
    evaluate) evaluate_mac "${2:-}" ;;
    active-rate) quota_active_rate "${2:-}" "${3:-}" ;;
    base-rate) quota_base_rate "${2:-}" "${3:-}" ;;
    *)
        printf 'Usage: %s {set MAC PERIOD DOWN UP ACTION [THROTTLE_KBPS] [CYCLE_START_DAY]|get MAC|list|usage MAC|status [MAC]|grant MAC DOWN UP|clear MAC|tick|evaluate MAC|active-rate MAC DIRECTION|base-rate MAC DIRECTION}\n' "$0" >&2
        exit 2
        ;;
esac
