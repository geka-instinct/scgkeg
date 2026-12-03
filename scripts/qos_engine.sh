#!/system/bin/sh
# SCGKEG — ownership-aware Linux traffic-control engine
# Author: GEKA (@GEKA_EP)
# Channel: https://t.me/SCGKEG
#
# Commands:
#   capabilities               print tc capability facts as KEY=VALUE
#   apply-global RATE [IFACE]  apply a global policy (htb when available)
#   clear-global               remove only SCGKEG-owned global state
#   apply-device IP RATE [IF]  apply a per-device class and filter
#   remove-device IP           remove a recorded per-device class
#   apply-global-up RATE [IF]  police upload traffic on the ingress of IF
#   clear-global-up            remove only SCGKEG-owned ingress policing
#   apply-device-up IP RATE    police one device's upload traffic
#   remove-device-up IP        remove a recorded per-device upload filter
#   reconcile                  re-apply saved policy only when it drifted
#   cleanup                    remove recorded SCGKEG-owned rules
#   status                     show verified qdisc/class state
#
# Hierarchy (iproute2 tc):
#   root 1: htb default 10
#     1:10        global limit (everything without its own class)
#     1:1xx       per-device limits, matched by u32 on destination IPv4
#
# When only BusyBox tc is available there is no htb/u32 support, so the engine
# installs a TBF root for the global limit and refuses per-device shaping with
# an explicit diagnostic instead of pretending it worked.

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
    printf 'qos_engine.sh: common.sh is missing\n' >&2
    exit 1
fi
# shellcheck disable=SC1090
. "$COMMON" || exit 1

# Everything this engine writes stays root-only. Without this the daemon's
# inherited umask left qos.error (tc stderr, interface and address names)
# world-readable at 0666.
umask 077

scgkeg_init_state || exit 1

POLICY_FILE="$SCGKEG_DATA_DIR/global.conf"
DEVICE_FILE="$SCGKEG_DATA_DIR/qos.devices"
OWNER_FILE="$SCGKEG_DATA_DIR/qos.owner"
ERROR_FILE="$SCGKEG_DATA_DIR/qos.error"
OWNER_UP_FILE="$SCGKEG_DATA_DIR/qos.owner.up"
POLICY_UP_FILE="$SCGKEG_DATA_DIR/global.up.conf"
DEVICE_UP_FILE="$SCGKEG_DATA_DIR/qos.devices.up"

write_error() {
    printf '%s\n' "$*" >&2
    printf '%s\n' "$*" > "${ERROR_FILE}.new" 2>/dev/null || true
    "$SCGKEG_MV" -f "${ERROR_FILE}.new" "$ERROR_FILE" 2>/dev/null || true
    scgkeg_error "$*"
}

clear_error() {
    "$SCGKEG_RM" -f "$ERROR_FILE" 2>/dev/null || true
}

capabilities() {
    if scgkeg_tc_resolve; then tc_ok=1; else tc_ok=0; fi
    printf 'tc_available=%s\n' "$tc_ok"
    printf 'tc_command=%s\n' "${SCGKEG_TC_CMD:-none}"
    printf 'tc_kind=%s\n' "${SCGKEG_TC_KIND:-none}"
    printf 'tc_htb=%s\n' "${SCGKEG_TC_HTB:-0}"
    printf 'ip_command=%s\n' "$SCGKEG_IP"
    printf 'ip_available=%s\n' "$(scgkeg_cmd_usable "$SCGKEG_IP" && printf 1 || printf 0)"
    printf 'tc_clsact=%s\n' "$(scgkeg_tc qdisc show 2>/dev/null | "$SCGKEG_GREP" -q 'clsact' && printf 1 || printf 0)"
    printf 'root_handle=%s\n' "$SCGKEG_ROOT_HANDLE"
    printf 'global_class=1:%s\n' "$SCGKEG_GLOBAL_CLASS"
    printf 'tc_ingress=%s\n' "$SCGKEG_TC_HTB"
    printf 'upload_mode=ingress-police\n'
}

require_tc() {
    scgkeg_require_root || return 1
    if ! scgkeg_tc_resolve; then
        write_error "no traffic-control binary found (no bundled bin/tc, no /system/bin/tc, no busybox tc applet)"
        return 1
    fi
    if ! scgkeg_tc_ready; then
        write_error "tc is present but not usable: $SCGKEG_TC_CMD"
        return 1
    fi
    if ! scgkeg_cmd_usable "$SCGKEG_IP"; then
        write_error "ip is missing or not executable: $SCGKEG_IP"
        return 1
    fi
    return 0
}

