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

recorded_rate() {
    [ -f "$POLICY_FILE" ] || return 0
    "$SCGKEG_SED" -n 's/^LIMIT_KPS=//p' "$POLICY_FILE" 2>/dev/null | "$SCGKEG_HEAD" -n 1
}

# mac|address for every device the manager marked online, one per line.
active_devices() {
    [ -f "$DEVICES_FILE" ] || return 0
    "$SCGKEG_AWK" -F'|' '$4 == "online" { print $3 }' "$DEVICES_FILE" 2>/dev/null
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

case "${1:-plan}" in
    plan) shift; cmd_plan "${1:-}" ;;
    show) cmd_plan "" ;;
    *)
        printf 'Usage: %s {plan [RATE]|show}\n' "$0" >&2
        exit 2
        ;;
esac
