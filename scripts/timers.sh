#!/system/bin/sh
# SCGKEG — timed limits and soft-block
# Author: GEKA (@GEKA_EP)
# Channel: https://t.me/SCGKEG
#
# Commands:
#   global RATE DURATION                 timed global download limit
#   device IP RATE DURATION [ACTION]     timed per-device limit
#   block IP [DURATION]                  soft-block: throttle to 1 kbit/s
#   cancel global|IP                     cancel a timer, keep the current limit
#   list                                 scope|key|remaining_seconds|action|previous
#   tick                                 expire due timers (run by the supervisor)
#
# DURATION: 90s, 15m, 2h, 1d (a bare number means minutes, maximum 30 days).
# ACTION when a device timer ends: restore (put the limit that was in force
# before the timer back, the default) or remove (drop the device limit, so the
# global policy applies again). A global timer always restores what was there
# before it.
#
# The expiry is stored as an absolute time. A restart or reboot never extends
# a timer: whatever has expired by the next tick is expired, and its timed
# limit is never re-applied. If restoring fails the timed limit is removed, so
# the device is never left throttled by an expired timer.
#
# Timer records are scope|key|expires_epoch|action|previous|rate, where rate
# is the rate the timer itself set (empty for rows written before this chunk
# added it). The rate is what a quota restore returns to while the timer is
# still running: the more restrictive of a quota action and a timed limit
# wins, and each restore path consults the other's state — expire_one()
# keeps a quota action in force instead of restoring the timer previous,
# and timed_device() records the quota's base as its previous and applies
# its rate only when it is more restrictive than the quota action. The
# quota state itself is only read here, never written (quotas.sh owns it).