iface_from_state() {
    if [ -f "$SCGKEG_RUN_DIR/active_iface" ]; then
        iface=$(scgkeg_trim "$("$SCGKEG_CAT" "$SCGKEG_RUN_DIR/active_iface" 2>/dev/null)")
        if scgkeg_iface_exists "$iface"; then
            printf '%s\n' "$iface"
            return 0
        fi
    fi
    hotspot="$ROOTDIR/scripts/hotspot.sh"
    if [ -f "$hotspot" ]; then
        iface=$(scgkeg_run "$hotspot" detect 2>/dev/null || true)
        if scgkeg_iface_exists "$iface"; then
            printf '%s\n' "$iface"
            return 0
        fi
    fi
    return 1
}

owner_iface() {
    [ -f "$OWNER_FILE" ] || return 1
    scgkeg_get_config "$OWNER_FILE" iface
}

# True when the root qdisc on the interface is the one this module installed:
# recorded interface, recorded handle and recorded kind all match reality.
is_owned_root() {
    iface="$1"
    [ -n "$iface" ] || return 1
    [ -f "$OWNER_FILE" ] || return 1
    recorded_iface=$(scgkeg_get_config "$OWNER_FILE" iface 2>/dev/null || true)
    recorded_kind=$(scgkeg_get_config "$OWNER_FILE" kind 2>/dev/null || true)
    recorded_handle=$(scgkeg_get_config "$OWNER_FILE" root 2>/dev/null || true)
    [ "$recorded_iface" = "$iface" ] || return 1
    current_kind=$(scgkeg_root_qdisc_kind "$iface" 2>/dev/null || true)
    current_handle=$(scgkeg_root_handle "$iface" 2>/dev/null || true)
    [ "$current_kind" = "$recorded_kind" ] || return 1
    [ "$current_handle" = "$recorded_handle" ] || return 1
    return 0
}

save_owner() {
    iface="$1"
    kind="$2"
    scgkeg_atomic_write "$OWNER_FILE" "iface=$iface
root=$SCGKEG_ROOT_HANDLE
kind=$kind"
}

allow_foreign_replace() {
    settings="$SCGKEG_CONFIG_DIR/settings.conf"
    [ -f "$settings" ] || return 1
    [ "$(scgkeg_get_config "$settings" allow_replace_foreign 2>/dev/null)" = "1" ]
}

# Refuse to touch a qdisc that is neither a kernel/Android default nor ours.
root_replaceable() {
    iface="$1"
    kind="$2"
    [ -n "$kind" ] || return 0
    scgkeg_is_default_qdisc "$kind" && return 0
    is_owned_root "$iface" && return 0
    allow_foreign_replace && return 0
    return 1
}

state_matches() {
    iface="$1"
    kbps="$2"
    kind=$(scgkeg_root_qdisc_kind "$iface" 2>/dev/null || true)
    case "$kind" in
        htb)
            scgkeg_tc class show dev "$iface" 2>/dev/null | \
                "$SCGKEG_GREP" -qi "1:$SCGKEG_GLOBAL_CLASS .*rate ${kbps}Kbit" && return 0
            return 1
            ;;
        tbf)
            scgkeg_tc qdisc show dev "$iface" 2>/dev/null | \
                "$SCGKEG_GREP" -qi "qdisc tbf .*rate ${kbps}Kbit" && return 0
            return 1
            ;;
    esac
    return 1
}

# Android puts a multiqueue root (mq/mqprio) on Wi-Fi interfaces, and the
# kernel refuses to modify one in place: "Exclusivity flag on, cannot modify".
# Anything that wants the root has to delete it first.
clear_exclusive_root() {
    iface="$1"
    kind=$(scgkeg_root_qdisc_kind "$iface" 2>/dev/null || true)
    case "$kind" in
        mq|mqprio) scgkeg_tc qdisc del dev "$iface" root 2>/dev/null || true ;;
    esac
}

