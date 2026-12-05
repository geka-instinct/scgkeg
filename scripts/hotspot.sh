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
HOTSPOT_STARTED_FILE="$SCGKEG_RUN_DIR/hotspot_started"
LAST_SNAPSHOT_FILE="$SCGKEG_RUN_DIR/active_snapshot"
MISS_FILE="$SCGKEG_RUN_DIR/hotspot_miss"
CLIENTS_FILE="$SCGKEG_DATA_DIR/clients.snapshot"
DISCOVERY_TMP="$SCGKEG_RUN_DIR/clients.$$"

# The interface carrying the default route is the upstream (station/data)
# link, never the hotspot. Excluding it is what keeps wlan0 from being shaped
# when wlan1 is the access point.
dev_field() {
    "$SCGKEG_AWK" '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }'
}

# Per-process cache for the two route lookups below. Each used to spawn
# `ip route ...` again on every call — once per candidate in select_iface(),
# once per neighbour count, once per client collection — so one detect could
# run a dozen identical netlink queries. The values are read once per process
# (prime_upstream, called by the dispatch below) and every later call in this
# process reuses them; a new process re-reads them, so nothing goes stale
# across cycles. A lookup that finds nothing is cached as empty too: within
# one detect the routing table is one snapshot.
SCGKEG_UPSTREAM_GW=""
SCGKEG_UPSTREAM_GW_SET=0
SCGKEG_DEFAULT_IFACE=""
SCGKEG_DEFAULT_IFACE_SET=0

default_route_iface() {
    if [ "$SCGKEG_DEFAULT_IFACE_SET" = "1" ]; then
        [ -n "$SCGKEG_DEFAULT_IFACE" ] && { printf '%s\n' "$SCGKEG_DEFAULT_IFACE"; return 0; }
        return 1
    fi
    SCGKEG_DEFAULT_IFACE_SET=1
    SCGKEG_DEFAULT_IFACE=$(_default_route_iface_uncached 2>/dev/null || true)
    [ -n "$SCGKEG_DEFAULT_IFACE" ] && { printf '%s\n' "$SCGKEG_DEFAULT_IFACE"; return 0; }
    return 1
}

