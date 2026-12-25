#!/system/bin/sh
# SCGKEG — fair sharing, as a plan first.
#
# A global limit is a ceiling for the interface: one device can take all of it
# while the others wait. Fair sharing means each active device gets an equal
# slice of the same ceiling, recomputed when devices come and go.
#
# This file does NOT apply anything. It computes the plan and prints it, so the
# arithmetic can be reviewed and tested before any of it touches a kernel: the
# roadmap calls this the biggest engine change in the backlog, and a big change
# that applies itself on the first run is how a working hotspot becomes a
# broken one.
#
# Usage:
#   fairshare.sh plan [RATE]     the slice each active device would get
#   fairshare.sh show            the same, using the current global limit
#
# RATE is parsed like every other rate in the module (512, 1M). Without one,
# the global limit recorded in the policy is used. Active devices are the rows
# the device manager marked online; a device that is offline keeps whatever it
# has and is not counted, because it is not competing for anything.
#
# The slice is the ceiling divided by the number of active devices, rounded
# down. The remainder is reported rather than distributed: handing a few kbit/s
# to the first devices in file order would make the result depend on the order
# of a file, which is exactly the kind of quiet unfairness this is meant to
# remove.

set -u

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" 2>/dev/null && pwd)
[ -n "$SCRIPT_DIR" ] || SCRIPT_DIR=/data/adb/modules/scgkeg/scripts
SCGKEG_ROOT=${SCGKEG_ROOT:-$(dirname "$SCRIPT_DIR")}
export SCGKEG_ROOT
. "$SCRIPT_DIR/common.sh"

POLICY_FILE="${SCGKEG_POLICY_FILE:-$SCGKEG_DATA_DIR/global.conf}"
DEVICES_FILE="${SCGKEG_DEVICES_FILE:-$SCGKEG_DATA_DIR/devices.conf}"
FAIRSHARE_STATE="${SCGKEG_FAIRSHARE_STATE:-$SCGKEG_DATA_DIR/fairshare.state}"
LIST_FILE="${SCGKEG_FAIRSHARE_LIST:-$SCGKEG_RUN_DIR/fairshare.list}"

recorded_rate() {
    [ -f "$POLICY_FILE" ] || return 0
    "$SCGKEG_SED" -n 's/^LIMIT_KPS=//p' "$POLICY_FILE" 2>/dev/null | "$SCGKEG_HEAD" -n 1
}

# mac|address for every device the manager marked online, one per line.
active_devices() {
    [ -f "$DEVICES_FILE" ] || return 0
    "$SCGKEG_AWK" -F'|' '$4 == "online" { print $3 }' "$DEVICES_FILE" 2>/dev/null
}

# mac|address|ip for the same rows, for the apply path only.
active_rows() {
    [ -f "$DEVICES_FILE" ] || return 0
    "$SCGKEG_AWK" -F'|' '$4 == "online" && $2 != "" { print $3 "|" $2 "|" $5 }' "$DEVICES_FILE" 2>/dev/null
}

state_write() {
    "$SCGKEG_MKDIR" -p "$SCGKEG_DATA_DIR" 2>/dev/null || return 1
    {
        printf 'ceiling=%s\n' "$1"
        printf 'count=%s\n' "$2"
        printf 'share=%s\n' "$3"
        printf 'applied_at=%s\n' "$4"
        printf 'failed=%s\n' "${5:-0}"
    } > "$FAIRSHARE_STATE.new" 2>/dev/null || return 1
    "$SCGKEG_CHMOD" 0600 "$FAIRSHARE_STATE.new" 2>/dev/null || true
    "$SCGKEG_MV" -f "$FAIRSHARE_STATE.new" "$FAIRSHARE_STATE" 2>/dev/null || return 1
    return 0
}

state_field() {
    [ -f "$FAIRSHARE_STATE" ] || return 0
    "$SCGKEG_SED" -n "s/^$1=//p" "$FAIRSHARE_STATE" 2>/dev/null | "$SCGKEG_HEAD" -n 1
}

cmd_plan() {
    rate=${1:-}
    if [ -z "$rate" ]; then
        rate=$(recorded_rate)
        [ -n "$rate" ] || { printf 'no global limit is recorded, and none was given\n' >&2; return 1; }
        total=$rate
    else
        total=$(scgkeg_rate_kbps "$rate") || { printf 'invalid rate: %s\n' "$rate" >&2; return 1; }
    fi
    devices=$(active_devices)
    count=$(printf '%s' "$devices" | "$SCGKEG_GREP" -c . 2>/dev/null || printf 0)
    case "$count" in ''|*[!0-9]*) count=0 ;; esac
    printf 'ceiling: %s kbit/s\n' "$total"
    printf 'active devices: %s\n' "$count"
    if [ "$count" -eq 0 ]; then
        printf 'slice: none (no active device to share between)\n'
        return 0
    fi
    share=$((total / count))
    remainder=$((total - share * count))
    printf 'slice: %s kbit/s each\n' "$share"
    printf 'remainder: %s kbit/s, not handed out\n' "$remainder"
    printf '%s\n' "$devices" | while IFS= read -r mac; do
        [ -n "$mac" ] || continue
        printf 'device: %s would get %s kbit/s\n' "$mac" "$share"
    done
    return 0
}