apply_root_htb() {
    iface="$1"
    kbps="$2"
    kind=$(scgkeg_root_qdisc_kind "$iface" 2>/dev/null || true)
    if [ "$kind" != "htb" ]; then
        # A multiqueue root (mq/mqprio, what Android puts on Wi-Fi interfaces)
        # cannot be replaced in place: the kernel answers "Exclusivity flag on,
        # cannot modify". Remove it first; netd recreates one if it still wants
        # one, and the module's own root is what carries the policy.
        clear_exclusive_root "$iface"
        if ! scgkeg_tc qdisc replace dev "$iface" root handle "$SCGKEG_ROOT_HANDLE" htb \
            default "$SCGKEG_GLOBAL_CLASS" 2>"$ERROR_FILE"; then
            # Second attempt after clearing the root: some drivers only accept
            # a fresh add once the old root is gone.
            scgkeg_tc qdisc del dev "$iface" root 2>/dev/null || true
            scgkeg_tc qdisc add dev "$iface" root handle "$SCGKEG_ROOT_HANDLE" htb \
                default "$SCGKEG_GLOBAL_CLASS" 2>"$ERROR_FILE" || {
                write_error "failed to install htb root on $iface: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
                return 1
            }
        fi
        installed=$(scgkeg_root_qdisc_kind "$iface" 2>/dev/null || true)
        if [ "$installed" != "htb" ]; then
            write_error "verification failed: root qdisc on $iface is ${installed:-unknown}, expected htb"
            return 1
        fi
    fi
    scgkeg_tc class replace dev "$iface" parent "$SCGKEG_ROOT_HANDLE" \
        classid "1:$SCGKEG_GLOBAL_CLASS" htb rate "${kbps}kbit" ceil "${kbps}kbit" \
        2>"$ERROR_FILE" || {
        write_error "failed to install global htb class on $iface: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
        return 1
    }
    if ! scgkeg_tc class show dev "$iface" 2>/dev/null | \
        "$SCGKEG_GREP" -qi "1:$SCGKEG_GLOBAL_CLASS .*rate ${kbps}Kbit"; then
        write_error "verification failed: global class on $iface does not show ${kbps}kbit"
        return 1
    fi
    return 0
}

apply_root_tbf() {
    iface="$1"
    kbps="$2"
    burst=$(scgkeg_burst_bytes "$kbps")
    clear_exclusive_root "$iface"
    scgkeg_tc qdisc replace dev "$iface" root handle "$SCGKEG_ROOT_HANDLE" tbf \
        rate "${kbps}kbit" burst "$burst" latency 200ms 2>"$ERROR_FILE" || {
        write_error "failed to install tbf root on $iface: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
        return 1
    }
    if ! scgkeg_tc qdisc show dev "$iface" 2>/dev/null | \
        "$SCGKEG_GREP" -qi "qdisc tbf .*rate ${kbps}Kbit"; then
        write_error "verification failed: tbf root on $iface does not show ${kbps}kbit"
        return 1
    fi
    return 0
}

apply_global() {
    rate="$1"
    iface="${2:-$(iface_from_state 2>/dev/null || true)}"
    [ -n "$iface" ] || { write_error "no hotspot interface available"; return 1; }
    scgkeg_iface_exists "$iface" || { write_error "interface does not exist: $iface"; return 1; }
    kbps=$(scgkeg_rate_kbps "$rate") || { write_error "invalid rate: $rate"; return 1; }
    require_tc || return 1

    current_kind=$(scgkeg_root_qdisc_kind "$iface" 2>/dev/null || true)
    if ! root_replaceable "$iface" "$current_kind"; then
        write_error "refusing to replace foreign root qdisc on $iface (kind=${current_kind:-unknown}); remove it manually or set allow_replace_foreign=1"
        return 1
    fi

    previous=$(owner_iface 2>/dev/null || true)
    if [ -n "$previous" ] && [ "$previous" != "$iface" ] && is_owned_root "$previous"; then
        scgkeg_tc qdisc del dev "$previous" root 2>/dev/null || true
        scgkeg_log "removed SCGKEG qdisc from previous interface $previous"
    fi

    if [ "$SCGKEG_TC_HTB" = "1" ]; then
        apply_root_htb "$iface" "$kbps" || return 1
        mode=global-htb
        save_owner "$iface" htb || { write_error "could not save QoS ownership state"; return 1; }
        reapply_devices "$iface"
    else
        apply_root_tbf "$iface" "$kbps" || return 1
        mode=global-tbf
        save_owner "$iface" tbf || { write_error "could not save QoS ownership state"; return 1; }
    fi

    scgkeg_atomic_write "$POLICY_FILE" "LIMIT_KPS=$kbps
LIMIT_KBIT=${kbps}kbit
IFACE=$iface
MODE=$mode
TS=$(scgkeg_now)" || return 1
    clear_error
    scgkeg_log "global QoS applied: iface=$iface rate=${kbps}kps mode=$mode"
    printf 'Applied global limit: %skbit/s on %s (%s)\n' "$kbps" "$iface" "$mode"
    return 0
}

clear_global() {
    [ -f "$OWNER_FILE" ] || { "$SCGKEG_RM" -f "$POLICY_FILE" 2>/dev/null; return 0; }
    iface=$(owner_iface 2>/dev/null || true)
    if [ -n "$iface" ] && is_owned_root "$iface" && scgkeg_iface_exists "$iface"; then
        scgkeg_tc qdisc del dev "$iface" root 2>/dev/null || {
            write_error "failed to remove SCGKEG root qdisc from $iface"
            return 1
        }
        scgkeg_log "global QoS removed: iface=$iface"
    fi
    "$SCGKEG_RM" -f "$OWNER_FILE" "$POLICY_FILE" "$DEVICE_FILE" "$ERROR_FILE" 2>/dev/null || true
    return 0
}

