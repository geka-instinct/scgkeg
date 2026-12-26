#!/system/bin/sh
# SCGKEG — named time windows with their own limits.
#
# A timer is "apply this rate, then put it back after a while". A schedule is
# the other shape: "every weekday from 08:00 to 16:00 the limit is 512". This
# file is the store only; applying a schedule to the engine is a separate step
# and deliberately not done here, so a broken store can never change shaping.
#
# One line per schedule, fields separated by '|':
#
#   name|days|start|end|down|up|enabled
#
#   name     letters, digits, dash and underscore, up to 24 characters
#   days     comma-separated 0-6 (0 = Sunday), or 'all'
#   start    HH:MM, UTC, inclusive
#   end      HH:MM, UTC, exclusive
#   down     download limit in kbit/s, or 0 for none
#   up       upload limit in kbit/s, or 0 for none
#   enabled  1 or 0
#
# Times are UTC like the rest of the module (see docs/ARCHITECTURE.md, "Time
# base"). A window that would cross midnight is refused in this version: it
# splits one rule into two and the split needs a decision about which day owns
# the second half, so the honest answer for now is "not supported" rather than
# a guess.
#
# Usage:
#   schedules.sh list
#   schedules.sh add NAME DAYS START END DOWN [UP]
#   schedules.sh remove NAME
#   schedules.sh enable NAME | disable NAME
#   schedules.sh show NAME
#   schedules.sh validate
#
# Every command that changes the file writes it atomically and logs what it
# did; nothing here touches a qdisc, a class or a filter.

set -u

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" 2>/dev/null && pwd)
[ -n "$SCRIPT_DIR" ] || SCRIPT_DIR=/data/adb/modules/scgkeg/scripts
SCGKEG_ROOT=${SCGKEG_ROOT:-$(dirname "$SCRIPT_DIR")}
export SCGKEG_ROOT
. "$SCRIPT_DIR/common.sh"

SCHEDULES_FILE="${SCGKEG_SCHEDULES_FILE:-$SCGKEG_DATA_DIR/schedules.conf}"
SCHEDULES_LOG="$SCGKEG_DATA_DIR/schedules.log"

sched_log() {
    printf '[%s] %s\n' "$("$SCGKEG_DATE" -u '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" "$*" \
        >> "$SCHEDULES_LOG" 2>/dev/null || true
}

sched_write() {
    # Atomic: the caller pipes the whole new file in.
    "$SCGKEG_MKDIR" -p "$SCGKEG_DATA_DIR" 2>/dev/null || return 1
    "$SCGKEG_CAT" > "$SCHEDULES_FILE.new" 2>/dev/null || return 1
    "$SCGKEG_CHMOD" 0600 "$SCHEDULES_FILE.new" 2>/dev/null || true
    "$SCGKEG_MV" -f "$SCHEDULES_FILE.new" "$SCHEDULES_FILE" 2>/dev/null || return 1
    return 0
}

name_ok() {
    case "$1" in
        ''|*[!A-Za-z0-9_-]*) return 1 ;;
    esac
    [ ${#1} -le 24 ] || return 1
    return 0
}

days_ok() {
    [ "$1" = "all" ] && return 0
    case "$1" in ''|*[!0-6,]*) return 1 ;; esac
    case "$1" in ,*|*,|*,,*) return 1 ;; esac
    return 0
}

# HH:MM, 00:00 to 23:59. Rejects 24:00 and any single-digit hour.
time_ok() {
    case "$1" in
        [0-2][0-9]:[0-5][0-9]) ;;
        *) return 1 ;;
    esac
    case "$1" in
        2[4-9]:*) return 1 ;;
    esac
    return 0
}