_default_route_iface_uncached() {
    # Some builds of `ip` ignore the "default" selector and print the whole main
    # table. Only a line that really starts with "default" counts; taking the
    # first "dev" of any line made the access point look like the upstream.
    iface=$("$SCGKEG_IP" route show default 2>/dev/null | "$SCGKEG_AWK" '
        $1 == "default" { for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')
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

# The next hop of the upstream link. Used to keep the router out of the client
# list and out of the access-point evidence. Cached per process like the
# default-route interface (see prime_upstream).
upstream_gateway() {
    if [ "$SCGKEG_UPSTREAM_GW_SET" = "1" ]; then
        [ -n "$SCGKEG_UPSTREAM_GW" ] && { printf '%s\n' "$SCGKEG_UPSTREAM_GW"; return 0; }
        return 1
    fi
    SCGKEG_UPSTREAM_GW_SET=1
    SCGKEG_UPSTREAM_GW=$(_upstream_gateway_uncached 2>/dev/null || true)
    [ -n "$SCGKEG_UPSTREAM_GW" ] && { printf '%s\n' "$SCGKEG_UPSTREAM_GW"; return 0; }
    return 1
}

_upstream_gateway_uncached() {
    gw=$("$SCGKEG_IP" route show table all 2>/dev/null | "$SCGKEG_AWK" '
        $1 == "default" { for (i = 1; i < NF; i++) if ($i == "via") { print $(i + 1); exit } }')
    [ -n "$gw" ] || gw=$("$SCGKEG_IP" route get 1.1.1.1 2>/dev/null | "$SCGKEG_AWK" '
        { for (i = 1; i < NF; i++) if ($i == "via") { print $(i + 1); exit } }')
    [ -n "$gw" ] && { printf '%s\n' "$gw"; return 0; }
    return 1
}

# Read both route lookups once, directly (not in a command substitution, so
# the cached values survive in this process). Called by the dispatch below;
# every helper in this process then reuses them instead of spawning `ip`
# again per candidate.
prime_upstream() {
    default_route_iface >/dev/null 2>&1 || true
    upstream_gateway >/dev/null 2>&1 || true
}

# CIDR networks of one interface, e.g. "192.168.43.1/24".
iface_networks() {
    "$SCGKEG_IP" -o -4 addr show dev "${1:-}" 2>/dev/null | "$SCGKEG_AWK" '
        { for (i = 1; i < NF; i++) if ($i == "inet") print $(i + 1) }'
}

# The interface's own addresses, without the prefix length.
iface_addresses() {
    iface_networks "${1:-}" | "$SCGKEG_SED" 's#/.*##'
}

# Cellular links are never a hotspot. Shaping one would throttle the phone's
# own mobile uplink, and some of them carry another tool's htb already.
is_cellular_iface() {
    case "${1:-}" in
        rmnet*|ccmni*|pdp*|wwan*|v4-rmnet*|clat*|dummy*) return 0 ;;
    esac
    return 1
}

# Kernel link mode of a wireless interface: AP, managed (station), P2P-GO,
# P2P-device, monitor. Empty when `iw` is missing or the link is not wireless.
iw_type() {
    scgkeg_cmd_usable "$SCGKEG_IW" || return 1
    "$SCGKEG_IW" dev "${1:-}" info 2>/dev/null | "$SCGKEG_AWK" '$1 == "type" { print $2; exit }'
}

# True when the upstream gateway sits inside one of this interface's own
# subnets. That is the station (or cable) the internet arrives on, whatever it
# is called, so it can never be the hotspot.
iface_owns_gateway_subnet() {
    gw_iface="${1:-}"
    gw_addr=$(upstream_gateway 2>/dev/null || true)
    [ -n "$gw_addr" ] || return 1
    iface_networks "$gw_iface" | "$SCGKEG_AWK" -v gw="$gw_addr" '
        function ip2n(a,   p) { split(a, p, "."); return ((p[1] * 256 + p[2]) * 256 + p[3]) * 256 + p[4] }
        {
            split($1, c, "/"); bits = c[2] + 0
            if (bits < 1 || bits > 32) next
            size = 2 ^ (32 - bits)
            if (int(ip2n(c[1]) / size) == int(ip2n(gw) / size)) found = 1
        }
        END { exit found ? 0 : 1 }'
}

# Station-like interfaces are never the hotspot: a managed or P2P-device link
# in `iw`, or the interface the upstream gateway lives on.
is_station_iface() {
    st_iface="${1:-}"
    st_type=$(iw_type "$st_iface" 2>/dev/null || true)
    case "$st_type" in
        managed|monitor|P2P-device|P2P-client|station) return 0 ;;
    esac
    # An interface `iw` calls AP / P2P-GO is the hotspot even if its subnet
    # looks like the upstream one.
    case "$st_type" in AP|P2P-GO) return 1 ;; esac
    iface_owns_gateway_subnet "$st_iface" && return 0
    return 1
}

is_ap_like() {
    case "${1:-}" in
        wlan*|ap*|softap*|swlan*|tether*|rndis*|usb*|bnep*|bt-pan*|br*|eth*) return 0 ;;
    esac
    return 1
}

# Selection order:
#   1. private-IPv4 interfaces that are not the default route, AP-like first
#   2. known OEM hotspot names that exist and are not the default route
#   3. any link name that looks AP-like and is not the default route
# Associated stations on the interface, minus the upstream gateway (the router
# is also a neighbour of the station link, and counting it would favour the
# wrong interface).
ap_neighbour_count() {
    count_iface="$1"
    count_gw=$(upstream_gateway 2>/dev/null || true)
    "$SCGKEG_IP" neigh show dev "$count_iface" 2>/dev/null | "$SCGKEG_AWK" -v gw="$count_gw" '
        /lladdr/ {
            addr = $1
            if (gw != "" && addr == gw) next
            if ($NF == "FAILED" || $NF == "INCOMPLETE") next
            n++
        }
        END { print n + 0 }'
}

# Evidence that this interface is the access point. The kernel knows the link
# mode; hostapd leaves a control socket; stations show up as neighbours. Names
# and address order are only a weak tiebreaker, because the station link is
# also a wlan* interface and often comes first.
ap_score() {
    score_iface="$1"
    score=0
    if scgkeg_cmd_usable "$SCGKEG_IW" && \
        "$SCGKEG_IW" dev "$score_iface" info 2>/dev/null | "$SCGKEG_GREP" -q 'type AP'; then
        score=$((score + 100))
    fi
    for sock_dir in /data/vendor/wifi/hostapd/ctrl /data/vendor/wifi/hostapd /data/misc/wifi/hostapd; do
        if [ -S "$sock_dir/$score_iface" ]; then
            score=$((score + 80))
            break
        fi
    done
    score=$((score + $(ap_neighbour_count "$score_iface") * 10))
    is_ap_like "$score_iface" && score=$((score + 5))
    [ -d "/sys/class/net/$score_iface/wireless" ] && score=$((score + 5))
    printf '%s\n' "$score"
}

# Link names that could be an access point, for interfaces without a private
# IPv4 address yet.
ap_like_links() {
    "$SCGKEG_IP" -o link show 2>/dev/null | "$SCGKEG_AWK" -F': ' '
        { name = $2; sub(/@.*/, "", name); if (name ~ /^(wlan|ap|softap|swlan|tether|rndis|usb|bnep|bt-pan|br|eth)/) print name }'
}

# Selection: the upstream and any cellular link are excluded first, then every
# remaining candidate is scored on evidence. No interface name is read from any
# setting: the choice is made again on every call.
select_iface() {
    upstream=$(default_route_iface 2>/dev/null || true)

    candidates=""
    for iface in $(private_ipv4_ifaces 2>/dev/null || true) $(ap_like_links 2>/dev/null || true); do
        [ -n "$iface" ] || continue
        case " $candidates " in *" $iface "*) continue ;; esac
        candidates="$candidates $iface"
    done

    best=""
    best_score=-1
    for iface in $candidates; do
        [ "$iface" = "$upstream" ] && continue
        is_cellular_iface "$iface" && continue
        scgkeg_iface_exists "$iface" || continue
        is_station_iface "$iface" && continue
        score=$(ap_score "$iface" 2>/dev/null || printf 0)
        scgkeg_valid_uint "$score" || score=0
        if [ "$score" -gt "$best_score" ]; then
            best="$iface"
            best_score="$score"
        fi
    done
    if [ -n "$best" ]; then
        printf '%s\n' "$best"
        return 0
    fi

    # Nothing scored at all: fall back to the well-known hotspot names, still
    # excluding the upstream and cellular links.
    for iface in wlan1 ap0 softap0 softap swlan0 tether0 br0 wlan2; do
        [ "$iface" = "$upstream" ] && continue
        is_cellular_iface "$iface" && continue
        is_station_iface "$iface" && continue
        if scgkeg_iface_exists "$iface"; then
            printf '%s\n' "$iface"
            return 0
        fi
    done
    return 1
}

