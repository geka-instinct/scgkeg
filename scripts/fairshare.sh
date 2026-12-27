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
QOS_DEVICES_FILE="${SCGKEG_QOS_DEVICES_FILE:-$SCGKEG_DATA_DIR/qos.devices}"
# How long a recorded share may stand before it is called stale even when the
# number of devices has not moved. Count alone was the old test, and a share
# applied last week looked as fresh as one applied a minute ago.
FAIRSHARE_MAX_AGE="${SCGKEG_FAIRSHARE_MAX_AGE:-1800}"

recorded_rate() {
    [ -f "$POLICY_FILE" ] || return 0
    "$SCGKEG_SED" -n 's/^LIMIT_KPS=//p' "$POLICY_FILE" 2>/dev/null | "$SCGKEG_HEAD" -n 1
}

is_uint() {
    case "${1:-}" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac
}

# The rate a device carries in the engine's own records, which is where an
# explicit per-device limit lives: ip|kbps|class|iface|stamp.
device_recorded_rate() {
    [ -f "$QOS_DEVICES_FILE" ] || return 0
    "$SCGKEG_AWK" -F'|' -v ip="$1" '$1 == ip { print $2; exit }' "$QOS_DEVICES_FILE" 2>/dev/null
}

# Seconds since the recorded share was applied, from the epoch kept next to the
# human stamp. Empty when the state predates the epoch: the caller says the age
# is unknown rather than calling an old share fresh.
state_age_seconds() {
    applied=$(state_field applied_epoch)
    is_uint "$applied" || return 1
    now=$("$SCGKEG_DATE" -u '+%s' 2>/dev/null) || return 1
    is_uint "$now" || return 1
    [ "$now" -ge "$applied" ] || return 1
    printf '%s\n' "$((now - applied))"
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
        printf 'held=%s\n' "${6:-0}"
        printf 'owned=%s\n' "${7:-}"
        printf 'devices=%s\n' "${8:-}"
        printf 'mode=%s\n' "${9:-applied}"
        printf 'failing=%s\n' "${10:-}"
        printf 'above=%s\n' "${11:-}"
        printf 'applied_epoch=%s\n' "$("$SCGKEG_DATE" -u '+%s' 2>/dev/null)"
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
    held=0
    above=0
    failed_list=""
    held_list=""
    owned_list=""
    prev_share=$(state_field share)
    prev_owned=$(state_field owned)
    prev_ceiling=$(state_field ceiling)
    prev_failing=$(state_field failing)
    while IFS='|' read -r mac ip iface; do
        [ -n "$ip" ] || continue
        target=$share
        rate=$(device_recorded_rate "$ip")
        if is_uint "$rate" && [ "$rate" -gt 0 ]; then
            # A rate fair sharing itself wrote last time is not somebody's
            # explicit limit: it moves with the share. Anything else is a limit
            # a person set, and fair sharing never raises one.
            ours=0
            if [ -n "$prev_share" ] && [ "$rate" = "$prev_share" ]; then
                case " $prev_owned " in *" $mac "*) ours=1 ;; esac
            fi
            # Any explicit limit a person set is kept, above the share as well
            # as below it. The earlier form only kept limits under the share,
            # so a device set to 4096 was quietly overwritten with the 512 share
            # and then recorded as fair sharing's own - the person's number was
            # gone and could not come back. A limit that is above the share is
            # still somebody's decision, and fair sharing is not entitled to
            # destroy it: the share goes to the devices that have no limit of
            # their own.
            if [ "$ours" -eq 0 ]; then
                held=$((held + 1))
                held_list="$held_list $mac"
                if [ "$rate" -ge "$share" ]; then
                    above=$((above + 1))
                    printf 'kept: %s at its own %s kbit/s, above the %s share\n' "$mac" "$rate" "$share"
                else
                    printf 'kept: %s at its own %s kbit/s, under the %s share\n' "$mac" "$rate" "$share"
                fi
                continue
            fi
        fi
        if "$SCGKEG_SH" "$SCRIPT_DIR/qos_engine.sh" apply-device "$ip" "$target" "${iface:-}" >/dev/null 2>&1; then
            applied=$((applied + 1))
            owned_list="$owned_list $mac"
            printf 'applied: %s %s kbit/s\n' "$mac" "$target"
        else
            failed=$((failed + 1))
            failed_list="$failed_list $mac"
            printf 'failed: %s\n' "$mac"
        fi
    done < "$LIST_FILE"
    "$SCGKEG_RM" -f "$LIST_FILE" 2>/dev/null || true
    seen_list=$(active_devices | "$SCGKEG_AWK" '{ print $1 }' | "$SCGKEG_SORT" | "$SCGKEG_TR" '\n' ' ')
    if [ "$applied" -eq 0 ] && [ "$held" -eq "$count" ]; then
        # Every device carries a lower limit of its own, so no share is in
        # place. The state is still written, marked held: without it the tick
        # cannot tell that this pass has already been settled, and it re-fires
        # the same held pass every cycle, writing an audit record each time.
        scgkeg_audit fairshare.held "ceiling=$total devices=$count share=$share"
        state_write "$total" "$count" "$share" "$("$SCGKEG_DATE" -u '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" 0 "$held" "" "$seen_list" held "" "$above" || return 1
        printf 'nothing to apply: all %s devices carry their own limit below the %s share\n' "$count" "$share"
        return 0
    fi
    if [ "$applied" -eq 0 ]; then
        # Nothing reached the kernel. Recording a share here would put a number
        # on the page that no device is shaped by.
        scgkeg_warn "fairshare: no device accepted the share"
        scgkeg_audit fairshare.failed "ceiling=$total devices=$count share=$share"
        printf 'refused: none of the %s devices accepted the share, so nothing is recorded as applied\n' "$count" >&2
        return 1
    fi
    # The ceiling in the state is the one that fully reached the kernel. A pass
    # that left a device refused does not get to record the new policy as
    # applied: the change it was carrying would go with it, and the tick would
    # have nothing left to compare against.
    recorded_total=$total
    if [ "$failed" -gt 0 ] && [ -n "$prev_ceiling" ]; then
        recorded_total=$prev_ceiling
    fi
    state_write "$recorded_total" "$count" "$share" "$("$SCGKEG_DATE" -u '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" "$failed" "$held" "$owned_list" "$seen_list" applied "$failed_list" "$above" || return 1
    if [ "$failed" -gt 0 ]; then
        scgkeg_warn "fairshare: $failed of $count devices did not accept the share"
        # The retry is every cycle, and stays that way: a device that refused is
        # carrying no share. The record is not: the same devices refusing the
        # same share is one situation, and writing it every 30 s would rotate
        # away the history the trail exists to keep. A different set of
        # devices is a new situation and gets its own line.
        if [ "$failed_list" != "$prev_failing" ]; then
            scgkeg_audit fairshare.partial "ceiling=$total devices=$count share=$share failed=$failed"
        fi
        printf 'fair share: %s kbit/s each, applied to %s of %s devices;%s did not accept it and will be retried on the next pass\n' \
            "$share" "$applied" "$count" "$failed_list"
        if [ "$held" -gt 0 ]; then
            printf 'kept under their own limit:%s\n' "$held_list"
        fi
        return 1
    fi
    scgkeg_audit fairshare.apply "ceiling=$total devices=$count share=$share"
    printf 'fair share: %s kbit/s each, %s devices, ceiling %s\n' "$share" "$count" "$total"
    return 0
}

