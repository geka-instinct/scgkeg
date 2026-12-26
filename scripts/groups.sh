#!/system/bin/sh
# SCGKEG — device groups
# Author: GEKA (@GEKA_EP)
# Channel: https://t.me/SCGKEG
#
# Commands:
#   list                 one line per group: name|members|created
#   create NAME          create an empty group
#   delete NAME          delete a group and its memberships
#   add NAME MAC         put a device in a group, moving it out of any other
#   remove NAME MAC      take a device out of a group
#   members NAME         one MAC per line, sorted
#   group-of MAC         the group a device is in, or nothing
#   validate             check both files for damage and say what is wrong
#   set-rate NAME RATE   set the group's per-member rate (0 clears it)
#   rate NAME            print the group's rate in kbit/s, or nothing
#   apply NAME           apply the group's rate to each member, one by one
#
# A device belongs to at most one group. That is the model the rest of the
# module can rely on: "the group's rate" and "the device's rate" never
# compete, because a device in a group has no second membership to argue
# with. `add` therefore moves the device, and the move is logged.
#
# Two files, both 0600, both written atomically (temp file, then rename)
# under the state lock:
#   groups.conf          name|created
#   group-members.conf   name|mac|ts
# A group with no members is a real group: it is the row in groups.conf
# that makes it exist, not its members. `delete` removes both rows.
#
# Names are 1..24 characters of [A-Za-z0-9_-]. A MAC is normalised to the
# lowercase colon form before anything is written, so "AA-BB-..." and
# "aabbcc..." are the same device.
#
# Nothing here touches qdiscs, classes, filters or any policy file: groups
# are data until a later step reads them, so a group can never change
# shaping by existing.

