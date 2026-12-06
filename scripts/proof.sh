#!/system/bin/sh
# SCGKEG — traffic proof
# Author: GEKA (@GEKA_EP)
# Channel: https://t.me/SCGKEG
#
#   proof.sh [SECONDS]    measure for SECONDS (default 10, 3..60) and say
#                         whether the limits are really holding
#
# Run it while the limited device is downloading. It reads the byte counters
# of every SCGKEG class (tc -s) and of the hotspot and upstream interfaces
# twice, and compares the two. A limit is only called "holding" when packets
# were counted in its class AND the measured rate stayed near the limit.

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
HOTSPOT="$ROOTDIR/scripts/hotspot.sh"
OFFLOAD="$ROOTDIR/scripts/offload.sh"
[ -f "$COMMON" ] || { printf 'proof.sh: common.sh is missing\n' >&2; exit 1; }
# shellcheck disable=SC1090
. "$COMMON" || exit 1
scgkeg_init_state || exit 1

SYS_NET="${SCGKEG_SYS_CLASS_NET:-/sys/class/net}"
DEVICE_FILE="$SCGKEG_DATA_DIR/qos.devices"
POLICY_FILE="$SCGKEG_DATA_DIR/global.conf"
SECONDS_WINDOW="${1:-10}"
case "$SECONDS_WINDOW" in ''|*[!0-9]*) SECONDS_WINDOW=10 ;; esac
[ "$SECONDS_WINDOW" -ge 3 ] 2>/dev/null || SECONDS_WINDOW=3
[ "$SECONDS_WINDOW" -le 60 ] 2>/dev/null || SECONDS_WINDOW=60

iface=$(scgkeg_run "$HOTSPOT" detect 2>/dev/null | "$SCGKEG_SED" -n '1p')
[ -n "$iface" ] || { printf 'Verdict: no hotspot interface detected, nothing to measure\n'; exit 1; }
upstream=$(scgkeg_run "$HOTSPOT" status 2>/dev/null | "$SCGKEG_SED" -n 's/^Upstream (default route): //p' | "$SCGKEG_SED" -n '1p')
case "$upstream" in '<none>') upstream="" ;; esac

counter() {
    # $1 interface, $2 statistic name
    value=$("$SCGKEG_CAT" "$SYS_NET/$1/statistics/$2" 2>/dev/null)
    scgkeg_valid_uint "$value" && printf '%s\n' "$value" || printf '0\n'
}

# classid bytes, one per line, from "tc -s class show"
class_bytes() {
    scgkeg_tc -s class show dev "$iface" 2>/dev/null | "$SCGKEG_AWK" '
        $1 == "class" && $2 == "htb" { id = $3 }
        $1 == "Sent" && id != "" { print id, $2; id = "" }'
}

class_label() {
    cid="$1"
    if [ -f "$DEVICE_FILE" ]; then
        found=$("$SCGKEG_AWK" -F'|' -v c="$cid" '$3 == c { print $1 "|" $2; exit }' "$DEVICE_FILE" 2>/dev/null)
        if [ -n "$found" ]; then
            # The limit a device actually gets is its recorded rate
            # capped by the total class: a device above a too-small
            # total is silently capped by HTB, so the proof must
            # compare against the effective rate, not the record.
            _cl_ip=${found%%"|"*}; _cl_rate=${found#*"|"}
            _cl_eff=$(scgkeg_effective_device_rate_kbit "$iface" "$_cl_rate" 2>/dev/null || true)
            scgkeg_valid_uint "$_cl_eff" || _cl_eff="$_cl_rate"
            printf '%s|%s\n' "$_cl_ip" "$_cl_eff"
            return 0
        fi
    fi
    case "$cid" in
        "1:$SCGKEG_TOTAL_CLASS")
            # The total is the global rate plus every device rate; the
            # kernel's ceil is the ground truth for what it holds.
            _cl_total=$(scgkeg_class_ceil_kbit "$iface" "1:$SCGKEG_TOTAL_CLASS" 2>/dev/null || true)
            scgkeg_valid_uint "$_cl_total" || _cl_total=$(scgkeg_get_config "$POLICY_FILE" LIMIT_KPS 2>/dev/null)
            printf 'total|%s\n' "$_cl_total" ;;
        "1:$SCGKEG_GLOBAL_CLASS")
            _cl_global=$(scgkeg_get_config "$POLICY_FILE" LIMIT_KPS 2>/dev/null)
            _cl_eff=$(scgkeg_effective_device_rate_kbit "$iface" "$_cl_global" 2>/dev/null || true)
            scgkeg_valid_uint "$_cl_eff" || _cl_eff="$_cl_global"
            printf 'default (everyone else)|%s\n' "$_cl_eff" ;;
        *) printf '%s|\n' "$cid" ;;
    esac
}