# --- Upload (ingress) policing -------------------------------------------
# Download shaping is egress on the hotspot interface. Upload from a connected
# device arrives on that interface's ingress, where the kernel cannot queue and
# schedule, so it is policed instead: traffic above the rate is dropped. Drops
# are counted by the kernel and visible in `tc -s filter show`.
#
#   ingress qdisc ffff:
#     prio 10..99   per-device police filters, matched on source IPv4
#     prio 999      catch-all police filter for everything else

ingress_iface_from_state() {
    if [ -f "$OWNER_UP_FILE" ]; then
        recorded=$(scgkeg_get_config "$OWNER_UP_FILE" iface 2>/dev/null || true)
        if [ -n "$recorded" ] && scgkeg_iface_exists "$recorded"; then
            printf '%s\n' "$recorded"
            return 0
        fi
    fi
    iface_from_state
}

# Android attaches a clsact qdisc (also handle ffff:) to Wi-Fi interfaces. It
# provides the same ingress hook, so its presence means "an ingress hook already
# exists" and the module must attach filters to it instead of adding one.
ingress_present() {
    iface="${1:-}"
    scgkeg_valid_iface "$iface" || return 1
    scgkeg_tc qdisc show dev "$iface" 2>/dev/null | "$SCGKEG_GREP" -Eq 'qdisc (ingress|clsact)'
}

# clsact is Android's, not ours: it is shared with netd and must never be
# deleted by this module.
ingress_shared() {
    iface="${1:-}"
    scgkeg_valid_iface "$iface" || return 1
    scgkeg_tc qdisc show dev "$iface" 2>/dev/null | "$SCGKEG_GREP" -q 'qdisc clsact'
}

# The police action and u32 match exist only in iproute2; BusyBox tc cannot do
# either, so refuse with a diagnostic rather than installing nothing.
require_ingress_tc() {
    if [ "$SCGKEG_TC_HTB" != "1" ]; then
        write_error "upload limits need iproute2 tc (u32 match plus the police action); current tc is $SCGKEG_TC_KIND ($SCGKEG_TC_CMD)"
        return 1
    fi
    return 0
}

ingress_ensure_qdisc() {
    iface="$1"
    if ingress_present "$iface"; then
        ingress_shared "$iface" && printf 'Using the clsact ingress hook already on %s\n' "$iface" >&2
        return 0
    fi
    scgkeg_tc qdisc add dev "$iface" handle "$SCGKEG_INGRESS_HANDLE" ingress 2>"$ERROR_FILE" || {
        write_error "failed to add ingress qdisc on $iface: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
        return 1
    }
    if ! ingress_present "$iface"; then
        write_error "verification failed: no ingress qdisc on $iface"
        return 1
    fi
    return 0
}

save_owner_up() {
    iface="$1"
    scgkeg_atomic_write "$OWNER_UP_FILE" "iface=$iface
root=$SCGKEG_INGRESS_HANDLE
kind=ingress"
}

# tc prints the filter slot as "pref" and the police rate as e.g. "512Kbit";
# accept either spelling of the slot so this survives iproute2 wording changes.
ingress_global_matches() {
    iface="$1"
    kbps="$2"
    listing=$(scgkeg_tc filter show dev "$iface" parent "$SCGKEG_INGRESS_HANDLE" 2>/dev/null || true)
    [ -n "$listing" ] || return 1
    printf '%s\n' "$listing" | "$SCGKEG_GREP" -Eqi "police rate ${kbps}Kbit" || return 1
    printf '%s\n' "$listing" | "$SCGKEG_GREP" -Eqi "(pref|prio)[[:space:]]+$SCGKEG_INGRESS_GLOBAL_PRIO([[:space:]]|$)" || return 1
    return 0
}