# Minutes since midnight, for the ordering check only. The leading zero is
# stripped by hand: dash has no 10# prefix, and "08" would otherwise be read
# as an octal number and rejected.
minutes_of() {
    _mo_h=${1%%:*}
    _mo_m=${1##*:}
    _mo_h=${_mo_h#0}
    [ -n "$_mo_h" ] || _mo_h=0
    _mo_m=${_mo_m#0}
    [ -n "$_mo_m" ] || _mo_m=0
    printf '%s\n' "$(( _mo_h * 60 + _mo_m ))"
}

sched_list() {
    [ -f "$SCHEDULES_FILE" ] || return 0
    "$SCGKEG_CAT" "$SCHEDULES_FILE" 2>/dev/null || true
}

cmd_add() {
    name=${1:-}; days=${2:-}; start=${3:-}; end=${4:-}; down=${5:-}; up=${6:-0}
    name_ok "$name" || { printf 'invalid name: %s (letters, digits, dash, underscore, up to 24)\n' "$name" >&2; return 1; }
    days_ok "$days" || { printf 'invalid days: %s (0-6 comma separated, or all)\n' "$days" >&2; return 1; }
    time_ok "$start" || { printf 'invalid start time: %s (HH:MM, UTC)\n' "$start" >&2; return 1; }
    time_ok "$end" || { printf 'invalid end time: %s (HH:MM, UTC)\n' "$end" >&2; return 1; }
    [ "$(minutes_of "$start")" -lt "$(minutes_of "$end")" ] || {
        printf 'refused: %s is not before %s. A window that crosses midnight is not supported yet.\n' "$start" "$end" >&2
        return 1
    }
    # 0 means "no limit in this direction", so it is taken before the parser:
    # the parser refuses zero on purpose, because a zero rate is not a rate.
    case "$down" in 0) down_kbps=0 ;; *) down_kbps=$(scgkeg_rate_kbps "$down") || { printf 'invalid download limit: %s\n' "$down" >&2; return 1; } ;; esac
    case "$up" in 0) up_kbps=0 ;; *) up_kbps=$(scgkeg_rate_kbps "$up") || { printf 'invalid upload limit: %s\n' "$up" >&2; return 1; } ;; esac
    [ "$down_kbps" -gt 0 ] || [ "$up_kbps" -gt 0 ] || {
        printf 'refused: a schedule with no limit does nothing\n' >&2
        return 1
    }
    if sched_list | "$SCGKEG_AWK" -F'|' -v n="$name" '$1 == n { found = 1 } END { exit !found }'; then
        printf 'refused: a schedule named %s already exists\n' "$name" >&2
        return 1
    fi
    { sched_list; printf '%s|%s|%s|%s|%s|%s|1\n' "$name" "$days" "$start" "$end" "$down_kbps" "$up_kbps"; } | sched_write || return 1
    sched_log "add $name days=$days $start-$end down=$down_kbps up=$up_kbps"
    printf '%s\n' "$name"
}

cmd_remove() {
    name=${1:-}
    name_ok "$name" || { printf 'invalid name: %s\n' "$name" >&2; return 1; }
    sched_list | "$SCGKEG_AWK" -F'|' -v n="$name" '$1 == n { found = 1 } END { exit !found }' || {
        printf 'no such schedule: %s\n' "$name" >&2
        return 1
    }
    sched_list | "$SCGKEG_AWK" -F'|' -v n="$name" '$1 != n' | sched_write || return 1
    sched_log "remove $name"
    return 0
}

cmd_toggle() {
    name=${1:-}; want=${2:-1}
    name_ok "$name" || { printf 'invalid name: %s\n' "$name" >&2; return 1; }
    sched_list | "$SCGKEG_AWK" -F'|' -v n="$name" '$1 == n { found = 1 } END { exit !found }' || {
        printf 'no such schedule: %s\n' "$name" >&2
        return 1
    }
    sched_list | "$SCGKEG_AWK" -F'|' -v n="$name" -v w="$want" 'BEGIN { OFS = "|" } $1 == n { $7 = w } { print }' | sched_write || return 1
    sched_log "$([ "$want" = 1 ] && printf enable || printf disable) $name"
    return 0
}

cmd_show() {
    name=${1:-}
    name_ok "$name" || { printf 'invalid name: %s\n' "$name" >&2; return 1; }
    line=$(sched_list | "$SCGKEG_AWK" -F'|' -v n="$name" '$1 == n { print; exit }')
    [ -n "$line" ] || { printf 'no such schedule: %s\n' "$name" >&2; return 1; }
    printf '%s\n' "$line"
}

