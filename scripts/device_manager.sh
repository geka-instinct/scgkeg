#!/system/bin/sh
# SCGKEG — connected-device management
# Author: GEKA (@GEKA_EP)
# Channel: https://t.me/SCGKEG
#
# Commands:
#   refresh                 refresh hotspot discovery and device records
#   list                    print current device records (a pure read: the
#                           supervisor refreshes every cycle and the WebUI
#                           Refresh button refreshes explicitly)
#   apply IP RATE [IFACE]   delegate a per-device QoS policy
#   remove IP               remove the device QoS policy
#   clear                   remove all recorded device policies
#   status                  show the current device database
#
# Device identity is the MAC when the neighbour table reports one and the IP
# otherwise. One physical phone that shows up with both an IPv4 and an IPv6
# neighbour entry stays a single record, and a device that disappears is kept
# as an explicit offline record instead of being silently deleted.
#
# list appends three identity fields to every row: VENDOR, NAME and BADGE.
# VENDOR is the manufacturer from the MAC OUI (scripts/oui.txt) — "Random
# MAC" when the address is locally administered (Android/iOS per-network
# randomization breaks OUI identification, so nothing is guessed) and
# "Unknown" when the prefix is not in the table. NAME is the DHCP hostname
# the client sent (dnsmasq leases), cleaned up; it is only ever a guess at
# the model (e.g. Redmi-Note-12) and never the codename. BADGE is the
# confidence in the identification: confirmed (real MAC, OUI hit), likely
# (a DHCP name, but no certain vendor), unknown (neither).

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
QOS="$ROOTDIR/scripts/qos_engine.sh"
if [ ! -f "$COMMON" ]; then
    printf 'device_manager.sh: common.sh is missing\n' >&2
    exit 1
fi
# shellcheck disable=SC1090
. "$COMMON" || exit 1
scgkeg_init_state || exit 1

CLIENTS_FILE="$SCGKEG_DATA_DIR/clients.snapshot"
DEVICES_FILE="$SCGKEG_DATA_DIR/devices.conf"
# Names the user gave a device, mac|name. The DHCP hostname is a guess: a
# phone called "android-1f2e" is nobody's idea of their sister's phone.
NAMES_FILE="$SCGKEG_DATA_DIR/device.names"
DEVICES_V6_FILE="$SCGKEG_DATA_DIR/devices.v6"
BIND_FILE="$SCGKEG_DATA_DIR/device.bind"
QOS_DEVICES="$SCGKEG_DATA_DIR/qos.devices"
TMP_FILE="$SCGKEG_RUN_DIR/devices.$$"

identity_for() {
    mac="$1"
    ip="$2"
    if [ -n "$mac" ] && [ "$mac" != "-" ]; then
        printf 'mac:%s\n' "$mac"
    else
        printf 'ip:%s\n' "$ip"
    fi
}

# Policy text for an address, read from the QoS engine's own records so the
# device list can never claim a limit that is not installed. A v6-only
# lookup finds the same policy as the v4 lookup: the address belongs to a
# MAC, and the MAC owns the policy.
policy_for() {
    ip="$1"
    case "$ip" in
        *:*)
            [ -f "$CLIENTS_FILE" ] && [ -f "$BIND_FILE" ] || { printf -- '-\n'; return 0; }
            mac=$("$SCGKEG_AWK" -F'|' -v a="$ip" 'tolower($1) == tolower(a) { print tolower($2); exit }' "$CLIENTS_FILE" 2>/dev/null)
            [ -n "$mac" ] || { printf -- '-\n'; return 0; }
            kbps=$("$SCGKEG_AWK" -F'|' -v m="$mac" 'tolower($2) == m && $1 == "down" { print $3; exit }' "$BIND_FILE" 2>/dev/null)
            if [ -n "$kbps" ]; then printf '%skps\n' "$kbps"; else printf -- '-\n'; fi
            return 0
            ;;
    esac
    [ -f "$QOS_DEVICES" ] || { printf -- '-\n'; return 0; }
    kbps=$("$SCGKEG_AWK" -F'|' -v ip="$ip" '$1 == ip { print $2; exit }' "$QOS_DEVICES" 2>/dev/null)
    if [ -n "$kbps" ]; then printf '%skps\n' "$kbps"; else printf -- '-\n'; fi
}