apply_global_up() {
    rate="$1"
    iface="${2:-$(ingress_iface_from_state 2>/dev/null || true)}"
    [ -n "$iface" ] || { write_error "no hotspot interface available"; return 1; }
    scgkeg_iface_exists "$iface" || { write_error "interface does not exist: $iface"; return 1; }
    kbps=$(scgkeg_rate_kbps "$rate") || { write_error "invalid rate: $rate"; return 1; }
    require_tc || return 1
    require_ingress_tc || return 1
    ingress_ensure_qdisc "$iface" || return 1

    burst=$(scgkeg_burst_bytes "$kbps")
    scgkeg_tc filter replace dev "$iface" parent "$SCGKEG_INGRESS_HANDLE" protocol ip \
        prio "$SCGKEG_INGRESS_GLOBAL_PRIO" u32 match u32 0 0 \
        police rate "${kbps}kbit" burst "$burst" drop flowid :1 2>"$ERROR_FILE" || {
        write_error "failed to install upload police filter on $iface: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
        return 1
    }
    if ! ingress_global_matches "$iface" "$kbps"; then
        write_error "verification failed: upload police filter on $iface does not show ${kbps}kbit"
        return 1
    fi

    save_owner_up "$iface" || { write_error "could not save upload ownership state"; return 1; }
    scgkeg_atomic_write "$POLICY_UP_FILE" "LIMIT_KPS=$kbps
LIMIT_KBIT=${kbps}kbit
IFACE=$iface
MODE=ingress-police
TS=$(scgkeg_now)" || return 1
    clear_error
    scgkeg_log "upload policy applied: iface=$iface rate=${kbps}kps mode=ingress-police"
    printf 'Applied upload limit: %skbit/s on %s (ingress policing, excess dropped)\n' "$kbps" "$iface"
    return 0
}

clear_global_up() {
    iface=$(scgkeg_get_config "$OWNER_UP_FILE" iface 2>/dev/null || true)
    if [ -n "$iface" ] && scgkeg_iface_exists "$iface" && ingress_present "$iface"; then
        if ingress_shared "$iface"; then
            # clsact belongs to Android; removing it would break netd's own
            # filters. The module's police filters are already gone.
            scgkeg_log "upload policy removed: iface=$iface (clsact left in place)"
        else
            scgkeg_tc qdisc del dev "$iface" ingress 2>/dev/null || {
                write_error "failed to remove ingress qdisc from $iface"
                return 1
            }
            scgkeg_log "upload policy removed: iface=$iface"
        fi
    fi
    "$SCGKEG_RM" -f "$OWNER_UP_FILE" "$POLICY_UP_FILE" "$DEVICE_UP_FILE" 2>/dev/null || true
    return 0
}

device_up_prio_for() {
    address="$1"
    [ -f "$DEVICE_UP_FILE" ] || return 1
    "$SCGKEG_AWK" -F'|' -v ip="$address" '$1 == ip { print $3; exit }' "$DEVICE_UP_FILE" 2>/dev/null
}

device_up_alloc_prio() {
    used=""
    if [ -f "$DEVICE_UP_FILE" ]; then
        used=$("$SCGKEG_AWK" -F'|' '{ print $3 }' "$DEVICE_UP_FILE" 2>/dev/null | tr '\n' ' ')
    fi
    prio=$SCGKEG_INGRESS_PRIO_MIN
    while [ "$prio" -le "$SCGKEG_INGRESS_PRIO_MAX" ]; do
        busy=0
        for taken in $used; do
            [ "$taken" = "$prio" ] && busy=1 && break
        done
        [ "$busy" = "0" ] && { printf '%s\n' "$prio"; return 0; }
        prio=$((prio + 1))
    done
    return 1
}

apply_device_up() {
    address="$1"
    rate="$2"
    iface="${3:-$(ingress_iface_from_state 2>/dev/null || true)}"
    scgkeg_valid_ipv4 "$address" || { write_error "per-device IPv4 address required: ${address:-<empty>}"; return 1; }
    [ -n "$iface" ] || { write_error "no hotspot interface available"; return 1; }
    scgkeg_iface_exists "$iface" || { write_error "interface does not exist: $iface"; return 1; }
    kbps=$(scgkeg_rate_kbps "$rate") || { write_error "invalid device rate: $rate"; return 1; }
    require_tc || return 1
    require_ingress_tc || return 1
    ingress_ensure_qdisc "$iface" || return 1

    prio=$(device_up_prio_for "$address" 2>/dev/null || true)
    [ -n "$prio" ] || prio=$(device_up_alloc_prio) || { write_error "no free upload filter slot available"; return 1; }
    burst=$(scgkeg_burst_bytes "$kbps")

    scgkeg_tc filter replace dev "$iface" parent "$SCGKEG_INGRESS_HANDLE" protocol ip \
        prio "$prio" u32 match ip src "$address"/32 \
        police rate "${kbps}kbit" burst "$burst" drop flowid :1 2>"$ERROR_FILE" || {
        write_error "failed to install upload filter for $address: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
        return 1
    }
    if ! scgkeg_tc filter show dev "$iface" parent "$SCGKEG_INGRESS_HANDLE" 2>/dev/null | \
        "$SCGKEG_GREP" -q "src $address"; then
        write_error "verification failed: no upload filter on $iface matches $address"
        return 1
    fi

    temp="${DEVICE_UP_FILE}.new.$$"
    if [ -f "$DEVICE_UP_FILE" ]; then
        "$SCGKEG_AWK" -F'|' -v ip="$address" '$1 != ip' "$DEVICE_UP_FILE" > "$temp" 2>/dev/null || : > "$temp"
    else
        : > "$temp"
    fi
    printf '%s|%s|%s|%s|%s\n' "$address" "$kbps" "$prio" "$iface" "$(scgkeg_now)" >> "$temp"
    "$SCGKEG_CHMOD" 0600 "$temp" 2>/dev/null || true
    "$SCGKEG_MV" -f "$temp" "$DEVICE_UP_FILE" 2>/dev/null || return 1

    clear_error
    scgkeg_log "device upload policy applied: ip=$address rate=${kbps}kps iface=$iface prio=$prio"
    printf 'Applied upload limit: %skbit/s for %s on %s (police prio %s)\n' "$kbps" "$address" "$iface" "$prio"
    return 0
}

