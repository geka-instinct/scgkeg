#!/system/bin/sh
# SCGKEG — hardware tethering offload guard
# Author: GEKA (@GEKA_EP)
# Channel: https://t.me/SCGKEG
#
#   offload.sh status    what the phone does with hotspot traffic
#   offload.sh ensure    turn tethering hardware offload off while a limit exists,
#                        and give the setting back when the last limit is gone
#   offload.sh restart-needed
#                        exit 0 when the kernel log shows IPA offload enabled
#                        after tether_offload_disabled was set to 1
#
# Qualcomm phones can move hotspot traffic into the modem/IPA hardware. Packets
# on that path never meet the kernel qdisc, so a tc limit counts nothing.
# Android has one switch for it: Settings.Global tether_offload_disabled
# ("Disable tethering hardware acceleration" in developer options). This
# script sets it only while SCGKEG has a limit installed, remembers the old
# value, and restores it. Set manage_offload=0 in config/settings.conf to keep
# your own value. The change is picked up by the tethering service; if a limit
# still does not hold, switch the hotspot off and on once.
#
# Honest limit: software cannot confirm that offload is actually off. The
# setting is a request to the tethering service, and the IPA driver can still
# switch the path on when the hotspot starts. So `status` says so in plain
# words ("Confirmed: no"), records when the setting was changed and when the
# hotspot last started, and `restart-needed` only fires when an IPA enable
# line appears in dmesg after the guard was set. The Measure verdict
# (proof.sh) is the only confirmation that a limit holds.
#
# The guard is re-asserted by qos_engine.sh reconcile on every supervisor
# cycle, so a hotspot restart (which switches the IPA path on before any
# limit is applied) is covered within one cycle while limits exist.
# `ensure` logs what the `settings` command actually said — the observed
# value, the put exit status and output, and the read-back — because the
# 2026-12-04 diag showed a bare "could not disable" warning that could not
# say whether the read, the write or the read-back had failed.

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
[ -f "$COMMON" ] || { printf 'offload.sh: common.sh is missing\n' >&2; exit 1; }
# shellcheck disable=SC1090
. "$COMMON" || exit 1
umask 077
scgkeg_init_state || exit 1

SETTINGS_CMD="${SCGKEG_SETTINGS:-/system/bin/settings}"
KEY=tether_offload_disabled
PREV_FILE="$SCGKEG_DATA_DIR/offload.prev"
CHANGED_FILE="$SCGKEG_DATA_DIR/offload.changed"
HOTSPOT_STARTED_FILE="$SCGKEG_RUN_DIR/hotspot_started"
DMESG_CMD="${SCGKEG_DMESG:-dmesg}"

# Epoch -> "YYYY-MM-DD HH:MM:SS UTC" by arithmetic (toybox date has no epoch option on Android).
fmt_epoch() {
    epoch="${1:-}"
    scgkeg_valid_uint "$epoch" || { printf 'unknown\n'; return 0; }
    day=$(scgkeg_epoch_ymd "$epoch" 2>/dev/null || true)
    secs=$((epoch % 86400))
    printf '%s %02d:%02d:%02d UTC\n' "${day:-?}" $((secs / 3600)) $(( (secs % 3600) / 60 )) $((secs % 60))
}

have_settings() { [ -x "$SETTINGS_CMD" ]; }

# Collapse a possibly multi-line command output to one log-safe line.
one_line() {
    printf '%s' "${1:-}" | "$SCGKEG_TR" '\n' ' ' | "$SCGKEG_HEAD" -c 200
}

# Run `settings get` once and remember what it said: the value, the exit
# status and the raw output. On success the command prints only the value;
# on failure the raw output is the error text. The old code discarded stderr
# (2>/dev/null), so a failed read looked exactly like "unset" — and the
# 2026-12-04 diag showed a "could not disable" warning with no way to tell
# whether the get had failed, the put had failed, or the read-back had lied.
# Sets SETTINGS_VALUE / SETTINGS_GET_RC / SETTINGS_GET_RAW in this shell;
# current_value() wraps it for callers that only need the printed value.
settings_get() {
    _settings_raw=$("$SETTINGS_CMD" get global "$KEY" 2>&1)
    SETTINGS_GET_RC=$?
    SETTINGS_GET_RAW=$_settings_raw
    _settings_first=$(printf '%s\n' "$_settings_raw" | "$SCGKEG_SED" -n '1p')
    if [ "$SETTINGS_GET_RC" -ne 0 ]; then
        SETTINGS_VALUE="null"
    else
        case "$_settings_first" in
            ''|null) SETTINGS_VALUE="null" ;;
            *) SETTINGS_VALUE="$_settings_first" ;;
        esac
    fi
}