case "$0" in
    */*) MODDIR=${0%/*} ;;
    *) MODDIR=. ;;
esac
case "$MODDIR" in
    */*) ROOTDIR=${MODDIR%/*} ;;
    *) ROOTDIR=. ;;
esac
[ -n "$ROOTDIR" ] || ROOTDIR=.

COMMON="$MODDIR/common.sh"
if [ -f "$COMMON" ]; then
    # shellcheck disable=SC1090
    . "$COMMON"
else
    printf 'groups.sh: common.sh is missing\n' >&2
    exit 1
fi

GROUPS_FILE="$SCGKEG_DATA_DIR/groups.conf"
MEMBERS_FILE="$SCGKEG_DATA_DIR/group-members.conf"
GROUPS_LOG="$SCGKEG_DATA_DIR/groups.log"
RATES_FILE="$SCGKEG_DATA_DIR/group-rates.conf"
# Resolved through the module root so a test can stage stubs beside the
# script; the defaults are the real workers.
DEVICES_BIN="${SCGKEG_GROUPS_DEVICES:-$ROOTDIR/scripts/device_manager.sh}"
QOS_BIN="${SCGKEG_GROUPS_QOS:-$ROOTDIR/scripts/qos_engine.sh}"

group_log() {
    printf '%s|%s|%s|%s\n' "$(scgkeg_now 2>/dev/null || printf '0')" "$1" "${2:-}" "${3:-}" \
        >> "$GROUPS_LOG" 2>/dev/null || true
}

group_valid_name() {
    case "${1:-}" in
        ''|*[!A-Za-z0-9_-]*) return 1 ;;
    esac
    [ "${#1}" -le 24 ] || return 1
    return 0
}

# Lowercase colon form, or nothing. Accepts aa:bb:.., aa-bb-.., aabbcc...
group_norm_mac() {
    printf '%s' "${1:-}" | "$SCGKEG_AWK" '
        {
            m = tolower($0)
            gsub(/[-:]/, "", m)
            if (m !~ /^[0-9a-f]+$/ || length(m) != 12) exit 1
            printf "%s:%s:%s:%s:%s:%s\n", substr(m,1,2), substr(m,3,2), substr(m,5,2),
                                          substr(m,7,2), substr(m,9,2), substr(m,11,2)
        }'
}

group_exists() {
    [ -f "$GROUPS_FILE" ] || return 1
    "$SCGKEG_AWK" -F'|' -v n="${1:-}" '$1 == n { found = 1 } END { exit(found ? 0 : 1) }' "$GROUPS_FILE"
}

group_write_groups() {
    tmp="$GROUPS_FILE.tmp.$$"
    "$SCGKEG_CAT" > "$tmp" || return 1
    chmod 0600 "$tmp" 2>/dev/null || true
    "$SCGKEG_MV" -f "$tmp" "$GROUPS_FILE" || return 1
}

group_write_members() {
    tmp="$MEMBERS_FILE.tmp.$$"
    "$SCGKEG_CAT" > "$tmp" || return 1
    chmod 0600 "$tmp" 2>/dev/null || true
    "$SCGKEG_MV" -f "$tmp" "$MEMBERS_FILE" || return 1
}

group_write_rates() {
    tmp="$RATES_FILE.tmp.$$"
    "$SCGKEG_CAT" > "$tmp" || return 1
    chmod 0600 "$tmp" 2>/dev/null || true
    "$SCGKEG_MV" -f "$tmp" "$RATES_FILE" || return 1
}

group_ensure_dir() {
    "$SCGKEG_MKDIR" -p "$SCGKEG_DATA_DIR" 2>/dev/null || true
}

cmd_list() {
    [ -f "$GROUPS_FILE" ] || return 0
    "$SCGKEG_AWK" -F'|' -v members="$MEMBERS_FILE" '
        BEGIN {
            while ((getline line < members) > 0) {
                n = split(line, p, "|")
                if (n >= 2 && p[2] != "") count[p[1]]++
            }
        }
        { printf "%s|%d|%s\n", $1, count[$1] + 0, $2 }
    ' "$GROUPS_FILE"
}

cmd_create() {
    name="${1:-}"
    group_valid_name "$name" || { printf 'invalid group name: %s\n' "$name" >&2; return 1; }
    group_ensure_dir
    if group_exists "$name"; then
        printf 'group already exists: %s\n' "$name" >&2
        return 1
    fi
    { [ -f "$GROUPS_FILE" ] && "$SCGKEG_CAT" "$GROUPS_FILE"; printf '%s|%s\n' "$name" "$(scgkeg_now 2>/dev/null || printf '0')"; } | group_write_groups || return 1
    group_log create "$name" ""
    printf '%s\n' "$name"
}

cmd_delete() {
    name="${1:-}"
    group_exists "$name" || { printf 'no such group: %s\n' "$name" >&2; return 1; }
    "$SCGKEG_AWK" -F'|' -v n="$name" '$1 != n' "$GROUPS_FILE" | group_write_groups || return 1
    if [ -f "$MEMBERS_FILE" ]; then
        "$SCGKEG_AWK" -F'|' -v n="$name" '$1 != n' "$MEMBERS_FILE" | group_write_members || return 1
    fi
    group_log delete "$name" ""
    printf '%s\n' "$name"
}

cmd_add() {
    name="${1:-}"; raw="${2:-}"
    group_exists "$name" || { printf 'no such group: %s\n' "$name" >&2; return 1; }
    mac=$(group_norm_mac "$raw") || { printf 'invalid MAC: %s\n' "$raw" >&2; return 1; }
    group_ensure_dir
    # Move semantics: drop the device from every other group first, so the
    # file can never hold two memberships for one MAC.
    if [ -f "$MEMBERS_FILE" ]; then
        "$SCGKEG_AWK" -F'|' -v n="$name" -v m="$mac" '!($1 != n && $2 == m)' "$MEMBERS_FILE" | group_write_members || return 1
        "$SCGKEG_AWK" -F'|' -v n="$name" -v m="$mac" '$1 == n && $2 == m { found = 1 } END { exit(found ? 0 : 1) }' "$MEMBERS_FILE" || {
            { "$SCGKEG_CAT" "$MEMBERS_FILE"; printf '%s|%s|%s\n' "$name" "$mac" "$(scgkeg_now 2>/dev/null || printf '0')"; } | group_write_members || return 1
        }
    else
        printf '%s|%s|%s\n' "$name" "$mac" "$(scgkeg_now 2>/dev/null || printf '0')" | group_write_members || return 1
    fi
    group_log add "$name" "$mac"
    printf '%s\n' "$mac"
}

cmd_remove() {
    name="${1:-}"; raw="${2:-}"
    group_exists "$name" || { printf 'no such group: %s\n' "$name" >&2; return 1; }
    mac=$(group_norm_mac "$raw") || { printf 'invalid MAC: %s\n' "$raw" >&2; return 1; }
    [ -f "$MEMBERS_FILE" ] || return 1
    "$SCGKEG_AWK" -F'|' -v n="$name" -v m="$mac" '!($1 == n && $2 == m)' "$MEMBERS_FILE" | group_write_members || return 1
    group_log remove "$name" "$mac"
    printf '%s\n' "$mac"
}

cmd_members() {
    name="${1:-}"
    group_exists "$name" || { printf 'no such group: %s\n' "$name" >&2; return 1; }
    [ -f "$MEMBERS_FILE" ] || return 0
    "$SCGKEG_AWK" -F'|' -v n="$name" '$1 == n && $2 != "" { print $2 }' "$MEMBERS_FILE" | "$SCGKEG_SORT"
}

cmd_group_of() {
    raw="${1:-}"
    mac=$(group_norm_mac "$raw") || { printf 'invalid MAC: %s\n' "$raw" >&2; return 1; }
    [ -f "$MEMBERS_FILE" ] || return 0
    "$SCGKEG_AWK" -F'|' -v m="$mac" '$2 == m { print $1; exit }' "$MEMBERS_FILE"
}

cmd_set_rate() {
    name="${1:-}"; raw="${2:-}"
    group_exists "$name" || { printf 'no such group: %s\n' "$name" >&2; return 1; }
    group_ensure_dir
    if [ "$raw" = "0" ] || [ "$raw" = "none" ]; then
        if [ -f "$RATES_FILE" ]; then
            "$SCGKEG_AWK" -F'|' -v n="$name" '$1 != n' "$RATES_FILE" | group_write_rates || return 1
        fi
        group_log clear-rate "$name" ""
        return 0
    fi
    kbps=$(scgkeg_rate_kbps "$raw") || { printf 'invalid rate: %s\n' "$raw" >&2; return 1; }
    now=$(scgkeg_now 2>/dev/null || printf '0')
    {
        if [ -f "$RATES_FILE" ]; then
            "$SCGKEG_AWK" -F'|' -v n="$name" '$1 != n' "$RATES_FILE"
        fi
        printf '%s|%s|%s\n' "$name" "$kbps" "$now"
    } | group_write_rates || return 1
    group_log set-rate "$name" "$kbps"
    printf '%s\n' "$kbps"
}

cmd_rate() {
    name="${1:-}"
    [ -f "$RATES_FILE" ] || return 0
    "$SCGKEG_AWK" -F'|' -v n="$name" '$1 == n { print $2; exit }' "$RATES_FILE"
}

# The group rate is a per-member rate: every member gets it through the same
# per-device path the module already uses, so nothing about the engine
# changes. A member with no current address is reported as skipped, never
# silently dropped and never applied to a stale address.
cmd_apply() {
    name="${1:-}"
    group_exists "$name" || { printf 'no such group: %s\n' "$name" >&2; return 1; }
    rate=$(cmd_rate "$name")
    [ -n "$rate" ] || { printf 'group has no rate: %s\n' "$name" >&2; return 1; }
    [ -x "$DEVICES_BIN" ] || [ -f "$DEVICES_BIN" ] || { printf 'device list is unavailable\n' >&2; return 1; }
    [ -f "$QOS_BIN" ] || { printf 'qos engine is unavailable\n' >&2; return 1; }
    devices=$("$SCGKEG_SH" "$DEVICES_BIN" list 2>/dev/null)
    rc=0
    for mac in $(cmd_members "$name"); do
        row=$(printf '%s\n' "$devices" | "$SCGKEG_AWK" -F'|' -v m="$mac" '$3 == m && $4 != "offline" && $2 != "" { print $2 "|" $5; exit }')
        if [ -z "$row" ]; then
            printf '%s|skipped|no current address\n' "$mac"
            continue
        fi
        ip=${row%%|*}; iface=${row#*|}
        if "$SCGKEG_SH" "$QOS_BIN" apply-device "$ip" "$rate" ${iface:+"$iface"} >/dev/null 2>&1; then
            printf '%s|%s|applied %s\n' "$mac" "$ip" "$rate"
        else
            printf '%s|%s|failed\n' "$mac" "$ip"
            rc=1
        fi
    done
    group_log apply "$name" "$rate"
    return "$rc"
}

cmd_validate() {
    rc=0
    if [ -f "$GROUPS_FILE" ]; then
        bad=$("$SCGKEG_AWK" -F'|' '
            NF != 2 { print "bad line " NR ": " $0; next }
            $1 !~ /^[A-Za-z0-9_-]+$/ || length($1) > 24 { print "bad name on line " NR ": " $1 }
            $2 !~ /^[0-9]+$/ { print "bad timestamp on line " NR ": " $2 }
        ' "$GROUPS_FILE")
        if [ -n "$bad" ]; then printf '%s\n' "$bad" >&2; rc=1; fi
    fi
    if [ -f "$MEMBERS_FILE" ]; then
        bad=$("$SCGKEG_AWK" -F'|' -v groups="$GROUPS_FILE" '
            BEGIN {
                while ((getline line < groups) > 0) {
                    split(line, p, "|")
                    if (p[1] != "") known[p[1]] = 1
                }
            }
            NF != 3 { print "bad line " NR ": " $0; next }
            !($1 in known) { print "membership for an unknown group on line " NR ": " $1 }
            $2 !~ /^[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]$/ {
                print "bad MAC on line " NR ": " $2
            }
        ' "$MEMBERS_FILE")
        if [ -n "$bad" ]; then printf '%s\n' "$bad" >&2; rc=1; fi
        dup=$("$SCGKEG_AWK" -F'|' '$2 != "" { seen[$2]++ } END { for (m in seen) if (seen[m] > 1) print m }' "$MEMBERS_FILE")
        if [ -n "$dup" ]; then printf 'a device is in more than one group: %s\n' "$dup" >&2; rc=1; fi
    fi
    if [ -f "$RATES_FILE" ]; then
        bad=$("$SCGKEG_AWK" -F'|' -v groups="$GROUPS_FILE" '
            BEGIN {
                while ((getline line < groups) > 0) {
                    split(line, p, "|")
                    if (p[1] != "") known[p[1]] = 1
                }
            }
            NF != 3 { print "bad rate line " NR ": " $0; next }
            !($1 in known) { print "rate for an unknown group on line " NR ": " $1 }
            $2 !~ /^[0-9]+$/ || $2 + 0 <= 0 { print "bad rate on line " NR ": " $2 }
        ' "$RATES_FILE")
        if [ -n "$bad" ]; then printf '%s\n' "$bad" >&2; rc=1; fi
    fi
    [ "$rc" -eq 0 ] && printf 'OK\n'
    return "$rc"
}

cmd="${1:-}"
[ $# -gt 0 ] && shift
case "$cmd" in
    list) cmd_list ;;
    create) cmd_create "$@" && scgkeg_audit groups.create "${1:-}" ;;
    delete) cmd_delete "$@" && scgkeg_audit groups.delete "${1:-}" ;;
    add) cmd_add "$@" && scgkeg_audit groups.add "${1:-} ${2:-}" ;;
    remove) cmd_remove "$@" && scgkeg_audit groups.remove "${1:-} ${2:-}" ;;
    members) cmd_members "$@" ;;
    group-of) cmd_group_of "$@" ;;
    set-rate) cmd_set_rate "$@" && scgkeg_audit groups.set-rate "${1:-} ${2:-}" ;;
    rate) cmd_rate "$@" ;;
    apply) cmd_apply "$@" && scgkeg_audit groups.apply "${1:-}" ;;
    validate) cmd_validate ;;
    *)
        printf 'usage: groups.sh list|create NAME|delete NAME|add NAME MAC|remove NAME MAC|members NAME|group-of MAC|set-rate NAME RATE|rate NAME|apply NAME|validate\n' >&2
        exit 1
        ;;
esac