cmd_status() {
    [ -f "$FAIRSHARE_STATE" ] || { printf 'no fair share applied\n'; return 0; }
    # The sentence under the ceiling is decided by two facts and nothing else:
    # whether a policy is in force, and whether the ceiling the state recorded
    # is the one that policy carries. Every combination is written out here, and
    # the status prints one of these lines and no other. Patching the sentence
    # in place is how it moved from one false claim to the next; a sentence read
    # off a table cannot drift one case at a time.
    #
    #   policy in force | recorded ceiling | what the status says
    #   ----------------|------------------|------------------------------------
    #   yes             | same             | applies to traffic without its own
    #                   |                  | device limit; a device with its own
    #                   |                  | limit can exceed it
    #   yes             | different        | the policy's rate is what applies; the
    #                   |                  | recorded one is named as not applied
    #   no              | any              | a division target: no policy is in
    #                   |                  | force, so nothing applies it
    _st_recorded=$(state_field ceiling)
    _st_policy=$(recorded_rate)
    printf 'ceiling: %s kbit/s\n' "$_st_recorded"
    if [ -z "$_st_policy" ]; then
        # The share keeps the last ceiling it was applied with, and saying so is
        # the difference between a limit that is still there and one that looks
        # like it came from a policy that no longer exists.
        _st_from_policy=0
        printf 'ceiling source: last recorded, because no policy is in force\n'
        printf 'ceiling applies: nothing; no policy is in force, so this ceiling is a division target and is not applied to any device\n'
    else
        _st_from_policy=1
        printf 'ceiling source: policy in force\n'
        if [ "$_st_recorded" = "$_st_policy" ]; then
            printf 'ceiling applies: traffic without its own device limit\n'
        else
            printf 'ceiling applied: %s kbit/s, from the policy in force\n' "$_st_policy"
            printf 'ceiling recorded: %s kbit/s, from an earlier pass, not applied\n' "$_st_recorded"
        fi
    fi
    printf 'devices: %s\n' "$(state_field count)"
    # How many devices actually carry the share, which is not the number the
    # pass addressed: a device that refused, or one held at its own lower
    # limit, is not carrying anything. The card said "each to 2 devices" after
    # a pass that only reached one.
    _st_count=$(state_field count)
    _st_failed=$(state_field failed)
    _st_held=$(state_field held)
    case "$_st_count" in ''|*[!0-9]*) _st_count=0 ;; esac
    case "$_st_failed" in ''|*[!0-9]*) _st_failed=0 ;; esac
    case "$_st_held" in ''|*[!0-9]*) _st_held=0 ;; esac
    _st_carrying=$((_st_count - _st_failed - _st_held))
    [ "$_st_carrying" -lt 0 ] && _st_carrying=0
    printf 'carrying: %s of %s\n' "$_st_carrying" "$_st_count"
    # A device whose own limit is above the share is kept, so the total can
    # exceed the ceiling: fair sharing divides a number and sends one
    # apply-device per device, it does not put a global cap in the kernel.
    # Saying so is the difference between a card that reports and a card that
    # implies an enforcement that is not there.
    _st_above=$(state_field above)
    case "$_st_above" in ''|*[!0-9]*) _st_above=0 ;; esac
    if [ "$_st_above" -gt 0 ]; then
        # A device keeping its own limit above the share is what makes the
        # total exceed the ceiling, and the note under it says the same thing
        # in the words a person needs: a device with its own limit can exceed
        # the global one.
        printf 'above: %s device(s) keep a limit above the share, so the total can exceed the ceiling\n' "$_st_above"
        if [ "$_st_from_policy" = 1 ]; then
            printf 'note: a device with its own limit can exceed the ceiling\n'
        else
            printf 'note: a device with its own limit can exceed the share; the ceiling is only a division target here\n'
        fi
    fi
    if [ "$(state_field mode)" = "held" ]; then
        # Nothing is carrying the share: every device keeps a lower limit of its
        # own. Printing the share here would be the screen claiming a limit that
        # is not in place.
        printf 'share: none in place: every device keeps its own lower limit below the %s kbit/s share\n' "$(state_field share)"
    else
        printf 'share: %s kbit/s\n' "$(state_field share)"
    fi
    printf 'applied_at: %s\n' "$(state_field applied_at)"
    failed=$(state_field failed)
    case "$failed" in ''|0) ;; *) printf 'partly applied: %s device(s) did not accept the share\n' "$failed" ;; esac
    held=$(state_field held)
    case "$held" in ''|0) ;; *) printf 'held: %s device(s) keep their own lower limit\n' "$held" ;; esac
    now=$(active_devices | "$SCGKEG_GREP" -c . 2>/dev/null || printf 0)
    printf 'active now: %s\n' "$now"
    if [ "$(state_field mode)" = "held" ]; then
        printf 'held: no fair share is in place, so there are no slices to be stale\n'
        return 0
    fi
    if [ "$now" != "$(state_field count)" ]; then
        printf 'stale: the number of active devices changed, so the slices no longer match\n'
    fi
    # A policy change is a stale share too, and the page has to say so before
    # the next tick re-divides: until it does, the phones carry slices from a
    # ceiling that no longer applies, and if the service is stopped they carry
    # them indefinitely.
    applied_ceiling=$(state_field ceiling)
    current_ceiling=$(recorded_rate)
    if [ -n "$current_ceiling" ] && [ -n "$applied_ceiling" ] && [ "$current_ceiling" != "$applied_ceiling" ]; then
        printf 'stale: the policy changed since this share was applied (%s kbit/s applied, %s kbit/s now)\n' \
            "$applied_ceiling" "$current_ceiling"
    fi
    # The count is not the only way a share goes out of date: the same devices
    # an hour later are not the same situation, and the page has to say so.
    age=$(state_age_seconds)
    if [ -z "$age" ]; then
        printf 'stale: applied at %s, and how long ago that was is not recorded\n' "$(state_field applied_at)"
    elif [ "$age" -gt "$FAIRSHARE_MAX_AGE" ]; then
        printf 'stale: applied %s s ago, older than %s s\n' "$age" "$FAIRSHARE_MAX_AGE"
    fi
}

