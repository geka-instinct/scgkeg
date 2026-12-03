#!/system/bin/sh
# SCGKEG — hotspot interface and client discovery
# Author: GEKA (@GEKA_EP)
# Channel: https://t.me/SCGKEG
#
# Commands:
#   detect       print the selected hotspot interface
#   list         print ip|mac|state|interface|family records
#   reconcile    detect the interface and refresh the client snapshot
#   status       print a human-readable diagnostic
#
# Discovery only. This component never changes routes, firewall rules or
# traffic-control policy.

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
if [ ! -f "$COMMON" ]; then
    printf 'hotspot.sh: common.sh is missing\n' >&2
    exit 1
fi
# shellcheck disable=SC1090
. "$COMMON" || exit 1

scgkeg_init_state || exit 1

ACTIVE_IFACE_FILE="$SCGKEG_RUN_DIR/active_iface"
LAST_SNAPSHOT_FILE="$SCGKEG_RUN_DIR/active_snapshot"
CLIENTS_FILE="$SCGKEG_DATA_DIR/clients.snapshot"
DISCOVERY_TMP="$SCGKEG_RUN_DIR/clients.$$"

# The interface carrying the default route is the upstream (station/data)
# link, never the hotspot. Excluding it is what keeps wlan0 from being shaped
# when wlan1 is the access point.
dev_field() {
    "$SCGKEG_AWK" '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }'
}

