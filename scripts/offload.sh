#!/system/bin/sh
# SCGKEG — hardware tethering offload guard
# Author: GEKA (@GEKA_EP)
# Channel: https://t.me/SCGKEG
#
#   offload.sh status    what the phone does with hotspot traffic
#   offload.sh ensure    turn tethering hardware offload off while a limit exists,
#                        and give the setting back when the last limit is gone
#
# Qualcomm phones can move hotspot traffic into the modem/IPA hardware. Packets
# on that path never meet the kernel qdisc, so a tc limit counts nothing.
# Android has one switch for it: Settings.Global tether_offload_disabled
# ("Disable tethering hardware acceleration" in developer options). This
# script sets it only while SCGKEG has a limit installed, remembers the old
# value, and restores it. Set manage_offload=0 in config/settings.conf to keep
# your own value. The change is picked up by the tethering service; if a limit
# still does not hold, switch the hotspot off and on once.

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
DMESG_CMD="${SCGKEG_DMESG:-dmesg}"

have_settings() { [ -x "$SETTINGS_CMD" ]; }

current_value() {
    value=$("$SETTINGS_CMD" get global "$KEY" 2>/dev/null | "$SCGKEG_SED" -n '1p')
    case "$value" in ''|null) printf 'null\n' ;; *) printf '%s\n' "$value" ;; esac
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

status() {
    printf 'Setting %s: ' "$KEY"
    if have_settings; then current_value; else printf 'unavailable (no settings command)\n'; fi
    ev=$(ipa_evidence)
    if [ -n "$ev" ]; then printf 'IPA offload in the kernel log: yes\n'; else printf 'IPA offload in the kernel log: no\n'; fi
    if [ -f "$PREV_FILE" ]; then
        printf 'Changed by SCGKEG: yes (previous value: %s)\n' "$("$SCGKEG_CAT" "$PREV_FILE" 2>/dev/null)"
    else
        printf 'Changed by SCGKEG: no\n'
    fi
    if managed; then printf 'Managed by SCGKEG: yes\n'; else printf 'Managed by SCGKEG: no (manage_offload=0)\n'; fi
    if limits_exist; then printf 'Limits installed: yes\n'; else printf 'Limits installed: no\n'; fi
}

ensure() {
    have_settings || return 0
    managed || return 0
    cur=$(current_value)
    if limits_exist; then
        [ "$cur" = "1" ] && return 0
        # Remember the user's own value once, never the one we wrote.
        [ -f "$PREV_FILE" ] || printf '%s\n' "$cur" > "$PREV_FILE"
        if "$SETTINGS_CMD" put global "$KEY" 1 >/dev/null 2>&1 && [ "$(current_value)" = "1" ]; then
            scgkeg_log "tethering hardware offload disabled (was: $cur) so limits can act on the traffic; if a limit still does not hold, switch the hotspot off and on once"
        else
            scgkeg_warn "could not disable tethering hardware offload; limits may not affect offloaded traffic"
            "$SCGKEG_RM" -f "$PREV_FILE" 2>/dev/null || true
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
    "$SCGKEG_RM" -f "$PREV_FILE" 2>/dev/null || true
    scgkeg_log "no limits left: tethering offload setting restored to ${prev:-default}"
}

case "${1:-status}" in
    status) status ;;
    ensure) ensure ;;
    *) printf 'Usage: %s {status|ensure}\n' "$0" >&2; exit 2 ;;
esac