# Every candidate with its score, for the diagnostic bundle.
explain() {
    upstream=$(default_route_iface 2>/dev/null || printf '<none>')
    printf 'Upstream: %s\n' "$upstream"
    printf 'Gateway: %s\n' "$(upstream_gateway 2>/dev/null || printf '<none>')"
    for iface in $(private_ipv4_ifaces 2>/dev/null || true) $(ap_like_links 2>/dev/null || true); do
        [ -n "$iface" ] || continue
        if [ "$iface" = "$upstream" ]; then
            printf '%s: excluded (upstream)\n' "$iface"
            continue
        fi
        if is_cellular_iface "$iface"; then
            printf '%s: excluded (cellular)\n' "$iface"
            continue
        fi
        if is_station_iface "$iface"; then
            printf '%s: excluded (station: iw type %s)\n' "$iface" "$(iw_type "$iface" 2>/dev/null || printf '-')"
            continue
        fi
        printf '%s: score=%s neighbours=%s\n' "$iface" \
            "$(ap_score "$iface" 2>/dev/null || printf 0)" "$(ap_neighbour_count "$iface" 2>/dev/null || printf 0)"
    done
    printf 'Selected: %s\n' "$(select_iface 2>/dev/null || printf '<none>')"
}

# One record per neighbour: ip|mac|state|iface|family
# Entries without a usable lladdr (FAILED / INCOMPLETE) are not clients and are
# dropped instead of being shown as devices.
# Clients are neighbours of the access point that sit in its own network. The
# upstream gateway and the interface's own addresses are excluded: on a phone
# that is both a station and an access point, the router shows up as a
# neighbour of the station link and used to be listed as a client.
collect_clients() {
    iface="$1"
    output="$2"
    : > "$output" || return 1
    gateway=$(upstream_gateway 2>/dev/null || true)
    own=$(iface_addresses "$iface" 2>/dev/null | "$SCGKEG_TR" '\n' ' ')

    # A client is a private address seen on the access point. The upstream
    # gateway is excluded by address, and the interface's own addresses are
    # excluded too: on a phone that is both a station and an access point the
    # router shows up as a neighbour and used to be listed as a client.
    "$SCGKEG_IP" neigh show dev "$iface" 2>/dev/null | "$SCGKEG_AWK" \
        -v ifc="$iface" -v own="$own" -v gw="$gateway" '
        function is_private(a,   o) {
            split(a, o, "[.]")
            if (o[1] == "10") return 1
            if (o[1] == "172" && o[2] + 0 >= 16 && o[2] + 0 <= 31) return 1
            if (o[1] == "192" && o[2] == "168") return 1
            if (o[1] == "169" && o[2] == "254") return 1
            return 0
        }
        /lladdr/ {
            addr = $1
            mac = "-"
            state = $NF
            for (i = 2; i < NF; i++) if ($i == "lladdr") mac = $(i + 1)
            if (mac == "-" || mac == "00:00:00:00:00:00") next
            if (state == "FAILED" || state == "INCOMPLETE") next
            if (gw != "" && addr == gw) next
            m = split(own, ownlist, " ")
            for (i = 1; i <= m; i++) if (addr == ownlist[i]) next
            if (addr !~ /:/ && !is_private(addr)) next
            print addr "|" mac "|" state "|" ifc "|" ((addr ~ /:/) ? "ipv6" : "ipv4")
        }' >> "$output" 2>/dev/null || true

    # IPv4-only ARP fallback for devices whose neighbour table is empty.
    if [ ! -s "$output" ] && [ -r /proc/net/arp ]; then
        "$SCGKEG_AWK" -v ifc="$iface" -v gw="$gateway" '
            NR > 1 && $6 == ifc && $4 != "00:00:00:00:00:00" && $4 != "-" && $1 != gw {
                print $1 "|" $4 "|ARP|" ifc "|ipv4"
            }' /proc/net/arp >> "$output" 2>/dev/null || true
    fi

    if [ -s "$output" ]; then
        "$SCGKEG_AWK" -F'|' '!seen[$1 FS $2]++' "$output" > "${output}.dedup" 2>/dev/null && \
            "$SCGKEG_MV" -f "${output}.dedup" "$output" 2>/dev/null || true
    fi
    return 0
}