current_value() {
    settings_get
    printf '%s\n' "$SETTINGS_VALUE"
}

managed() {
    [ "$(scgkeg_get_config "$SCGKEG_CONFIG_DIR/settings.conf" manage_offload 2>/dev/null)" != "0" ]
}

limits_exist() {
    [ -s "$SCGKEG_DATA_DIR/qos.devices" ] && return 0
    [ -s "$SCGKEG_DATA_DIR/qos.devices.up" ] && return 0
    [ -f "$SCGKEG_DATA_DIR/global.up.conf" ] && return 0
    mode=$(scgkeg_get_config "$SCGKEG_DATA_DIR/global.conf" MODE 2>/dev/null)
    case "$mode" in global-*) return 0 ;; esac
    return 1
}

# Kernel log lines from the Qualcomm WLAN driver when the IPA offload path is
# switched on for the access point.
ipa_evidence() {
    "$DMESG_CMD" 2>/dev/null | "$SCGKEG_GREP" -i 'IPA.*offload.*enable=1' | "$SCGKEG_TAIL" -n 1
}

# Seconds-since-boot of the last IPA enable line, e.g. 179.4 from
# "[ 179.4] wlan: ... enable=1". dmesg timestamps are monotonic, so they can
# be compared with each other, but not with wall-clock epochs.
ipa_last_ts() {
    ev=$(ipa_evidence)
    [ -n "$ev" ] || return 1
    printf '%s\n' "$ev" | "$SCGKEG_SED" -n 's/^[^0-9]*\([0-9][0-9.]*\)\].*/\1/p'
}

# True when an IPA offload enable line appeared after the guard was set to 1:
# the setting only takes effect when the hotspot next starts, so the hotspot
# has to be restarted. With no change record (set before v1.3.3-mv1, or set
# by hand) any IPA line in the log is enough to ask for a restart, because
# the line proves the path was used and the setting cannot prove otherwise.
offload_ipa_restart_needed() {
    [ "$(current_value 2>/dev/null || true)" = "1" ] || return 1
    [ -n "$(ipa_evidence)" ] || return 1
    [ -f "$CHANGED_FILE" ] || return 0
    at=$(scgkeg_get_config "$CHANGED_FILE" ipa_ts_at_set 2>/dev/null || true)
    [ -n "$at" ] || return 0
    now_ts=$(ipa_last_ts 2>/dev/null || true)
    [ -n "$now_ts" ] || return 1
    "$SCGKEG_AWK" -v a="$at" -v b="$now_ts" 'BEGIN { exit !(b + 0 > a + 0) }'
}

status() {
    printf 'Setting %s: ' "$KEY"
    if have_settings; then current_value; else printf 'unavailable (no settings command)\n'; fi
    printf 'Confirmed: no — software cannot confirm; run proof.sh\n'
    ev=$(ipa_evidence)
    if [ -n "$ev" ]; then printf 'IPA offload in the kernel log: yes\n'; else printf 'IPA offload in the kernel log: no\n'; fi
    if [ -f "$PREV_FILE" ]; then
        printf 'Changed by SCGKEG: yes (previous value: %s)\n' "$("$SCGKEG_CAT" "$PREV_FILE" 2>/dev/null)"
    else
        printf 'Changed by SCGKEG: no\n'
    fi
    if [ -f "$CHANGED_FILE" ]; then
        changed=$(scgkeg_get_config "$CHANGED_FILE" changed_epoch 2>/dev/null || true)
        if [ -n "$changed" ]; then
            printf 'Setting changed: %s\n' "$(fmt_epoch "$changed")"
        else
            printf 'Setting changed: not recorded\n'
        fi
    else
        printf 'Setting changed: not recorded\n'
    fi
    if [ -f "$HOTSPOT_STARTED_FILE" ]; then
        started=$("$SCGKEG_CAT" "$HOTSPOT_STARTED_FILE" 2>/dev/null | "$SCGKEG_SED" -n '1p')
        if [ -n "$started" ]; then
            printf 'Hotspot last started: %s\n' "$(fmt_epoch "$started")"
        else
            printf 'Hotspot last started: unknown (no record yet)\n'
        fi
    else
        printf 'Hotspot last started: unknown (no record yet)\n'
    fi
    if offload_ipa_restart_needed; then
        printf 'WARNING: IPA offload was enabled in the kernel log after tether_offload_disabled was set to 1 — restart hotspot and run proof.sh\n'
    fi
    if managed; then printf 'Managed by SCGKEG: yes\n'; else printf 'Managed by SCGKEG: no (manage_offload=0)\n'; fi
    if limits_exist; then printf 'Limits installed: yes\n'; else printf 'Limits installed: no\n'; fi
}

