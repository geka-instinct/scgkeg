#!/system/bin/sh
# SCGKEG — apply the schedule that is in force, and put things back after it.
#
# The store (schedules.sh) only holds records. This is the part that reads a
# window and moves the policy, and it keeps to the rule the group voted on:
#
#   - A window applies its limits when it starts.
#   - A manual change inside a window wins. It is not overwritten, because a
#     person who just set a limit should not have it taken away a minute later
#     by a rule they set last week.
#   - When the window ends, the policy returns to what it was before the
#     window, not to the schedule and not to the manual value: the manual value
#     was for the window, and the window is over.
#
# What "what it was before the window" means is recorded when the window
# starts: the download and upload rate from the policy files at that moment.
#
# State file, one line per field:
#   name, applied_at, ends_at, base_down, base_up, and failed: which half of
#   the window did not apply. A window that applied only partly is recorded as
#   partly applied, not as applied: a pass that cannot move the policy must
#   not leave the page saying it did.
#
# Usage:
#   schedule_tick.sh run [WHEN]    one pass; WHEN defaults to now (UTC)
#   schedule_tick.sh status        what is applied and until when
#   schedule_tick.sh clear         drop the state without touching the policy
#
# A pass writes to the audit trail when it changes anything, and writes
# nothing when it does not, so running it every minute is cheap and quiet.

set -u

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" 2>/dev/null && pwd)
[ -n "$SCRIPT_DIR" ] || SCRIPT_DIR=/data/adb/modules/scgkeg/scripts
SCGKEG_ROOT=${SCGKEG_ROOT:-$(dirname "$SCRIPT_DIR")}
export SCGKEG_ROOT
. "$SCRIPT_DIR/common.sh"

STATE_FILE="${SCGKEG_SCHEDULE_STATE:-$SCGKEG_DATA_DIR/schedule.state}"
POLICY_FILE="$SCGKEG_DATA_DIR/global.conf"
POLICY_UP_FILE="$SCGKEG_DATA_DIR/global.up.conf"

rate_of() {
    [ -f "$1" ] || return 0
    "$SCGKEG_SED" -n 's/^LIMIT_KPS=//p' "$1" 2>/dev/null | "$SCGKEG_HEAD" -n 1
}

state_field() {
    [ -f "$STATE_FILE" ] || return 0
    "$SCGKEG_SED" -n "s/^$1=//p" "$STATE_FILE" 2>/dev/null | "$SCGKEG_HEAD" -n 1
}

state_write() {
    "$SCGKEG_MKDIR" -p "$SCGKEG_DATA_DIR" 2>/dev/null || return 1
    {
        printf 'name=%s\n' "$1"
        printf 'applied_at=%s\n' "$2"
        printf 'ends_at=%s\n' "$3"
        printf 'base_down=%s\n' "$4"
        printf 'base_up=%s\n' "$5"
        printf 'failed=%s\n' "${6:-}"
    } > "$STATE_FILE.new" 2>/dev/null || return 1
    "$SCGKEG_CHMOD" 0600 "$STATE_FILE.new" 2>/dev/null || true
    "$SCGKEG_MV" -f "$STATE_FILE.new" "$STATE_FILE" 2>/dev/null || return 1
    return 0
}

engine() {
    "$SCGKEG_SH" "$SCRIPT_DIR/qos_engine.sh" "$@" 2>/dev/null
}

# retry_failed NAME PENDING DOWN UP END BASE_DOWN BASE_UP WHEN
# Tries again only the halves named in PENDING, and records what is still
# outstanding. Nothing here reports a success it did not get.
retry_failed() {
    r_name=$1
    r_pending=$2
    r_down=$3
    r_up=$4
    r_end=$5
    r_base_down=$6
    r_base_up=$7
    r_when=$8
    left=""
    case ",$r_pending," in
        *,down,*)
            if [ "$r_down" != "0" ]; then
                engine apply-global "$r_down" >/dev/null 2>&1 || left=down
            fi
            ;;
    esac
    case ",$r_pending," in
        *,up,*)
            if [ "$r_up" != "0" ]; then
                engine apply-global-up "$r_up" >/dev/null 2>&1 || left="${left:+$left,}up"
            fi
            ;;
    esac
    state_write "$r_name" "$r_when" "$r_end" "$r_base_down" "$r_base_up" "$left" || return 1
    if [ -n "$left" ]; then
        scgkeg_warn "schedule $r_name still partly applied (failed: $left)"
        scgkeg_audit schedule.retry-failed "$r_name failed=$left"
        return 1
    fi
    scgkeg_audit schedule.retry "$r_name"
    return 0
}