refresh() {
    [ -f "$HOTSPOT" ] || { scgkeg_error "hotspot.sh is missing"; return 1; }
    # The supervisor reconciles just before it calls us; a second pass here is
    # harmless because reconcile is silent while nothing changes.
    scgkeg_run "$HOTSPOT" reconcile >/dev/null 2>&1 || \
        { [ -f "$CLIENTS_FILE" ] || scgkeg_warn "hotspot discovery did not find an active interface"; }
    : > "$TMP_FILE" || return 1
    : > "${TMP_FILE}.v6" || return 1
    now=$(scgkeg_now)

    if [ -f "$CLIENTS_FILE" ]; then
        while IFS='|' read -r ip mac state iface family; do
            [ -n "$ip" ] || continue
            # IPv6 rows do not get a device record of their own — one
            # physical phone with both a v4 and a v6 neighbour entry
            # stays a single record, keyed on its IPv4 address — but
            # the device's current global IPv6 address SET is recorded
            # alongside it in devices.v6 (mac|addr|last_seen, one row
            # per address), so the engine can follow a rotating privacy
            # address instead of assuming one address per device.
            if [ "${family:-ipv4}" = "ipv6" ]; then
                if scgkeg_ipv6_global "$ip" 2>/dev/null; then
                    printf '%s|%s|%s\n' "$(printf '%s' "$mac" | "$SCGKEG_TR" 'A-Z' 'a-z')" \
                        "$(scgkeg_normalise_ipv6 "$ip" 2>/dev/null || printf '%s' "$ip")" \
                        "$now" >> "${TMP_FILE}.v6"
                fi
                continue
            fi
            id=$(identity_for "$mac" "$ip")
            policy=$(policy_for "$ip")
            printf '%s|%s|%s|%s|%s|%s|%s|%s\n' \
                "$id" "$ip" "$mac" "$state" "$iface" "$policy" "-" "$now" >> "$TMP_FILE"
        done < "$CLIENTS_FILE"
    fi

    if [ -s "${TMP_FILE}.v6" ]; then
        "$SCGKEG_AWK" -F'|' '!seen[$1 FS $2]++' "${TMP_FILE}.v6" > "${TMP_FILE}.v6.dedup" 2>/dev/null && \
            "$SCGKEG_MV" -f "${TMP_FILE}.v6.dedup" "${TMP_FILE}.v6" 2>/dev/null || true
        "$SCGKEG_CHMOD" 0600 "${TMP_FILE}.v6" 2>/dev/null || true
        "$SCGKEG_MV" -f "${TMP_FILE}.v6" "$DEVICES_V6_FILE" 2>/dev/null || true
        "$SCGKEG_CHMOD" 0600 "$DEVICES_V6_FILE" 2>/dev/null || true
    else
        "$SCGKEG_RM" -f "${TMP_FILE}.v6" "$DEVICES_V6_FILE" 2>/dev/null || true
    fi

    if [ -f "$DEVICES_FILE" ]; then
        # shellcheck disable=SC2034 # fields are positional
        while IFS='|' read -r oid oip omac ostate oiface opolicy oquota olast; do
            [ -n "$oid" ] || continue
            # Fixed string: an identifier can contain regex characters.
            "$SCGKEG_GREP" -qF "$oid|" "$TMP_FILE" 2>/dev/null && continue
            printf '%s|%s|%s|offline|%s|%s|%s|%s\n' \
                "$oid" "$oip" "$omac" "$oiface" "$(policy_for "$oip")" "${oquota:--}" "$olast" >> "$TMP_FILE"
        done < "$DEVICES_FILE"
    fi

    if [ -s "$TMP_FILE" ]; then
        "$SCGKEG_AWK" -F'|' '!seen[$1]++' "$TMP_FILE" > "${TMP_FILE}.dedup" 2>/dev/null && \
            "$SCGKEG_MV" -f "${TMP_FILE}.dedup" "$TMP_FILE" 2>/dev/null || true
    fi
    "$SCGKEG_CHMOD" 0600 "$TMP_FILE" 2>/dev/null || true
    changed=1
    # last_seen changes every cycle; only a real change is worth a log line.
    if [ -f "$DEVICES_FILE" ] && \
        [ "$("$SCGKEG_AWK" -F'|' -v OFS='|' '{ $8 = ""; print }' "$TMP_FILE" 2>/dev/null)" = "$("$SCGKEG_AWK" -F'|' -v OFS='|' '{ $8 = ""; print }' "$DEVICES_FILE" 2>/dev/null)" ]; then
        changed=0
    fi
    "$SCGKEG_MV" -f "$TMP_FILE" "$DEVICES_FILE" 2>/dev/null || return 1
    "$SCGKEG_CHMOD" 0600 "$DEVICES_FILE" 2>/dev/null || true
    [ "$changed" -eq 0 ] || \
        scgkeg_log "device database refreshed: records=$("$SCGKEG_WC" -l < "$DEVICES_FILE" 2>/dev/null | "$SCGKEG_TR" -d ' ')"
}