# Older versions listed the upstream router as a device. Drop that record so it
# does not sit in the device list or take a policy.
purge_gateway_record() {
    gw=$(upstream_gateway 2>/dev/null || true)
    [ -n "$gw" ] || return 0
    devfile="$SCGKEG_DATA_DIR/devices.conf"
    [ -f "$devfile" ] || return 0
    "$SCGKEG_GREP" -q "|$gw|" "$devfile" 2>/dev/null || return 0
    "$SCGKEG_GREP" -vF "|$gw|" "$devfile" > "$devfile.new" 2>/dev/null || true
    "$SCGKEG_MV" -f "$devfile.new" "$devfile" 2>/dev/null || return 0
    scgkeg_log "removed the upstream router $gw from the device list"
}

reconcile() {
    if iface=$(select_iface 2>/dev/null); then
        printf '0\n' > "$MISS_FILE" 2>/dev/null || true
    else
        misses=$(scgkeg_trim "$("$SCGKEG_CAT" "$MISS_FILE" 2>/dev/null || printf 0)")
        scgkeg_valid_uint "$misses" || misses=0
        misses=$((misses + 1))
        printf '%s\n' "$misses" > "$MISS_FILE" 2>/dev/null || true
        # One empty read is normal right after boot. Keep the last choice and
        # the applied policy for a few cycles instead of clearing everything on
        # the first miss.
        if [ "$misses" -le "$SCGKEG_AP_GRACE_CYCLES" ]; then
            [ "$misses" -eq 1 ] && \
                scgkeg_log "no access point this cycle; keeping the last choice for up to $SCGKEG_AP_GRACE_CYCLES cycles"
            return 1
        else
            "$SCGKEG_RM" -f "$ACTIVE_IFACE_FILE" "$CLIENTS_FILE" 2>/dev/null || true
            scgkeg_warn "no hotspot interface detected"
            return 1
        fi
    fi

    if ! scgkeg_valid_iface "$iface"; then
        scgkeg_error "interface validation failed"
        return 1
    fi

    previous=$(scgkeg_trim "$("$SCGKEG_CAT" "$ACTIVE_IFACE_FILE" 2>/dev/null || true)")
    printf '%s\n' "$iface" > "${ACTIVE_IFACE_FILE}.new" || return 1
    "$SCGKEG_MV" -f "${ACTIVE_IFACE_FILE}.new" "$ACTIVE_IFACE_FILE" 2>/dev/null || return 1
    "$SCGKEG_CHMOD" 0600 "$ACTIVE_IFACE_FILE" 2>/dev/null || true
    # A new interface (or the first record) is a new hotspot session: note
    # when it started, so offload.sh can say whether the guard was set
    # before or after the hotspot came up.
    if [ "$previous" != "$iface" ] || [ ! -f "$HOTSPOT_STARTED_FILE" ]; then
        printf '%s\n' "$(scgkeg_now)" > "${HOTSPOT_STARTED_FILE}.new" 2>/dev/null && \
            "$SCGKEG_MV" -f "${HOTSPOT_STARTED_FILE}.new" "$HOTSPOT_STARTED_FILE" 2>/dev/null || true
        "$SCGKEG_CHMOD" 0600 "$HOTSPOT_STARTED_FILE" 2>/dev/null || true
    fi

    collect_clients "$iface" "$DISCOVERY_TMP" || {
        "$SCGKEG_RM" -f "$DISCOVERY_TMP" 2>/dev/null || true
        return 1
    }
    "$SCGKEG_MV" -f "$DISCOVERY_TMP" "$CLIENTS_FILE" 2>/dev/null || return 1
    "$SCGKEG_CHMOD" 0600 "$CLIENTS_FILE" 2>/dev/null || true

    purge_gateway_record "$iface"
    count=$("$SCGKEG_WC" -l < "$CLIENTS_FILE" 2>/dev/null | "$SCGKEG_TR" -d ' ')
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

# The interface the supervisor last reconciled, from its cache file. One
# `cat`, no detection: the WebUI reads this on every refresh instead of
# re-running the full evidence scan (several `iw` and `ip route table all`
# calls) for an answer that changes only when the hotspot restarts.
active_iface() {
    [ -f "$ACTIVE_IFACE_FILE" ] || return 1
    iface=$(scgkeg_trim "$("$SCGKEG_CAT" "$ACTIVE_IFACE_FILE" 2>/dev/null || true)")
    scgkeg_valid_iface "$iface" || return 1
    printf '%s\n' "$iface"
    return 0
}

show_status() {
    iface=$(select_iface 2>/dev/null || true)
    printf 'Interface: %s\n' "${iface:-<none>}"
    printf 'Upstream (default route): %s\n' "$(default_route_iface 2>/dev/null || printf '<none>')"
    printf 'Upstream gateway: %s\n' "$(upstream_gateway 2>/dev/null || printf '<none>')"
    printf 'Candidates: %s\n' "$(
        for cand in $(private_ipv4_ifaces 2>/dev/null || true); do
            is_cellular_iface "$cand" && continue
            printf '%s=%s ' "$cand" "$(ap_score "$cand" 2>/dev/null || printf 0)"
        done
    )"
    if [ -n "$iface" ]; then
        printf 'Link: %s\n' "$("$SCGKEG_IP" -o link show dev "$iface" 2>/dev/null | "$SCGKEG_SED" -n '1p')"
        collect_clients "$iface" "$DISCOVERY_TMP" 2>/dev/null || true
        # One row per MAC: a phone with both an IPv4 and an IPv6 link-local
        # neighbour entry is one client, not two — the snapshot keeps both
        # rows (the global-IPv6 row is what the unshaped-IPv6 check reads),
        # but the count and the listing here show the device once. The IPv4
        # row wins; a global IPv6 row is kept only when the MAC has no IPv4
        # row, so an IPv6-only client still shows up.
        deduped="${DISCOVERY_TMP}.dedup"
        if "$SCGKEG_AWK" -F'|' '
            { mac = tolower($2); fam = $5
              if (!(mac in seen)) { order[++n] = mac; seen[mac] = 1 }
              if (fam == "ipv4") { row[mac] = $0; has4[mac] = 1 }
              else if (!has4[mac] && row[mac] == "") { row[mac] = $0 }
            }
            END { for (i = 1; i <= n; i++) print row[order[i]] }' \
            "$DISCOVERY_TMP" > "$deduped" 2>/dev/null; then
            printf 'Clients: %s\n' "$("$SCGKEG_WC" -l <"$deduped" 2>/dev/null | "$SCGKEG_TR" -d ' ')"
            "$SCGKEG_CAT" "$deduped" 2>/dev/null || true
            "$SCGKEG_RM" -f "$deduped" "$DISCOVERY_TMP" 2>/dev/null || true
        else
            printf 'Clients: %s\n' "$("$SCGKEG_WC" -l <"$DISCOVERY_TMP" 2>/dev/null | "$SCGKEG_TR" -d ' ')"
            "$SCGKEG_CAT" "$DISCOVERY_TMP" 2>/dev/null || true
            "$SCGKEG_RM" -f "$DISCOVERY_TMP" 2>/dev/null || true
        fi
    fi
}

# Read the upstream once per process; every helper above reuses it instead
# of spawning `ip route` again per candidate.
prime_upstream

case "${1:-reconcile}" in
    explain)
        explain
        ;;
    detect)
        select_iface || exit 1
        ;;
    gateway)
        upstream_gateway || exit 1
        ;;
    active)
        active_iface || exit 1
        ;;
    list)
        iface=$(select_iface) || exit 1
        collect_clients "$iface" "$DISCOVERY_TMP" || exit 1
        "$SCGKEG_CAT" "$DISCOVERY_TMP"
        "$SCGKEG_RM" -f "$DISCOVERY_TMP" 2>/dev/null || true
        ;;
    reconcile)
        reconcile
        ;;
    status)
        show_status
        ;;
    *)
        printf 'Usage: %s {detect|gateway|active|explain|list|reconcile|status}\n' "$0" >&2
        exit 2
        ;;
esac