cmd_run() {
    when=${1:-}
    if [ -z "$when" ]; then
        when=$("$SCGKEG_DATE" -u '+%Y-%m-%d %H:%M:%S' 2>/dev/null) || return 1
    fi
    active=$("$SCGKEG_SH" "$SCRIPT_DIR/schedules.sh" active "$when" 2>/dev/null | "$SCGKEG_HEAD" -n 1)
    current=$(state_field name)

    if [ -z "$active" ]; then
        # No window in force. If one was applied, put the base policy back.
        [ -n "$current" ] || return 0
        base_down=$(state_field base_down)
        base_up=$(state_field base_up)
        fail=""
        if [ -n "$base_down" ] && [ "$base_down" != "0" ]; then
            engine apply-global "$base_down" >/dev/null 2>&1 || fail=down
        else
            engine clear-global >/dev/null 2>&1 || fail=down
        fi
        if [ -n "$base_up" ] && [ "$base_up" != "0" ]; then
            engine apply-global-up "$base_up" >/dev/null 2>&1 || fail="${fail:+$fail,}up"
        else
            engine clear-global-up >/dev/null 2>&1 || fail="${fail:+$fail,}up"
        fi
        if [ -n "$fail" ]; then
            # The window is over but the policy did not come back. Keeping the
            # state is what makes the next pass try again; deleting it would
            # leave the window's limit in force with nothing recording it.
            scgkeg_warn "schedule $current ended but the policy was not restored (failed: $fail)"
            scgkeg_audit schedule.end-failed "$current failed=$fail"
            printf 'the window ended but restoring the policy failed (%s); the state is kept so the next pass retries\n' "$fail" >&2
            return 1
        fi
        scgkeg_audit schedule.end "$current base=${base_down:-0}/${base_up:-0}"
        "$SCGKEG_RM" -f "$STATE_FILE" 2>/dev/null || true
        return 0
    fi

    # Split the active line: name|down|up|end
    a_name=${active%%|*}
    rest=${active#*|}
    a_down=${rest%%|*}
    rest=${rest#*|}
    a_up=${rest%%|*}
    a_end=${rest#*|}

    if [ "$current" = "$a_name" ]; then
        # The same window is still in force. If someone changed the policy by
        # hand since it was applied, that change wins and is left alone; it is
        # put back to the base policy when the window ends, like any other.
        # The exception is a half that failed to apply last time: that one is
        # retried here, because otherwise a failed apply would stay failed for
        # the whole window.
        pending=$(state_field failed)
        [ -n "$pending" ] || return 0
        retry_failed "$a_name" "$pending" "$a_down" "$a_up" "$a_end" \
            "$(state_field base_down)" "$(state_field base_up)" "$when"
        return $?
    fi

    # A different window (or the first one): record the base and apply.
    base_down=$(rate_of "$POLICY_FILE")
    base_up=$(rate_of "$POLICY_UP_FILE")
    [ -n "$base_down" ] || base_down=0
    [ -n "$base_up" ] || base_up=0
    fail=""
    if [ "$a_down" != "0" ]; then
        engine apply-global "$a_down" >/dev/null 2>&1 || fail=down
    fi
    if [ "$a_up" != "0" ]; then
        engine apply-global-up "$a_up" >/dev/null 2>&1 || fail="${fail:+$fail,}up"
    fi
    # The state records what actually happened. A window whose limit did not
    # apply is not written as applied, and one half that failed is named.
    state_write "$a_name" "$when" "$a_end" "$base_down" "$base_up" "$fail" || return 1
    if [ -n "$fail" ]; then
        scgkeg_warn "schedule $a_name applied only partly (failed: $fail)"
        scgkeg_audit schedule.partial "$a_name failed=$fail down=$a_down up=$a_up until=$a_end"
        printf 'schedule %s applied only partly: %s did not apply and will be retried on the next pass\n' "$a_name" "$fail" >&2
        return 1
    fi
    scgkeg_audit schedule.start "$a_name down=$a_down up=$a_up until=$a_end base=$base_down/$base_up"
    return 0
}

cmd_status() {
    [ -f "$STATE_FILE" ] || { printf 'no schedule applied\n'; return 0; }
    printf 'name: %s\n' "$(state_field name)"
    printf 'applied_at: %s\n' "$(state_field applied_at)"
    printf 'ends_at: %s\n' "$(state_field ends_at)"
    printf 'base: %s/%s\n' "$(state_field base_down)" "$(state_field base_up)"
    failed=$(state_field failed)
    if [ -n "$failed" ]; then
        printf 'partly applied: %s did not apply, and the next pass retries it\n' "$failed"
    fi
}

case "${1:-run}" in
    run) shift; cmd_run "${1:-}" ;;
    status) cmd_status ;;
    clear) "$SCGKEG_RM" -f "$STATE_FILE" 2>/dev/null; printf 'state cleared; the policy was not touched\n' ;;
    *)
        printf 'Usage: %s {run [WHEN]|status|clear}\n' "$0" >&2
        exit 2
        ;;
esac