# The hotspot DHCP server (dnsmasq) records the hostname each client sent
# with its DHCP request. The leases file moves between Android builds, so
# probe the usual places; SCGKEG_DHCP_LEASES overrides for tests. No file
# means no names — never an error.
dhcp_leases_file() {
    if [ -n "${SCGKEG_DHCP_LEASES:-}" ] && [ -r "$SCGKEG_DHCP_LEASES" ]; then
        printf '%s\n' "$SCGKEG_DHCP_LEASES"
        return 0
    fi
    for cand in /data/misc/dhcp/dnsmasq.leases /data/vendor/wifi/dnsmasq.leases \
                /data/misc/wifi/dnsmasq.leases /data/vendor/dhcp/dnsmasq.leases; do
        if [ -r "$cand" ]; then
            printf '%s\n' "$cand"
            return 0
        fi
    done
    printf '/dev/null\n'
    return 0
}

# TIMER is computed at read time from the absolute expiry, never stored.
list_devices() {
    printf 'ID|IP|MAC|STATE|INTERFACE|POLICY|QUOTA|LAST_SEEN|TIMER|VENDOR|NAME|BADGE\n'
    [ -f "$DEVICES_FILE" ] || return 0
    timers="$SCGKEG_DATA_DIR/timers.conf"
    [ -f "$timers" ] || timers=/dev/null
    oui="$SCGKEG_ROOT/scripts/oui.txt"
    [ -f "$oui" ] || oui=/dev/null
    user_names="$NAMES_FILE"
    [ -f "$user_names" ] || user_names=/dev/null
    leases=$(dhcp_leases_file)
    now=$(scgkeg_now)
    # The timer expiries are read in BEGIN, not as a first input file.
    # The old code fed timers.conf to awk first and told the files apart
    # with FNR==NR; when the timers file is empty or missing, the first
    # file contributes no records, so FNR==NR stays true for every device
    # row and each one is swallowed as a "timers" record — `list` printed
    # only its header while a record existed (seen on-device 20:38/20:55,
    # where no timers.conf existed). The array is named `expiry`, not
    # `exp`: exp() is awk's builtin exponential function, so `exp[...]`
    # is a syntax error in strict awks and the whole program printed
    # nothing (its stderr was discarded here).
    # The OUI table and the DHCP leases are read the same way, in BEGIN,
    # so the whole listing is one awk pass with no per-row process spawns.
    "$SCGKEG_AWK" -F'|' -v OFS='|' -v now="$now" -v timers="$timers" -v oui="$oui" -v leases="$leases" -v given="$user_names" '
        BEGIN {
            while ((getline line < timers) > 0) {
                n = split(line, f, "[|]")
                if (n >= 3 && f[1] == "device") expiry[f[2]] = f[3]
            }
            close(timers)
            while ((getline line < oui) > 0) {
                if (line ~ /^#/ || line == "") continue
                n = split(line, f, " ")
                if (n >= 2) vendor[f[1]] = f[2]
            }
            close(oui)
            # dnsmasq leases: expiry mac ip hostname client-id
            while ((getline line < leases) > 0) {
                n = split(line, f, " ")
                if (n >= 4 && f[4] != "*" && f[4] != "") names[tolower(f[2])] = f[4]
            }
            close(leases)
            # The name the user gave this device. Read after the leases so it
            # wins: a hostname is what the phone called itself, this is what
            # the owner calls it.
            while ((getline line < given) > 0) {
                n = split(line, f, "[|]")
                if (n >= 2 && f[1] != "") chosen[tolower(f[1])] = f[2]
            }
            close(given)
        }
        {
            t = "-"
            if ($2 in expiry) {
                r = expiry[$2] - now; if (r < 0) r = 0
                if (r >= 3600) t = sprintf("%dh%02dm", r / 3600, (r % 3600) / 60)
                else if (r >= 60) t = sprintf("%dm%02ds", r / 60, r % 60)
                else t = r "s"
            }
            mac = tolower($3)
            # Locally-administered bit: the second hex digit of the first
            # octet is 2, 6, a or e. Such a MAC is randomized per network,
            # so its OUI says nothing about the maker.
            c = substr(mac, 2, 1)
            random = (c == "2" || c == "6" || c == "a" || c == "e")
            v = vendor[toupper(substr(mac, 1, 8))]
            name = (mac in chosen) ? chosen[mac] : names[mac]
            gsub(/[^A-Za-z0-9 ._-]/, "", name)
            gsub(/[-_]/, " ", name)
            gsub(/  +/, " ", name)
            sub(/^ /, "", name); sub(/ $/, "", name)
            if (length(name) > 24) name = substr(name, 1, 24)
            if (random) {
                shown = "Random MAC"
                badge = (name != "" ? "likely" : "unknown")
            } else if (v != "") {
                shown = v
                badge = "confirmed"
            } else {
                shown = "Unknown"
                badge = (name != "" ? "likely" : "unknown")
            }
            print $0, t, shown, name, badge
        }' "$DEVICES_FILE" 2>/dev/null || true
}

# A name the user chose for a device. Kept apart from devices.conf, which the
# discovery refresh rewrites: a name typed once must survive every refresh.
normalise_mac() {
    printf '%s' "${1:-}" | "$SCGKEG_TR" 'A-Z' 'a-z'
}

valid_mac() {
    case "${1:-}" in
        [0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]) return 0 ;;
        *) return 1 ;;
    esac
}