remove_device_up() {
    address="$1"
    scgkeg_valid_ipv4 "$address" || { write_error "per-device IPv4 address required: ${address:-<empty>}"; return 1; }
    [ -f "$DEVICE_UP_FILE" ] || return 0
    found=1
    temp="${DEVICE_UP_FILE}.new.$$"
    : > "$temp" || return 1
    while IFS='|' read -r dip dkbps dprio dif dts; do
        [ -n "$dip" ] || continue
        if [ "$dip" = "$address" ]; then
            found=0
            if scgkeg_iface_exists "$dif"; then
                scgkeg_tc filter del dev "$dif" parent "$SCGKEG_INGRESS_HANDLE" prio "$dprio" u32 2>/dev/null || true
            fi
            scgkeg_log "device upload policy removed: ip=$address prio=$dprio iface=$dif"
        else
            printf '%s|%s|%s|%s|%s\n' "$dip" "$dkbps" "$dprio" "$dif" "$dts" >> "$temp"
        fi
    done < "$DEVICE_UP_FILE"
    "$SCGKEG_MV" -f "$temp" "$DEVICE_UP_FILE" 2>/dev/null || return 1
    return "$found"
}

device_minor_for() {
    address="$1"
    [ -f "$DEVICE_FILE" ] || return 1
    "$SCGKEG_AWK" -F'|' -v ip="$address" '$1 == ip { print $3; exit }' "$DEVICE_FILE" 2>/dev/null
}

device_alloc_minor() {
    used=""
    if [ -f "$DEVICE_FILE" ]; then
        used=$("$SCGKEG_AWK" -F'|' '{ print $3 }' "$DEVICE_FILE" 2>/dev/null | tr '\n' ' ')
    fi
    minor=$SCGKEG_DEVICE_MINOR_BASE
    while [ "$minor" -le "$SCGKEG_DEVICE_MINOR_MAX" ]; do
        busy=0
        for taken in $used; do
            [ "$taken" = "1:$minor" ] && busy=1 && break
        done
        [ "$busy" = "0" ] && { printf '%s\n' "$minor"; return 0; }
        minor=$((minor + 1))
    done
    return 1
}

apply_device() {
    address="$1"
    rate="$2"
    iface="${3:-$(iface_from_state 2>/dev/null || true)}"
    scgkeg_valid_ipv4 "$address" || { write_error "per-device IPv4 address required: ${address:-<empty>}"; return 1; }
    [ -n "$iface" ] || { write_error "no hotspot interface available"; return 1; }
    scgkeg_iface_exists "$iface" || { write_error "interface does not exist: $iface"; return 1; }
    kbps=$(scgkeg_rate_kbps "$rate") || { write_error "invalid device rate: $rate"; return 1; }
    require_tc || return 1

    if [ "$SCGKEG_TC_HTB" != "1" ]; then
        write_error "per-device shaping needs iproute2 tc with htb support; current tc is $SCGKEG_TC_KIND ($SCGKEG_TC_CMD)"
        return 1
    fi
    if [ "$(scgkeg_root_qdisc_kind "$iface" 2>/dev/null || true)" != "htb" ] || ! is_owned_root "$iface"; then
        write_error "per-device shaping needs the SCGKEG htb hierarchy on $iface; apply a global limit first"
        return 1
    fi

    minor=$(device_minor_for "$address" 2>/dev/null || true)
    [ -n "$minor" ] || minor=$(device_alloc_minor) || { write_error "no free device class available"; return 1; }
    classid="1:$minor"

    scgkeg_tc class replace dev "$iface" parent "$SCGKEG_ROOT_HANDLE" classid "$classid" \
        htb rate "${kbps}kbit" ceil "${kbps}kbit" 2>"$ERROR_FILE" || {
        write_error "failed to install device class $classid for $address: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
        return 1
    }
    scgkeg_tc filter replace dev "$iface" parent "$SCGKEG_ROOT_HANDLE" protocol ip prio "$minor" u32 \
        match ip dst "$address"/32 flowid "$classid" 2>>"$ERROR_FILE" || {
        scgkeg_tc class del dev "$iface" classid "$classid" 2>/dev/null || true
        write_error "failed to install device filter for $address: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
        return 1
    }
    if ! scgkeg_tc filter show dev "$iface" parent "$SCGKEG_ROOT_HANDLE" 2>/dev/null | \
        "$SCGKEG_GREP" -q "$address"; then
        write_error "verification failed: no filter on $iface matches $address"
        return 1
    fi

    temp="${DEVICE_FILE}.new.$$"
    if [ -f "$DEVICE_FILE" ]; then
        "$SCGKEG_AWK" -F'|' -v ip="$address" '$1 != ip' "$DEVICE_FILE" > "$temp" 2>/dev/null || : > "$temp"
    else
        : > "$temp"
    fi
    printf '%s|%s|%s|%s|%s\n' "$address" "$kbps" "$classid" "$iface" "$(scgkeg_now)" >> "$temp"
    "$SCGKEG_CHMOD" 0600 "$temp" 2>/dev/null || true
    "$SCGKEG_MV" -f "$temp" "$DEVICE_FILE" 2>/dev/null || return 1

    clear_error
    scgkeg_log "device QoS applied: ip=$address rate=${kbps}kps iface=$iface class=$classid"
    printf 'Applied device limit: %skbit/s for %s on %s\n' "$kbps" "$address" "$iface"
    return 0
}