default_route_iface() {
    iface=$("$SCGKEG_IP" route show default 2>/dev/null | dev_field)
    [ -n "$iface" ] && { printf '%s\n' "$iface"; return 0; }

    # Android keeps per-network routing tables, so the default route is often
    # not in the main table. Ask the kernel which device the internet actually
    # leaves through; without this the station interface looks like a hotspot.
    iface=$("$SCGKEG_IP" route get 1.1.1.1 2>/dev/null | dev_field)
    [ -n "$iface" ] && { printf '%s\n' "$iface"; return 0; }

    iface=$("$SCGKEG_IP" route show table all 2>/dev/null | "$SCGKEG_AWK" '
        $1 == "default" { for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')
    [ -n "$iface" ] && { printf '%s\n' "$iface"; return 0; }
    return 1
}

# Private IPv4 addresses, with the interface name read from ip -o output:
#   "12: wlan1    inet 192.168.43.1/24 brd ... scope global wlan1"
# ($2 is the interface name; the old fixed-position read grabbed the broadcast
# address instead and never matched.)
private_ipv4_ifaces() {
    "$SCGKEG_IP" -o -4 addr show 2>/dev/null | "$SCGKEG_AWK" '
        {
            iface = $2
            sub(/:$/, "", iface)
            cidr = ""
            for (i = 3; i < NF; i++) if ($i == "inet") cidr = $(i + 1)
            if (cidr == "") next
            sub(/\/.*/, "", cidr)
            if (cidr ~ /^10\./ || cidr ~ /^192\.168\./ || cidr ~ /^172\.(1[6-9]|2[0-9]|3[01])\./) {
                print iface
            }
        }'
}

is_ap_like() {
    case "${1:-}" in
        wlan*|ap*|softap*|swlan*|tether*|rndis*|br*) return 0 ;;
    esac
    return 1
}

# Selection order:
#   1. private-IPv4 interfaces that are not the default route, AP-like first
#   2. known OEM hotspot names that exist and are not the default route
#   3. any link name that looks AP-like and is not the default route
select_iface() {
    # An explicit choice in settings.conf wins over detection: on devices with
    # several Wi-Fi interfaces no heuristic is always right.
    pinned=$(scgkeg_get_config "$SCGKEG_CONFIG_DIR/settings.conf" iface 2>/dev/null || true)
    if [ -n "$pinned" ] && scgkeg_valid_iface "$pinned" && scgkeg_iface_exists "$pinned"; then
        printf '%s\n' "$pinned"
        return 0
    fi

    upstream=$(default_route_iface 2>/dev/null || true)

    candidates=$(private_ipv4_ifaces 2>/dev/null || true)
    for pass in ap any; do
        for iface in $candidates; do
            [ -n "$iface" ] || continue
            [ "$iface" = "$upstream" ] && continue
            scgkeg_valid_iface "$iface" || continue
            if [ "$pass" = "ap" ]; then
                is_ap_like "$iface" || continue
            fi
            if scgkeg_iface_exists "$iface"; then
                printf '%s\n' "$iface"
                return 0
            fi
        done
    done

    for iface in wlan1 ap0 softap0 softap swlan0 tether0 br0 wlan2; do
        [ "$iface" = "$upstream" ] && continue
        if scgkeg_iface_exists "$iface"; then
            printf '%s\n' "$iface"
            return 0
        fi
    done

    iface=$("$SCGKEG_IP" -o link show 2>/dev/null | "$SCGKEG_AWK" -F': ' '
        {
            name = $2
            sub(/@.*/, "", name)
            if (name ~ /^(wlan|ap|softap|swlan|tether)/) { print name; exit }
        }')
    if [ -n "$iface" ] && [ "$iface" != "$upstream" ] && scgkeg_iface_exists "$iface"; then
        printf '%s\n' "$iface"
        return 0
    fi
    return 1
}

# One record per neighbour: ip|mac|state|iface|family
# Entries without a usable lladdr (FAILED / INCOMPLETE) are not clients and are
# dropped instead of being shown as devices.
collect_clients() {
    iface="$1"
    output="$2"
    : > "$output" || return 1

    "$SCGKEG_IP" neigh show dev "$iface" 2>/dev/null | "$SCGKEG_AWK" -v ifc="$iface" '
        {
            addr = $1
            mac = "-"
            state = $NF
            family = (addr ~ /:/) ? "ipv6" : "ipv4"
            for (i = 2; i < NF; i++) if ($i == "lladdr") mac = $(i + 1)
            if (mac == "-" || mac == "00:00:00:00:00:00") next
            if (state == "FAILED" || state == "INCOMPLETE") next
            print addr "|" mac "|" state "|" ifc "|" family
        }' >> "$output" 2>/dev/null || true

    # IPv4-only ARP fallback for devices whose neighbour table is empty.
    if [ ! -s "$output" ] && [ -r /proc/net/arp ]; then
        "$SCGKEG_AWK" -v ifc="$iface" '
            NR > 1 && $6 == ifc && $4 != "00:00:00:00:00:00" && $4 != "-" {
                print $1 "|" $4 "|ARP|" ifc "|ipv4"
            }' /proc/net/arp >> "$output" 2>/dev/null || true
    fi

    if [ -s "$output" ]; then
        "$SCGKEG_AWK" -F'|' '!seen[$1 FS $2]++' "$output" > "${output}.dedup" 2>/dev/null && \
            "$SCGKEG_MV" -f "${output}.dedup" "$output" 2>/dev/null || true
    fi
    return 0
}

reconcile() {
    iface=$(select_iface 2>/dev/null) || {
        rm -f "$ACTIVE_IFACE_FILE" "$CLIENTS_FILE" 2>/dev/null || true
        scgkeg_warn "no hotspot interface detected"
        return 1
    }

    if ! scgkeg_valid_iface "$iface"; then
        scgkeg_error "interface validation failed"
        return 1
    fi

    previous=$(scgkeg_trim "$("$SCGKEG_CAT" "$ACTIVE_IFACE_FILE" 2>/dev/null || true)")
    printf '%s\n' "$iface" > "${ACTIVE_IFACE_FILE}.new" || return 1
    "$SCGKEG_MV" -f "${ACTIVE_IFACE_FILE}.new" "$ACTIVE_IFACE_FILE" 2>/dev/null || return 1
    "$SCGKEG_CHMOD" 0600 "$ACTIVE_IFACE_FILE" 2>/dev/null || true

    collect_clients "$iface" "$DISCOVERY_TMP" || {
        rm -f "$DISCOVERY_TMP" 2>/dev/null || true
        return 1
    }
    "$SCGKEG_MV" -f "$DISCOVERY_TMP" "$CLIENTS_FILE" 2>/dev/null || return 1
    "$SCGKEG_CHMOD" 0600 "$CLIENTS_FILE" 2>/dev/null || true

    count=$("$SCGKEG_WC" -l < "$CLIENTS_FILE" 2>/dev/null | tr -d ' ')
    [ -n "$previous" ] && [ "$previous" != "$iface" ] && \
        scgkeg_log "hotspot interface changed: $previous -> $iface"
    # A 30 s cycle that finds the same interface and the same client count has
    # nothing to say. Logging it every cycle buried the real events, so the
    # summary is written only when the picture changes.
    signature="$iface:${count:-0}"
    if [ "$("$SCGKEG_CAT" "$LAST_SNAPSHOT_FILE" 2>/dev/null)" != "$signature" ]; then
        printf '%s\n' "$signature" > "${LAST_SNAPSHOT_FILE}.new" 2>/dev/null && \
            "$SCGKEG_MV" -f "${LAST_SNAPSHOT_FILE}.new" "$LAST_SNAPSHOT_FILE" 2>/dev/null || true
        scgkeg_log "hotspot reconciled: iface=$iface clients=${count:-0}"
    fi
    return 0
}

show_status() {
    iface=$(select_iface 2>/dev/null || true)
    printf 'Interface: %s\n' "${iface:-<none>}"
    printf 'Upstream (default route): %s\n' "$(default_route_iface 2>/dev/null || printf '<none>')"
    if [ -n "$iface" ]; then
        printf 'Link: %s\n' "$("$SCGKEG_IP" -o link show dev "$iface" 2>/dev/null | "$SCGKEG_SED" -n '1p')"
        collect_clients "$iface" "$DISCOVERY_TMP" 2>/dev/null || true
        printf 'Clients: %s\n' "$("$SCGKEG_WC" -l < "$DISCOVERY_TMP" 2>/dev/null | tr -d ' ')"
        "$SCGKEG_CAT" "$DISCOVERY_TMP" 2>/dev/null || true
        rm -f "$DISCOVERY_TMP" 2>/dev/null || true
    fi
}

case "${1:-reconcile}" in
    detect)
        select_iface || exit 1
        ;;
    list)
        iface=$(select_iface) || exit 1
        collect_clients "$iface" "$DISCOVERY_TMP" || exit 1
        "$SCGKEG_CAT" "$DISCOVERY_TMP"
        rm -f "$DISCOVERY_TMP" 2>/dev/null || true
        ;;
    reconcile)
        reconcile
        ;;
    status)
        show_status
        ;;
    *)
        printf 'Usage: %s {detect|list|reconcile|status}\n' "$0" >&2
        exit 2
        ;;
esac