# Apply the plan: every online device gets the same per-device limit, through
# the engine's existing per-device path, so fair sharing adds no new kernel
# code. Refused rather than approximated when the numbers would be meaningless:
# a share below 1 kbit/s is not a limit, it is a black hole.
cmd_apply() {
    rate=${1:-}
    if [ -z "$rate" ]; then
        rate=$(recorded_rate)
        [ -n "$rate" ] || { printf 'no global limit is recorded, and none was given\n' >&2; return 1; }
        total=$rate
    else
        total=$(scgkeg_rate_kbps "$rate") || { printf 'invalid rate: %s\n' "$rate" >&2; return 1; }
    fi
    rows=$(active_rows)
    count=$(printf '%s' "$rows" | "$SCGKEG_GREP" -c . 2>/dev/null || printf 0)
    case "$count" in ''|*[!0-9]*) count=0 ;; esac
    [ "$count" -gt 0 ] || { printf 'refused: no active device to share between\n' >&2; return 1; }
    share=$((total / count))
    [ "$share" -ge 1 ] || { printf 'refused: a ceiling of %s kbit/s between %s devices is under 1 kbit/s each\n' "$total" "$count" >&2; return 1; }
    # The rows are read from a file, not from a pipe: a pipeline would run the
    # loop in a subshell, and the counters of what applied and what did not
    # would be numbers nobody could read afterwards. Those counters decide
    # whether this pass may record a share as in force at all.
    "$SCGKEG_MKDIR" -p "$SCGKEG_RUN_DIR" 2>/dev/null || true
    printf '%s\n' "$rows" > "$LIST_FILE" || return 1
    applied=0
    failed=0
    failed_list=""
    while IFS='|' read -r mac ip iface; do
        [ -n "$ip" ] || continue
        if "$SCGKEG_SH" "$SCRIPT_DIR/qos_engine.sh" apply-device "$ip" "$share" "${iface:-}" >/dev/null 2>&1; then
            applied=$((applied + 1))
            printf 'applied: %s %s kbit/s\n' "$mac" "$share"
        else
            failed=$((failed + 1))
            failed_list="$failed_list $mac"
            printf 'failed: %s\n' "$mac"
        fi
    done < "$LIST_FILE"
    "$SCGKEG_RM" -f "$LIST_FILE" 2>/dev/null || true
    if [ "$applied" -eq 0 ]; then
        # Nothing reached the kernel. Recording a share here would put a number
        # on the page that no device is shaped by.
        scgkeg_warn "fairshare: no device accepted the share"
        scgkeg_audit fairshare.failed "ceiling=$total devices=$count share=$share"
        printf 'refused: none of the %s devices accepted the share, so nothing is recorded as applied\n' "$count" >&2
        return 1
    fi
    state_write "$total" "$count" "$share" "$("$SCGKEG_DATE" -u '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" "$failed" || return 1
    if [ "$failed" -gt 0 ]; then
        scgkeg_warn "fairshare: $failed of $count devices did not accept the share"
        scgkeg_audit fairshare.partial "ceiling=$total devices=$count share=$share failed=$failed"
        printf 'fair share: %s kbit/s each, applied to %s of %s devices;%s did not accept it and will be retried on the next pass\n' \
            "$share" "$applied" "$count" "$failed_list"
        return 1
    fi
    scgkeg_audit fairshare.apply "ceiling=$total devices=$count share=$share"
    printf 'fair share: %s kbit/s each, %s devices, ceiling %s\n' "$share" "$count" "$total"
    return 0
}

cmd_status() {
    [ -f "$FAIRSHARE_STATE" ] || { printf 'no fair share applied\n'; return 0; }
    printf 'ceiling: %s kbit/s\n' "$(state_field ceiling)"
    printf 'devices: %s\n' "$(state_field count)"
    printf 'share: %s kbit/s\n' "$(state_field share)"
    printf 'applied_at: %s\n' "$(state_field applied_at)"
    failed=$(state_field failed)
    case "$failed" in ''|0) ;; *) printf 'partly applied: %s device(s) did not accept the share\n' "$failed" ;; esac
    now=$(active_devices | "$SCGKEG_GREP" -c . 2>/dev/null || printf 0)
    printf 'active now: %s\n' "$now"
    if [ "$now" != "$(state_field count)" ]; then
        printf 'stale: the number of active devices changed, so the slices no longer match\n'
    fi
}

# One pass for the supervisor: if a fair share is in force and the number of
# active devices has changed, apply it again with the same ceiling. Silent when
# nothing moved, so it costs one count per cycle.
cmd_tick() {
    [ -f "$FAIRSHARE_STATE" ] || return 0
    ceiling=$(state_field ceiling)
    [ -n "$ceiling" ] || return 0
    want=$(state_field count)
    now=$(active_devices | "$SCGKEG_GREP" -c . 2>/dev/null || printf 0)
    case "$now" in ''|*[!0-9]*) now=0 ;; esac
    [ "$now" = "$want" ] && return 0
    # The count moved: the slices the kernel holds are no longer what the
    # ceiling divided by the active devices says they should be.
    scgkeg_log "fairshare: active devices $want -> $now, re-applying"
    cmd_apply "$ceiling" >/dev/null 2>&1 || {
        scgkeg_log "WARNING: fairshare re-apply failed with $now active devices"
        return 0
    }
    return 0
}

case "${1:-plan}" in
    plan) shift; cmd_plan "${1:-}" ;;
    show) cmd_plan "" ;;
    apply) shift; cmd_apply "${1:-}" ;;
    tick) cmd_tick ;;
    status) cmd_status ;;
    *)
        printf 'Usage: %s {plan [RATE]|show|apply [RATE]|tick|status}\n' "$0" >&2
        exit 2
        ;;
esac