# Names every line that is damaged, and says OK when the file is sound. A
# schedule file that cannot be read is not "empty": it is broken.
cmd_validate() {
    [ -f "$SCHEDULES_FILE" ] || { printf 'OK\n'; return 0; }
    "$SCGKEG_AWK" -F'|' '
        NF != 7 { print "line " NR ": " NF " fields, expected 7"; bad = 1; next }
        $1 !~ /^[A-Za-z0-9_-]+$/ || length($1) > 24 { print "line " NR ": bad name"; bad = 1 }
        $2 != "all" && $2 !~ /^[0-6](,[0-6])*$/ { print "line " NR ": bad days"; bad = 1 }
        $3 !~ /^[0-2][0-9]:[0-5][0-9]$/ { print "line " NR ": bad start"; bad = 1 }
        $4 !~ /^[0-2][0-9]:[0-5][0-9]$/ { print "line " NR ": bad end"; bad = 1 }
        $5 !~ /^[0-9]+$/ { print "line " NR ": bad download limit"; bad = 1 }
        $6 !~ /^[0-9]+$/ { print "line " NR ": bad upload limit"; bad = 1 }
        $7 != "0" && $7 != "1" { print "line " NR ": bad enabled flag"; bad = 1 }
        END { exit bad ? 1 : 0 }
    ' "$SCHEDULES_FILE" 2>/dev/null || return 1
    printf 'OK\n'
    return 0
}

# Which schedules are in force at a given moment. Read-only: it answers a
# question, it does not apply anything. The argument is "YYYY-MM-DD HH:MM:SS"
# in UTC; without one, now is used. Day numbers are 0=Sunday .. 6=Saturday,
# and the weekday is computed from the date rather than from the device's
# `date` flags, because toybox, busybox and GNU disagree about them.
cmd_active() {
    when=${1:-}
    if [ -z "$when" ]; then
        when=$("$SCGKEG_DATE" -u '+%Y-%m-%d %H:%M:%S' 2>/dev/null) || return 1
    fi
    case "$when" in
        [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]\ [0-9][0-9]:[0-9][0-9]:[0-9][0-9]) ;;
        *) printf 'invalid time: %s (YYYY-MM-DD HH:MM:SS, UTC)\n' "$when" >&2; return 1 ;;
    esac
    sched_list | "$SCGKEG_AWK" -F'|' -v when="$when" '
        BEGIN {
            split(when, parts, " ")
            split(parts[1], d, "-")
            y = d[1] + 0; m = d[2] + 0; day = d[3] + 0
            split(parts[2], t, ":")
            now_min = (t[1] + 0) * 60 + (t[2] + 0)
            # Sakamoto: weekday from the date, no locale and no date flags.
            split("0 3 2 5 0 3 5 1 4 6 2 4", off, " ")
            yy = (m < 3) ? y - 1 : y
            dow = (yy + int(yy / 4) - int(yy / 100) + int(yy / 400) + off[m] + day) % 7
        }
        $7 != "1" { next }
        {
            split($3, s, ":"); start = (s[1] + 0) * 60 + (s[2] + 0)
            split($4, e, ":"); end = (e[1] + 0) * 60 + (e[2] + 0)
            if (now_min < start || now_min >= end) next
            if ($2 != "all") {
                hit = 0
                n = split($2, days, ",")
                for (i = 1; i <= n; i++) if (days[i] + 0 == dow) hit = 1
                if (!hit) next
            }
            print $1 "|" $5 "|" $6 "|" $4
        }
    ' "$SCHEDULES_FILE" 2>/dev/null
    return 0
}

case "${1:-list}" in
    list) sched_list ;;
    add) shift; cmd_add "${1:-}" "${2:-}" "${3:-}" "${4:-}" "${5:-}" "${6:-0}" ;;
    remove) shift; cmd_remove "${1:-}" ;;
    enable) shift; cmd_toggle "${1:-}" 1 ;;
    disable) shift; cmd_toggle "${1:-}" 0 ;;
    show) shift; cmd_show "${1:-}" ;;
    active) shift; cmd_active "${1:-}" ;;
    validate) cmd_validate ;;
    *)
        printf 'Usage: %s {list|add NAME DAYS START END DOWN [UP]|remove NAME|enable NAME|disable NAME|show NAME|active [WHEN]|validate}\n' "$0" >&2
        exit 2
        ;;
esac