b_tx=$(counter "$iface" tx_bytes)
b_rx=$(counter "$iface" rx_bytes)
b_up=0; [ -n "$upstream" ] && b_up=$(counter "$upstream" rx_bytes)
b_classes=$(class_bytes)
scgkeg_sleep "$SECONDS_WINDOW"
a_tx=$(counter "$iface" tx_bytes)
a_rx=$(counter "$iface" rx_bytes)
a_up=0; [ -n "$upstream" ] && a_up=$(counter "$upstream" rx_bytes)
a_classes=$(class_bytes)

d_tx=$((a_tx - b_tx)); d_rx=$((a_rx - b_rx)); d_up=$((a_up - b_up))
[ "$d_tx" -ge 0 ] || d_tx=0
[ "$d_rx" -ge 0 ] || d_rx=0
[ "$d_up" -ge 0 ] || d_up=0
kbit() { printf '%s\n' $(( $1 * 8 / 1000 / SECONDS_WINDOW )); }

printf 'Traffic proof: %ss window\n' "$SECONDS_WINDOW"
printf 'Hotspot interface: %s\n' "$iface"
printf 'Upstream interface: %s\n' "${upstream:-none}"
printf '%s to clients (tx): %s bytes = %s kbit/s\n' "$iface" "$d_tx" "$(kbit "$d_tx")"
printf '%s from clients (rx): %s bytes = %s kbit/s\n' "$iface" "$d_rx" "$(kbit "$d_rx")"
[ -z "$upstream" ] || printf '%s received: %s bytes = %s kbit/s\n' "$upstream" "$d_up" "$(kbit "$d_up")"