reapply_devices() {
    iface="$1"
    [ -f "$DEVICE_FILE" ] || return 0
    while IFS='|' read -r dip dkbps dclass dif dts; do
        [ -n "$dip" ] || continue
        [ -n "$dclass" ] || continue
        scgkeg_tc class replace dev "$iface" parent "$SCGKEG_ROOT_HANDLE" classid "$dclass" \
            htb rate "${dkbps}kbit" ceil "${dkbps}kbit" 2>/dev/null || continue
        scgkeg_tc filter replace dev "$iface" parent "$SCGKEG_ROOT_HANDLE" protocol ip \
            prio "${dclass#1:}" u32 match ip dst "$dip"/32 flowid "$dclass" 2>/dev/null || true
    done < "$DEVICE_FILE"
    return 0
}

remove_device() {
    address="$1"
    scgkeg_valid_ipv4 "$address" || { write_error "per-device IPv4 address required: ${address:-<empty>}"; return 1; }
    [ -f "$DEVICE_FILE" ] || return 0
    found=1
    temp="${DEVICE_FILE}.new.$$"
    : > "$temp" || return 1
    while IFS='|' read -r dip dkbps dclass dif dts; do
        [ -n "$dip" ] || continue
        if [ "$dip" = "$address" ]; then
            found=0
            if scgkeg_iface_exists "$dif"; then
                scgkeg_tc filter del dev "$dif" parent "$SCGKEG_ROOT_HANDLE" prio "${dclass#1:}" u32 2>/dev/null || true
                scgkeg_tc class del dev "$dif" classid "$dclass" 2>/dev/null || true
            fi
            scgkeg_log "device QoS removed: ip=$address class=$dclass iface=$dif"
        else
            printf '%s|%s|%s|%s|%s\n' "$dip" "$dkbps" "$dclass" "$dif" "$dts" >> "$temp"
        fi
    done < "$DEVICE_FILE"
    "$SCGKEG_MV" -f "$temp" "$DEVICE_FILE" 2>/dev/null || return 1
    return "$found"
}

cleanup() {
    if [ -f "$DEVICE_FILE" ]; then
        while IFS='|' read -r dip dkbps dclass dif dts; do
            [ -n "$dif" ] || continue
            if scgkeg_iface_exists "$dif"; then
                scgkeg_tc filter del dev "$dif" parent "$SCGKEG_ROOT_HANDLE" prio "${dclass#1:}" u32 2>/dev/null || true
                scgkeg_tc class del dev "$dif" classid "$dclass" 2>/dev/null || true
            fi
        done < "$DEVICE_FILE"
    fi
    clear_global
    clear_global_up
    "$SCGKEG_RM" -f "$DEVICE_FILE" "$ERROR_FILE" 2>/dev/null || true
    return 0
}