# The change record: when the guard set the value, what it set it to, and
# what the kernel log said at that moment, so later IPA lines can be told
# apart from older ones. The 2026-12-04 diag had no record at all, so
# nothing proved what the guard had set.
write_changed_record() {
    printf 'changed_epoch=%s\nipa_ts_at_set=%s\nvalue=1\n' "$(scgkeg_now)" "$(ipa_last_ts 2>/dev/null || printf 0)" > "$CHANGED_FILE" 2>/dev/null || true
    "$SCGKEG_CHMOD" 0600 "$CHANGED_FILE" 2>/dev/null || true
}

ensure() {
    have_settings || return 0
    managed || return 0
    settings_get
    cur=$SETTINGS_VALUE
    if limits_exist; then
        if [ "$cur" = "1" ]; then
            # Guard already on. Backfill the change record on the first run
            # after the upgrade, so later IPA lines can be told apart from
            # the ones that were already in the log when the guard was set.
            if [ -f "$PREV_FILE" ] && [ ! -f "$CHANGED_FILE" ]; then
                write_changed_record
            fi
            return 0
        fi
        # Remember the user's own value once, never the one we wrote.
        [ -f "$PREV_FILE" ] || printf '%s\n' "$cur" > "$PREV_FILE"
        put_out=$("$SETTINGS_CMD" put global "$KEY" 1 2>&1)
        put_rc=$?
        settings_get
        after=$SETTINGS_VALUE
        if [ "$put_rc" -eq 0 ] && [ "$after" = "1" ]; then
            write_changed_record
            scgkeg_log "tethering hardware offload disabled (was: $cur, now: $after) so limits can act on the traffic; if a limit still does not hold, switch the hotspot off and on once"
        else
            scgkeg_warn "could not disable tethering hardware offload (was: $cur; put rc=$put_rc out=$(one_line "$put_out"); read-back: $after get rc=$SETTINGS_GET_RC get out=$(one_line "$SETTINGS_GET_RAW")); limits may not affect offloaded traffic"
            "$SCGKEG_RM" -f "$PREV_FILE" "$CHANGED_FILE" 2>/dev/null || true
        fi
        return 0
    fi
    [ -f "$PREV_FILE" ] || return 0
    prev=$("$SCGKEG_CAT" "$PREV_FILE" 2>/dev/null)
    if [ "$prev" = "null" ] || [ -z "$prev" ]; then
        "$SETTINGS_CMD" delete global "$KEY" >/dev/null 2>&1 || "$SETTINGS_CMD" put global "$KEY" 0 >/dev/null 2>&1
    else
        "$SETTINGS_CMD" put global "$KEY" "$prev" >/dev/null 2>&1
    fi
    "$SCGKEG_RM" -f "$PREV_FILE" "$CHANGED_FILE" 2>/dev/null || true
    scgkeg_log "no limits left: tethering offload setting restored to ${prev:-default}"
}

case "${1:-status}" in
    status) status ;;
    ensure) ensure ;;
    restart-needed) offload_ipa_restart_needed ;;
    *) printf 'Usage: %s {status|ensure|restart-needed}\n' "$0" >&2; exit 2 ;;
esac