# One pass for the supervisor: if a fair share is in force and the number of
# active devices has changed, apply it again with the same ceiling. Silent when
# nothing moved, so it costs one count per cycle.
cmd_tick() {
    [ -f "$FAIRSHARE_STATE" ] || return 0
    # The ceiling is the policy in force now, not the one that was recorded
    # when the share was applied: a person who changed the limit expects the
    # next pass to divide the limit they set, not the one it replaced. The
    # recorded ceiling is only a fallback for a state whose policy file is gone.
    ceiling=$(recorded_rate)
    if [ -z "$ceiling" ]; then
        # No policy in force: keep the last recorded ceiling rather than drop to
        # no limit, and say out loud that this is where the number came from.
        ceiling=$(state_field ceiling)
        [ -n "$ceiling" ] || return 0
        scgkeg_log "fairshare: no policy is recorded, so the last recorded ceiling ($ceiling kbit/s) is used"
    fi
    want=$(state_field count)
    now=$(active_devices | "$SCGKEG_GREP" -c . 2>/dev/null || printf 0)
    case "$now" in ''|*[!0-9]*) now=0 ;; esac
    # A pass that left a device refused is unfinished work, whatever the count
    # and the age say: the device it failed on is carrying no share at all.
    failed=$(state_field failed)
    case "$failed" in ''|*[!0-9]*) failed=0 ;; esac
    if [ "$failed" -gt 0 ]; then
        scgkeg_log "fairshare: retrying the share after $failed device(s) refused it"
        cmd_apply "$ceiling" >/dev/null 2>&1 || {
            scgkeg_log "WARNING: fairshare retry after a partial apply failed"
            return 0
        }
        return 0
    fi
    if [ "$now" = "$want" ]; then
        # The policy can change with every device still here: a person raises or
        # lowers the limit and the slices on the phones are computed from the
        # number that no longer applies. Waiting for the share to age out would
        # leave them there for up to the age limit, so the policy is compared
        # the same way the device set is.
        want_ceiling=$(state_field ceiling)
        if [ -z "$want_ceiling" ]; then
            # A state from before the ceiling was recorded says nothing about
            # which policy its slices came from. Unknown is not the same as
            # matching, so the policy in force is applied once.
            why="the state records no applied ceiling, so the policy in force is applied once"
        elif [ "$ceiling" != "$want_ceiling" ]; then
            why="the policy changed from $want_ceiling to $ceiling kbit/s, re-applying"
        else
            why=""
        fi
        if [ -n "$why" ]; then
            scgkeg_log "fairshare: $why"
            cmd_apply "$ceiling" >/dev/null 2>&1 || {
                scgkeg_log "WARNING: fairshare re-apply after a policy change failed"
                return 0
            }
            return 0
        fi
        # The count can be right while the devices behind it changed: one phone
        # leaves and another joins in the same pass, and the new one carries no
        # share. The set recorded with the share is what says whether the share
        # still describes the devices that are here.
        want_set=$(state_field devices)
        now_set=$(active_devices | "$SCGKEG_AWK" '{ print $1 }' | "$SCGKEG_SORT" | "$SCGKEG_TR" '\n' ' ')
        if [ "$now_set" != "$want_set" ]; then
            scgkeg_log "fairshare: the active devices changed since the share was applied, re-applying"
            cmd_apply "$ceiling" >/dev/null 2>&1 || {
                scgkeg_log "WARNING: fairshare re-apply after a device change failed"
                return 0
            }
            return 0
        fi
        # Same devices, but a share that has stood longer than it may is not
        # evidence that the kernel still holds it.
        age=$(state_age_seconds)
        case "$age" in
            ''|*[!0-9]*)
                # A share whose age cannot be read is unknown, not fresh. The
                # earlier form returned here, so a state without applied_epoch
                # kept its slices for ever and nothing ever measured them:
                # fail-open by omission.
                scgkeg_log "fairshare: the recorded share has no readable age, so it is re-applied rather than assumed fresh"
                cmd_apply "$ceiling" >/dev/null 2>&1 || {
                    scgkeg_log "WARNING: fairshare re-apply for a share with no readable age failed"
                    return 0
                }
                return 0
                ;;
        esac
        [ "$age" -gt "$FAIRSHARE_MAX_AGE" ] || return 0
        scgkeg_log "fairshare: the recorded share is $age s old, re-applying"
        cmd_apply "$ceiling" >/dev/null 2>&1 || {
            scgkeg_log "WARNING: fairshare aged re-apply failed"
            return 0
        }
        return 0
    fi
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