reconcile() {
    active=$(iface_from_state 2>/dev/null || true)
    [ -n "$active" ] || return 0

    # Download (egress) policy first: upload filters sit on the same interface.
    if [ -f "$POLICY_FILE" ]; then
        rate=$(scgkeg_get_config "$POLICY_FILE" LIMIT_KPS 2>/dev/null || true)
        saved_iface=$(scgkeg_get_config "$POLICY_FILE" IFACE 2>/dev/null || true)
        if [ -n "$rate" ]; then
            if [ "$active" = "$saved_iface" ] && state_matches "$active" "$rate"; then
                :    # already correct: no tc churn, no flash writes
            else
                apply_global "$rate" "$active"
            fi
        fi
    fi

    # Upload (ingress) policy: independent of the download limit, because a
    # user may only want to cap what connected devices send.
    up_rate=$(scgkeg_get_config "$POLICY_UP_FILE" LIMIT_KPS 2>/dev/null || true)
    up_iface=$(scgkeg_get_config "$POLICY_UP_FILE" IFACE 2>/dev/null || true)
    if [ -n "$up_rate" ] && [ "$up_iface" = "$active" ]; then
        if ! ingress_global_matches "$active" "$up_rate"; then
            apply_global_up "$up_rate" "$active"
        fi
    fi
    return 0
}

status() {
    iface=$(scgkeg_get_config "$POLICY_FILE" IFACE 2>/dev/null || true)
    active=$(iface_from_state 2>/dev/null || true)
    printf 'Interface: %s\n' "${iface:-<none>}"
    printf 'Active interface: %s\n' "${active:-<none>}"
    printf 'Saved policy: %s\n' "$(scgkeg_get_config "$POLICY_FILE" LIMIT_KPS 2>/dev/null || printf '<none>')"
    printf 'Mode: %s\n' "$(scgkeg_get_config "$POLICY_FILE" MODE 2>/dev/null || printf '<none>')"
    if [ -n "$active" ] && scgkeg_iface_exists "$active" && scgkeg_tc_ready; then
        printf 'Root qdisc: %s\n' "$(scgkeg_root_qdisc_kind "$active" 2>/dev/null || printf unknown)"
        if is_owned_root "$active"; then printf 'Owned: yes\n'; else printf 'Owned: no\n'; fi
        printf 'Verified state:\n'
        scgkeg_tc qdisc show dev "$active" 2>/dev/null | "$SCGKEG_SED" -n '1,6p'
        scgkeg_tc class show dev "$active" 2>/dev/null | "$SCGKEG_SED" -n '1,20p'
        printf 'Filters:\n'
        scgkeg_tc filter show dev "$active" parent "$SCGKEG_ROOT_HANDLE" 2>/dev/null | "$SCGKEG_SED" -n '1,20p'
    else
        printf 'Verified state: unavailable\n'
    fi
    printf 'Upload limit: %s\n' "$(scgkeg_get_config "$POLICY_UP_FILE" LIMIT_KPS 2>/dev/null || printf '<none>')"
    if [ -n "$active" ] && scgkeg_iface_exists "$active" && scgkeg_tc_ready; then
        if ingress_present "$active"; then
            printf 'Ingress qdisc: present on %s\n' "$active"
            scgkeg_tc filter show dev "$active" parent "$SCGKEG_INGRESS_HANDLE" 2>/dev/null | "$SCGKEG_SED" -n '1,12p'
        else
            printf 'Ingress qdisc: none\n'
        fi
    fi
    if [ -f "$DEVICE_FILE" ]; then
        device_count=$("$SCGKEG_WC" -l < "$DEVICE_FILE" 2>/dev/null | tr -d ' ')
    else
        device_count=0
    fi
    printf 'Device policies: %s\n' "${device_count:-0}"
    if [ -f "$DEVICE_UP_FILE" ]; then
        upload_count=$("$SCGKEG_WC" -l < "$DEVICE_UP_FILE" 2>/dev/null | tr -d ' ')
    else
        upload_count=0
    fi
    printf 'Device upload policies: %s\n' "${upload_count:-0}"
    if [ -f "$ERROR_FILE" ]; then printf 'Last error: '; "$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null; fi
    return 0
}

case "${1:-status}" in
    capabilities) capabilities ;;
    reconcile) reconcile ;;
    apply-global) apply_global "${2:-}" "${3:-}" ;;
    clear-global) clear_global ;;
    apply-device) apply_device "${2:-}" "${3:-}" "${4:-}" ;;
    remove-device) remove_device "${2:-}" ;;
    apply-global-up) apply_global_up "${2:-}" "${3:-}" ;;
    clear-global-up) clear_global_up ;;
    apply-device-up) apply_device_up "${2:-}" "${3:-}" "${4:-}" ;;
    remove-device-up) remove_device_up "${2:-}" ;;
    cleanup) cleanup ;;
    status) status ;;
    *)
        printf 'Usage: %s {capabilities|apply-global RATE [IFACE]|clear-global|apply-global-up RATE [IFACE]|clear-global-up|apply-device IP RATE [IFACE]|remove-device IP|apply-device-up IP RATE [IFACE]|remove-device-up IP|reconcile|cleanup|status}\n' "$0" >&2
        exit 2
        ;;
esac