printf '%s\n' "$a_classes" | while read -r cid abytes; do
    [ -n "$cid" ] || continue
    bbytes=$(printf '%s\n' "$b_classes" | "$SCGKEG_AWK" -v c="$cid" '$1 == c { print $2; exit }')
    scgkeg_valid_uint "$bbytes" || bbytes=0
    scgkeg_valid_uint "$abytes" || continue
    delta=$((abytes - bbytes)); [ "$delta" -ge 0 ] || delta=0
    label=$(class_label "$cid")
    name=${label%%"|"*}; limit=${label#*"|"}
    printf 'class %s (%s, limit %s kbit/s): %s bytes = %s kbit/s\n' "$cid" "$name" "${limit:-none}" "$delta" "$(kbit "$delta")"
done

# The verdict needs sums and the per-class rule, so compute it in awk over the
# same data instead of shell variables lost in the pipe above.
verdict=$(
    {
        printf 'T|%s|%s|%s|%s\n' "$d_tx" "$d_up" "$SECONDS_WINDOW" "${upstream:-}"
        printf '%s\n' "$a_classes" | while read -r cid abytes; do
            [ -n "$cid" ] || continue
            bbytes=$(printf '%s\n' "$b_classes" | "$SCGKEG_AWK" -v c="$cid" '$1 == c { print $2; exit }')
            scgkeg_valid_uint "$bbytes" || bbytes=0
            scgkeg_valid_uint "$abytes" || continue
            label=$(class_label "$cid")
            printf 'C|%s|%s|%s\n' "$cid" "$((abytes - bbytes))" "${label#*"|"}"
        done
    } | "$SCGKEG_AWK" -F'|' '
        $1 == "T" { tx = $2; up = $3; win = $4; next }
        $1 == "C" {
            id = $2; d = $3 + 0; lim = $4 + 0
            if (id == "1:1") next             # the total class repeats the others
            sum += d
            if (lim > 0) {
                allowed = lim * 125 * win + 6000
                if (d > 0 && d <= allowed * 1.25) hold++
                else if (d > allowed * 1.25) bad++
            }
        }
        END {
            if (tx < 20000 && up < 100000) {
                print "no-traffic"
            } else if (tx < 20000) {
                print "bypass"
            } else if (sum < tx * 0.5) {
                print "unmatched"
            } else if (bad > 0) {
                print "not-holding"
            } else if (hold > 0) {
                print "holding"
            } else {
                print "counted-no-limit"
            }
        }'
)

case "$verdict" in
    no-traffic) printf 'Verdict: no meaningful traffic in the window. Start a download on the limited client and run the proof again.\n' ;;
    bypass) printf 'Verdict: the upstream received data but almost nothing left %s toward clients. Either it is the phone own traffic, or client traffic is not passing through the kernel (hardware tethering offload). Run: sh %s status\n' "$iface" "$OFFLOAD" ;;
    unmatched) printf 'Verdict: %s sent traffic that SCGKEG classes did not count. The packets do not pass through the htb tree (offload or another path), so the limit cannot hold. Run: sh %s status\n' "$iface" "$OFFLOAD" ;;
    not-holding) printf 'Verdict: packets reach the classes but the measured rate is above the limit. The shaping is not holding; send this export to the author.\n' ;;
    holding) printf 'Verdict: limit is holding. Packets are counted in the class and the rate stays at or below the limit.\n' ;;
    *) printf 'Verdict: traffic is counted but no class carries a limit to compare with.\n' ;;
esac

# IPv6: the download verdict above already covers IPv6 download — both
# protocols share one HTB class, so the class counters aggregate them —
# but an uncovered global IPv6 address on a limited device is a bypass
# the class counters cannot see. Say so explicitly instead of letting a
# "holding" verdict imply both protocols are shaped. (IPv6 upload proof
# waits for the IPA-offload verdict, like the IPv4 upload proof: the same
# bypass that defeats IPv4 upload policing would defeat IPv6 upload
# policing.)
if [ -f "$SCGKEG_DATA_DIR/device.bind" ]; then
    for proof_mac in $("$SCGKEG_AWK" -F'|' '!seen[tolower($2)]++ { print tolower($2) }' "$SCGKEG_DATA_DIR/device.bind" 2>/dev/null); do
        proof_line=$(scgkeg_ipv6_coverage "$iface" "$proof_mac" 2>/dev/null || printf 'unknown|')
        proof_state=${proof_line%%|*}; proof_addrs=${proof_line#*|}
        case "$proof_state" in
            partial-ipv6) printf 'WARNING: IPv6 bypass — limited device %s has no IPv6 filter for %s; its IPv6 traffic is unshaped even when the download verdict above says holding.\n' "$proof_mac" "$proof_addrs" ;;
            unsupported) printf 'WARNING: IPv6 shaping is unsupported on this tc/kernel (ipv6-unsupported); the download verdict above covers IPv4 only.\n' ;;
        esac
    done
fi
printf 'IPv6 filters on %s (download):\n' "$iface"
scgkeg_tc filter show dev "$iface" parent "$SCGKEG_ROOT_HANDLE" 2>/dev/null | "$SCGKEG_GREP" 'protocol ipv6' || printf '(none installed)\n'

# Software cannot confirm that offload is off; this verdict is the only
# confirmation. If the kernel log shows the IPA path switched on after the
# guard was set, say so explicitly: the hotspot has to be restarted before
# any verdict here can be trusted.
if [ -f "$OFFLOAD" ] && scgkeg_run "$OFFLOAD" restart-needed >/dev/null 2>&1; then
    printf 'WARNING: IPA offload was enabled in the kernel log after tether_offload_disabled was set to 1 — restart hotspot and run proof.sh again. The Measure verdict above is the only confirmation that a limit holds.\n'
fi
exit 0