# Letters, digits, spaces and the three separators a person actually types.
# Everything else is dropped rather than escaped: this string ends up in a
# listing and in the page, and a name that needs escaping is a name that will
# be shown wrong somewhere.
clean_name() {
    printf '%s' "${1:-}" | "$SCGKEG_TR" -d '|<>&$`;"\\' | "$SCGKEG_CUT" -c1-24
}

write_names() {
    # write_names MAC NAME: replace or add one entry, atomically.
    mac=$1
    name=$2
    tmp="$NAMES_FILE.new.$$"
    {
        [ -f "$NAMES_FILE" ] || : > "$NAMES_FILE"
        "$SCGKEG_AWK" -F'|' -v mac="$mac" 'tolower($1) != mac' "$NAMES_FILE"
        [ -z "$name" ] || printf '%s|%s\n' "$mac" "$name"
    } > "$tmp" 2>/dev/null || { "$SCGKEG_RM" -f "$tmp"; return 1; }
    "$SCGKEG_CHMOD" 0600 "$tmp" 2>/dev/null || true
    "$SCGKEG_MV" -f "$tmp" "$NAMES_FILE" 2>/dev/null || { "$SCGKEG_RM" -f "$tmp"; return 1; }
    return 0
}

name_device() {
    mac=$(normalise_mac "${1:-}")
    valid_mac "$mac" || { printf 'Usage: %s name MAC [NAME]\n' "$0" >&2; return 2; }
    name=$(clean_name "${2:-}")
    write_names "$mac" "$name" || return 1
    if [ -z "$name" ]; then
        scgkeg_log "device name cleared: $mac"
        scgkeg_audit device.unname "$mac"
        printf 'Cleared the name for %s\n' "$mac"
    else
        scgkeg_log "device named: $mac as $name"
        scgkeg_audit device.name "$mac $name"
        printf 'Named %s: %s\n' "$mac" "$name"
    fi
}

list_names() {
    [ -f "$NAMES_FILE" ] || return 0
    "$SCGKEG_CAT" "$NAMES_FILE" 2>/dev/null || true
}

apply_policy() {
    ip="$1"
    rate="$2"
    iface="$3"
    [ -n "$ip" ] && [ -n "$rate" ] || { printf 'Usage: %s apply IP RATE [IFACE]\n' "$0" >&2; return 2; }
    [ -f "$QOS" ] || { scgkeg_error "qos_engine.sh is missing"; return 1; }
    scgkeg_run "$QOS" apply-device "$ip" "$rate" "$iface" || return 1
    refresh >/dev/null 2>&1 || true
    return 0
}

remove_policy() {
    ip="$1"
    [ -n "$ip" ] || { printf 'Usage: %s remove IP\n' "$0" >&2; return 2; }
    [ -f "$QOS" ] || { scgkeg_error "qos_engine.sh is missing"; return 1; }
    scgkeg_run "$QOS" remove-device "$ip" || return 1
    refresh >/dev/null 2>&1 || true
    return 0
}

clear_policies() {
    [ -f "$QOS_DEVICES" ] || return 0
    # shellcheck disable=SC2034 # fields are positional
    while IFS='|' read -r dip dkbps dclass dif dts; do
        [ -n "$dip" ] || continue
        scgkeg_run "$QOS" remove-device "$dip" >/dev/null 2>&1 || true
    done < "$QOS_DEVICES"
    "$SCGKEG_RM" -f "$QOS_DEVICES" 2>/dev/null || true
    refresh >/dev/null 2>&1 || true
    scgkeg_log "all recorded device policies cleared"
    return 0
}

case "${1:-status}" in
    refresh) refresh ;;
    # list is a pure read. It used to refresh first, which ran a full hotspot
    # reconcile on every call — and the WebUI called list right after an
    # apply that had already refreshed, and refreshDevices() refreshed again
    # on top. One device-tab Apply paid for three reconciles. The supervisor
    # refreshes the records every cycle and the WebUI Refresh button refreshes
    # explicitly, so a list at most one cycle old is the right price.
    list) list_devices ;;
    apply) apply_policy "${2:-}" "${3:-}" "${4:-}" ;;
    remove) remove_policy "${2:-}" ;;
    clear) clear_policies ;;
    name) name_device "${2:-}" "${3:-}" ;;
    names) list_names ;;
    status) list_devices ;;
    *)
        printf 'Usage: %s {refresh|list|apply IP RATE [IFACE]|remove IP|clear|name MAC [NAME]|names|status}\n' "$0" >&2
        exit 2
        ;;
esac