case "$0" in
    */*) MODDIR=${0%/*} ;;
    *) MODDIR=. ;;
esac
case "$MODDIR" in
    */*) ROOTDIR=${MODDIR%/*} ;;
    *) ROOTDIR=. ;;
esac
[ -n "$ROOTDIR" ] || ROOTDIR=.
SCGKEG_ROOT="$ROOTDIR"
export SCGKEG_ROOT

COMMON="$ROOTDIR/scripts/common.sh"
QOS="$ROOTDIR/scripts/qos_engine.sh"
QUOTAS="$ROOTDIR/scripts/quotas.sh"
if [ ! -f "$COMMON" ]; then
    printf 'timers.sh: common.sh is missing\n' >&2
    exit 1
fi
# shellcheck disable=SC1090
. "$COMMON" || exit 1
umask 077
scgkeg_init_state || exit 1

TIMERS=$(scgkeg_timers_file)
POLICY_FILE="$SCGKEG_DATA_DIR/global.conf"
DEVICE_FILE="$SCGKEG_DATA_DIR/qos.devices"
SOFT_BLOCK_KBPS=1

qos() {
    SCGKEG_TIMER_INTERNAL=1 scgkeg_run "$QOS" "$@"
}

# The quota action rate in force for the device at IP, or nothing when no
# quota action is active. quotas.sh owns the quota state; this only reads
# it, through its active-rate helper. A timer and a quota action both
# write the recorded device policy, so neither may restore across the
# other without asking.
quota_action_rate_for_ip() {
    [ -f "$QUOTAS" ] || return 1
    mac=$(scgkeg_mac_for_ip "$1" 2>/dev/null || true)
    [ -n "$mac" ] || return 1
    scgkeg_run "$QUOTAS" active-rate "$mac" down 2>/dev/null
}

# The rate a quota restore returns to for the device at IP (`none` when
# there was no limit before the quota action), or nothing when no quota
# action is active. A timer set while a quota action is in force records
# this as its previous, so its expiry never resurrects a rate the quota
# had already replaced.
quota_base_rate_for_ip() {
    [ -f "$QUOTAS" ] || return 1
    mac=$(scgkeg_mac_for_ip "$1" 2>/dev/null || true)
    [ -n "$mac" ] || return 1
    scgkeg_run "$QUOTAS" base-rate "$mac" down 2>/dev/null
}

# Timer expiry runs in the supervisor, whose children log to service.log —
# a file the diagnostic bundle does not include. Expiry outcomes are also
# written to the data log (scgkeg.log) so a diagnostic bundle can prove
# the restore happened. When both logs are the same file, the line is
# written once.
expire_log() {
    scgkeg_log "$*"
    data_log="${SCGKEG_LOG_DIR:-}/scgkeg.log"
    [ -n "$data_log" ] && [ "${SCGKEG_LOG_FILE:-}" != "$data_log" ] && \
        printf '[%s] %s\n' "$("$SCGKEG_DATE" '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" "$*" >> "$data_log" 2>/dev/null || true
}

existing_previous() {
    # The previous limit of a timer that is still running: the limit that
    # was in force when it was set. A record whose time is already past is
    # stale — the supervisor tick has not consumed it yet, but its timed
    # limit is over, so the limit in force now is the baseline, not the
    # stale record's previous. (On-device: timer 1, 512 for 60s
    # previous=256, expired 09:36:41 without the tick consuming it; a
    # second timer set at 09:37:13 inherited previous=256 although the
    # live limit was 512.) Callers fall back to the current live limit
    # when this returns nothing.
    [ -f "$TIMERS" ] || return 1
    now=$(scgkeg_now)
    scgkeg_valid_uint "$now" || return 1
    "$SCGKEG_AWK" -F'|' -v s="$1" -v k="$2" -v now="$now" '$1 == s && $2 == k && $3 + 0 > now + 0 { print $5; found = 1; exit } END { exit !found }' "$TIMERS" 2>/dev/null
}

current_global() {
    [ -f "$POLICY_FILE" ] || { printf 'none\n'; return 0; }
    mode=$("$SCGKEG_SED" -n 's/^MODE=//p' "$POLICY_FILE" 2>/dev/null | "$SCGKEG_SED" -n '1p')
    kbps=$("$SCGKEG_SED" -n 's/^LIMIT_KPS=//p' "$POLICY_FILE" 2>/dev/null | "$SCGKEG_SED" -n '1p')
    case "$mode" in
        global-*) scgkeg_valid_uint "$kbps" && { printf '%s\n' "$kbps"; return 0; } ;;
    esac
    printf 'none\n'
}

current_device() {
    [ -f "$DEVICE_FILE" ] || { printf 'none\n'; return 0; }
    kbps=$("$SCGKEG_AWK" -F'|' -v ip="$1" '$1 == ip { print $2; exit }' "$DEVICE_FILE" 2>/dev/null)
    if scgkeg_valid_uint "$kbps"; then printf '%s\n' "$kbps"; else printf 'none\n'; fi
}

# The timer file is replaced as a whole; a record for the same scope/key is
# overwritten so a device never carries two timers. The dispatch lock is
# already held when store() runs; the take below is a no-op then, and only
# covers a direct call from a context that did not take the lock. The sixth
# field is the rate the timer sets, so a quota restore can return to it
# while the timer is still running.
store() {
    scope="$1"; key="$2"; expires="$3"; action="$4"; previous="$5"; rate="${6:-}"
    scgkeg_lock_take || return 1
    scgkeg_timer_drop "$scope" "$key" || return 1
    {
        [ -f "$TIMERS" ] && "$SCGKEG_CAT" "$TIMERS"
        printf '%s|%s|%s|%s|%s|%s\n' "$scope" "$key" "$expires" "$action" "$previous" "$rate"
    } > "$TIMERS.new" 2>/dev/null || return 1
    "$SCGKEG_MV" -f "$TIMERS.new" "$TIMERS" || return 1
    "$SCGKEG_CHMOD" 0600 "$TIMERS" 2>/dev/null || true
}

valid_ip() {
    scgkeg_ipv4_hex "$1" >/dev/null 2>&1
}

timed_global() {
    rate="$1"; duration="$2"
    [ -n "$rate" ] && [ -n "$duration" ] || { printf 'Usage: %s global RATE DURATION\n' "$0" >&2; return 2; }
    seconds=$(scgkeg_duration_seconds "$duration") || { scgkeg_error "invalid duration: $duration (use 90s, 15m, 2h, 1d)"; return 2; }
    previous=$(existing_previous global global 2>/dev/null || true)
    [ -n "$previous" ] || previous=$(current_global)
    qos apply-global "$rate" || return 1
    expires=$(( $(scgkeg_now) + seconds ))
    store global global "$expires" restore "$previous" || return 1
    scgkeg_log "timed global limit: rate=$rate for ${seconds}s previous=$previous"
    printf 'Timed global limit %s for %ss (then back to: %s)\n' "$rate" "$seconds" "$previous"
}

timed_device() {
    ip="$1"; rate="$2"; duration="$3"; action="${4:-restore}"
    [ -n "$ip" ] && [ -n "$rate" ] && [ -n "$duration" ] || { printf 'Usage: %s device IP RATE DURATION [restore|remove]\n' "$0" >&2; return 2; }
    valid_ip "$ip" || { scgkeg_error "invalid IPv4 address: $ip"; return 2; }
    case "$action" in restore|remove) : ;; global) action=remove ;; *) scgkeg_error "invalid timer action: $action"; return 2 ;; esac
    seconds=$(scgkeg_duration_seconds "$duration") || { scgkeg_error "invalid duration: $duration (use 90s, 15m, 2h, 1d)"; return 2; }
    rate_kbps=$(scgkeg_rate_kbps "$rate" 2>/dev/null || true)
    # A quota action in force is the more restrictive policy: the timer's
    # previous is the quota's base (what the device returns to when the
    # quota lifts, not the quota action rate), and the timer rate is
    # recorded in the timer row so the quota restore can return to it.
    # The timer rate is applied only when it is more restrictive than the
    # quota action rate; otherwise the timer is recorded and the live rate
    # stays the quota rate until the quota lifts.
    quota_rate=$(quota_action_rate_for_ip "$ip" 2>/dev/null || true)
    if [ -n "$quota_rate" ]; then
        previous=$(quota_base_rate_for_ip "$ip" 2>/dev/null || true)
        [ -n "$previous" ] || previous=$(current_device "$ip")
        if [ -n "$rate_kbps" ] && [ "$rate_kbps" -ge "$quota_rate" ] 2>/dev/null; then
            expires=$(( $(scgkeg_now) + seconds ))
            store device "$ip" "$expires" "$action" "$previous" "$rate_kbps" || return 1
            scgkeg_log "timed device limit: ip=$ip rate=$rate for ${seconds}s action=$action previous=$previous (quota action at ${quota_rate}kbit/s stays in force)"
            printf 'Timed limit %s on %s for %ss (then: %s; quota action at %skbit/s stays in force until the quota lifts)\n' "$rate" "$ip" "$seconds" "$action" "$quota_rate"
            return 0
        fi
        qos apply-device "$ip" "$rate" || return 1
        expires=$(( $(scgkeg_now) + seconds ))
        store device "$ip" "$expires" "$action" "$previous" "${rate_kbps:-}" || return 1
        scgkeg_log "timed device limit: ip=$ip rate=$rate for ${seconds}s action=$action previous=$previous (quota action at ${quota_rate}kbit/s in force; timer is more restrictive)"
        printf 'Timed limit %s on %s for %ss (then: %s)\n' "$rate" "$ip" "$seconds" "$action"
        return 0
    fi
    previous=$(existing_previous device "$ip" 2>/dev/null || true)
    [ -n "$previous" ] || previous=$(current_device "$ip")
    qos apply-device "$ip" "$rate" || return 1
    expires=$(( $(scgkeg_now) + seconds ))
    store device "$ip" "$expires" "$action" "$previous" "${rate_kbps:-}" || return 1
    scgkeg_log "timed device limit: ip=$ip rate=$rate for ${seconds}s action=$action previous=$previous"
    printf 'Timed limit %s on %s for %ss (then: %s)\n' "$rate" "$ip" "$seconds" "$action"
}

block_device() {
    ip="$1"; duration="${2:-}"
    [ -n "$ip" ] || { printf 'Usage: %s block IP [DURATION]\n' "$0" >&2; return 2; }
    valid_ip "$ip" || { scgkeg_error "invalid IPv4 address: $ip"; return 2; }
    if [ -n "$duration" ]; then
        timed_device "$ip" "$SOFT_BLOCK_KBPS" "$duration" restore || return 1
    else
        qos apply-device "$ip" "$SOFT_BLOCK_KBPS" || return 1
        scgkeg_timer_drop device "$ip" || true
    fi
    scgkeg_log "soft-block: ip=$ip duration=${duration:-none}"
    printf 'Soft-blocked %s (about %s kbit/s, still connected)\n' "$ip" "$SOFT_BLOCK_KBPS"
}

cancel_timer() {
    target="$1"
    [ -n "$target" ] || { printf 'Usage: %s cancel global|IP\n' "$0" >&2; return 2; }
    if [ "$target" = "global" ]; then
        scgkeg_timer_drop global global
    else
        scgkeg_timer_drop device "$target"
    fi
    scgkeg_log "timer cancelled: $target"
}

list_timers() {
    [ -f "$TIMERS" ] || return 0
    now=$(scgkeg_now)
    "$SCGKEG_AWK" -F'|' -v now="$now" '{ r = $3 - now; if (r < 0) r = 0; printf "%s|%s|%d|%s|%s\n", $1, $2, r, $4, $5 }' "$TIMERS" 2>/dev/null
}

expire_one() {
    scope="$1"; key="$2"; action="$3"; previous="$4"
    if [ "$scope" = "global" ]; then
        if [ "$previous" != "none" ] && qos apply-global "$previous" >/dev/null 2>&1; then
            expire_log "timer expired: global limit restored to ${previous}kbit/s"; return 0
        fi
        if [ "$previous" = "none" ] && qos clear-global >/dev/null 2>&1; then
            expire_log "timer expired: global limit removed"; return 0
        fi
        expire_log "WARNING: timer expired but the previous global limit could not be restored; removing the timed limit"
        qos clear-global >/dev/null 2>&1 || expire_log "ERROR: timer expired and the timed global limit could not be removed"
        return 1
    fi
    # A quota action in force owns the rate, whatever the timer action:
    # restoring the timer previous would silently lift the quota, and
    # removing the class would drop the quota's class with it. The quota
    # tick re-asserts the rate within one cycle if this apply fails, so a
    # failure here is a warning, not a removal.
    quota_rate=$(quota_action_rate_for_ip "$key" 2>/dev/null || true)
    if [ -n "$quota_rate" ]; then
        if qos apply-device "$key" "$quota_rate" >/dev/null 2>&1; then
            expire_log "timer expired: device $key keeps the quota action rate ${quota_rate}kbit/s"
        else
            expire_log "WARNING: timer expired for $key but the quota action rate ${quota_rate}kbit/s could not be re-applied; the quota tick repairs it within one cycle"
        fi
        return 0
    fi
    if [ "$action" = "restore" ] && [ "$previous" != "none" ]; then
        if qos apply-device "$key" "$previous" >/dev/null 2>&1; then
            expire_log "timer expired: device $key restored to ${previous}kbit/s"; return 0
        fi
        expire_log "WARNING: timer expired but the previous limit of $key could not be restored; removing the timed limit"
    fi
    if qos remove-device "$key" >/dev/null 2>&1; then
        expire_log "timer expired: device limit removed for $key"; return 0
    fi
    expire_log "ERROR: timer expired and the timed limit on $key could not be removed"
    return 1
}

tick() {
    [ -f "$TIMERS" ] || return 0
    now=$(scgkeg_now)
    scgkeg_valid_uint "$now" || return 1
    due=$("$SCGKEG_AWK" -F'|' -v now="$now" '$3 + 0 <= now + 0' "$TIMERS" 2>/dev/null)
    [ -n "$due" ] || return 0
    printf '%s\n' "$due" | while IFS='|' read -r scope key expires action previous _timer_rate; do
        [ -n "$scope" ] || continue
        expire_one "$scope" "$key" "$action" "$previous" || true
        # Drop the record only after the expiry has been handled, by key, so a
        # timer set meanwhile for the same key (newer expiry) is not lost.
        cur=$("$SCGKEG_AWK" -F'|' -v s="$scope" -v k="$key" '$1 == s && $2 == k { print $3; exit }' "$TIMERS" 2>/dev/null)
        [ "$cur" = "$expires" ] && scgkeg_timer_drop "$scope" "$key"
    done
    return 0
}

case "${1:-list}" in
    global|device|block|cancel|tick)
        # Mutating commands take the shared state lock first, exactly like
        # qos_engine.sh. A qos() child inherits SCGKEG_LOCK_HELD=1, so its own
        # lock take is a no-op and this cannot deadlock with it. `list` is
        # read-only and takes no lock.
        if ! scgkeg_lock_take; then
            printf 'timers.sh: another SCGKEG operation is holding the state lock\n' >&2
            exit 1
        fi
        trap 'scgkeg_lock_release' EXIT INT TERM HUP
        ;;
esac

case "${1:-list}" in
    global) timed_global "${2:-}" "${3:-}" ;;
    device) timed_device "${2:-}" "${3:-}" "${4:-}" "${5:-}" ;;
    block) block_device "${2:-}" "${3:-}" ;;
    cancel) cancel_timer "${2:-}" ;;
    list) list_timers ;;
    tick) tick ;;
    *)
        printf 'Usage: %s {global RATE DURATION|device IP RATE DURATION [restore|remove]|block IP [DURATION]|cancel global|IP|list|tick}\n' "$0" >&2
        exit 2
        ;;
esac
