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
#   emergency-cleanup          manual only: remove the module's own rules
#                              and the policy files that describe them
#   status                     show verified qdisc/class state
#   device-counters [IFACE]    per-device byte counters (V2-A), one row
#                              per MAC: mac|dl_class|dl_bytes|up_prio|
#                              up_bytes|up_drops (read-only, no lock)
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

# Per-process cache file for iface_from_state() (see that function). The
# exit trap below removes it; prune_iface_cache() removes files left by
# processes that died without running their trap (SIGKILL), keyed on a pid
# that is no longer alive.
SCGKEG_IFACE_CACHE_FILE="$SCGKEG_RUN_DIR/iface.$$.cache"

prune_iface_cache() {
    for cache_file in "$SCGKEG_RUN_DIR"/iface.*.cache; do
        [ -e "$cache_file" ] || continue
        [ "$cache_file" = "$SCGKEG_IFACE_CACHE_FILE" ] && continue
        cache_name=${cache_file##*/iface.}
        cache_pid=${cache_name%.cache}
        scgkeg_valid_uint "$cache_pid" || continue
        "$SCGKEG_KILL" -0 "$cache_pid" 2>/dev/null || \
            "$SCGKEG_RM" -f "$cache_file" 2>/dev/null || true
    done
}
prune_iface_cache

qos_cleanup_exit() {
    "$SCGKEG_RM" -f "$SCGKEG_IFACE_CACHE_FILE" 2>/dev/null || true
    scgkeg_lock_release
}
trap 'qos_cleanup_exit' EXIT INT TERM HUP

POLICY_FILE="$SCGKEG_DATA_DIR/global.conf"
DEVICE_FILE="$SCGKEG_DATA_DIR/qos.devices"
# IPv6 siblings of the device records above, one row per address:
#   qos.devices.v6:    addr|kbps|classid|iface|mac|ts (download filter)
#   qos.devices.up.v6: addr|kbps|prio|iface|mac|ts   (upload police)
# A device has one IPv4 address but a SET of IPv6 addresses (stable SLAAC
# plus rotating privacy addresses), so the set lives in its own files
# instead of being folded into the single-IP device.bind record. The
# download filter for every address points at the same HTB class, so
# IPv4+IPv6 download share one cap; upload is policed per protocol, so
# IPv4 and IPv6 upload can each reach the rate (2x in total) — that
# asymmetry is inherent to the two mechanisms and is documented, not
# hidden. See docs/ARCHITECTURE.md.
DEVICE_V6_FILE="$SCGKEG_DATA_DIR/qos.devices.v6"
DEVICE_UP_V6_FILE="$SCGKEG_DATA_DIR/qos.devices.up.v6"
OWNER_FILE="$SCGKEG_DATA_DIR/qos.owner"
ERROR_FILE="$SCGKEG_DATA_DIR/qos.error"
# Why the last IPv6 upload catch-all add failed (kept past clear_error).
UP_V6_ERROR_FILE="$SCGKEG_DATA_DIR/qos.upload-ipv6.error"
# The (iface|rate) the IPv6 upload node was last attempted for; in run/, so
# it is forgotten at boot and a reboot gets a fresh attempt.
UP_V6_TRIED_FILE="$SCGKEG_RUN_DIR/up-ipv6.tried"
# Pre-apply snapshot (V2-N4): the policy in force immediately before the
# apply that is running, so a failed apply can be rolled back to it.
SNAPSHOT_FILE="$SCGKEG_DATA_DIR/qos.snapshot"
# Undo (V2-...): the policy as it stood immediately before the last
# successful change, so one command can take that change back. One level
# only: a new change replaces the point, and a point older than
# UNDO_MAX_SECONDS is refused rather than applied. The pending copy is
# promoted only when the command that made it succeeded, so a change that
# failed (and rolled itself back) never becomes an undo point.
UNDO_DIR="$SCGKEG_DATA_DIR/undo"
UNDO_PENDING="$UNDO_DIR/pending"
UNDO_LAST="$UNDO_DIR/last"
UNDO_MAX_SECONDS="${SCGKEG_UNDO_MAX_SECONDS:-86400}"
# One structured line per rollback / emergency cleanup (D4), last 50 kept.
ROLLBACK_LOG="$SCGKEG_DATA_DIR/qos.rollback.log"
ROLLBACK_LOG_MAX=50
# V2-K: structured "limit lost" events, one line per loss
# (timestamp|scope|reason|detail|state). See record_limit_lost below.
EVENTS_FILE="$SCGKEG_DATA_DIR/qos.events"
SCGKEG_EVENTS_MAX="${SCGKEG_EVENTS_MAX:-20}"
OWNER_UP_FILE="$SCGKEG_DATA_DIR/qos.owner.up"
POLICY_UP_FILE="$SCGKEG_DATA_DIR/global.up.conf"
DEVICE_UP_FILE="$SCGKEG_DATA_DIR/qos.devices.up"
# Recorded fq_codel capability: "supported=1|0" plus the epoch it was
# probed at (see fq_codel_known_unsupported). Written only by a leaf
# install attempt, never by a read.
FQ_CODEL_FILE="$SCGKEG_DATA_DIR/qos.fq_codel"
# Device limits belong to a device, not to an address: kind|mac|kbps|ip, where
# ip is the address the limit is installed on right now ("-" while the device
# is away). Reconcile moves the installed limit when the device gets a new IP.
BIND_FILE="$SCGKEG_DATA_DIR/device.bind"
CLIENTS_FILE="$SCGKEG_DATA_DIR/clients.snapshot"

write_error() (
    printf '%s\n' "$*" >&2
    printf '%s\n' "$*" > "${ERROR_FILE}.new" 2>/dev/null || true
    "$SCGKEG_MV" -f "${ERROR_FILE}.new" "$ERROR_FILE" 2>/dev/null || true
    scgkeg_error "$*"
)

clear_error() (
    "$SCGKEG_RM" -f "$ERROR_FILE" 2>/dev/null || true
)

# --- Connection protection & automatic rollback (V2-N4) -------------------
# Snapshot the policy before an apply, verify the kernel rules by read-back
# (the existing invariant, unchanged), run a real connectivity test, and
# roll back to the previous policy on failure. Kernel verification and
# connectivity verification are separate stages with separate verdicts: a
# limit that is bypassed by IPA offload still passes the connectivity test,
# correctly — bypass is a shaping failure, not a connectivity failure, and
# proof.sh stays the tool that judges whether a limit holds.
#
# Sequence (one shared wrapper, qos_guarded_apply, around the four applies):
#   snapshot -> baseline connectivity test -> install (unchanged) ->
#   kernel verification (unchanged) -> connectivity test ->
#   commit, or rollback on (a) kernel-verification failure, (b) a
#   connectivity failure when the identical baseline passed.
# A failed baseline or an inconclusive test never rolls back: the test
# cannot tell a broken apply from a broken upstream, so the new policy
# stays and the warning is logged. Rollback restores the policy files AND
# the kernel state together, under the same lock, so the next supervisor
# tick cannot re-install the bad policy. Rollback's internal applies run
# with SCGKEG_TIMER_INTERNAL=1 and never touch timers.conf.
#
# If restoring the previous policy itself fails verification, the fallback
# is fail open to no-limit, loudly (D6): the owned rules are cleared, the
# failure is logged as ERROR and written to qos.error, and the policy
# files keep describing the previous policy so the next supervisor tick
# retries the restore. This fallback is PROVISIONAL: it is a safety
# trade-off (a half-installed tree of unknown shape is worse than no
# shaping), not a settled user decision — see the PR body.
#
# Reconcile's own repairs are NOT guarded (D10): reconcile re-applies the
# saved policy, which already passed verification when it was installed,
# and rolling back inside it would need a second notion of "previous".

# Automatic rollback is on by default. settings.conf: rollback_auto=0
# disables it (warnings only, today's behaviour); read at apply time.
qos_rollback_auto() (
    settings_file="$SCGKEG_CONFIG_DIR/settings.conf"
    [ -f "$settings_file" ] || return 0
    [ "$(scgkeg_get_config "$settings_file" rollback_auto 2>/dev/null || true)" = "0" ] && return 1
    return 0
)

# Write data/qos.snapshot from the live policy files plus a live kernel
# capture (diagnostic only, capped at 40 lines). Called before ANY tc
# mutation — including before apply_global deletes the root qdisc on a
# previous interface — so the snapshot never describes a half-moved
# policy. Fails the apply when it cannot be written: an apply without a
# snapshot has no rollback. The snapshot is single-slot and is never part
# of database.sh backup: a stale snapshot must never roll back a newer
# policy, and the backup already is the history.
qos_snapshot_take() (
    snap_trigger="$1"
    snap_iface="$2"
    snap_requested="$3"
    snap_temp="${SNAPSHOT_FILE}.new.$$"
    {
        printf '# SCGKEG pre-apply snapshot — written before any tc mutation, read only by rollback\n'
        printf 'epoch=%s\n' "$(scgkeg_now)"
        printf 'trigger=%s\n' "$snap_trigger"
        printf 'iface=%s\n' "$snap_iface"
        printf 'requested=%s\n' "$snap_requested"
        for snap_pair in "global.conf:$POLICY_FILE" "qos.devices:$DEVICE_FILE" \
            "qos.devices.v6:$DEVICE_V6_FILE" \
            "global.up.conf:$POLICY_UP_FILE" "qos.devices.up:$DEVICE_UP_FILE" \
            "qos.devices.up.v6:$DEVICE_UP_V6_FILE" \
            "qos.owner:$OWNER_FILE" "qos.owner.up:$OWNER_UP_FILE" \
            "device.bind:$BIND_FILE"; do
            snap_section=${snap_pair%%:*}
            snap_file=${snap_pair#*:}
            printf '%s\n' "--- $snap_section"
            if [ -f "$snap_file" ]; then
                "$SCGKEG_CAT" "$snap_file" 2>/dev/null || printf 'ABSENT\n'
            else
                printf 'ABSENT\n'
            fi
        done
        printf '%s\n' '--- kernel'
        {
            scgkeg_tc qdisc show dev "$snap_iface" 2>/dev/null
            scgkeg_tc class show dev "$snap_iface" 2>/dev/null
            scgkeg_tc filter show dev "$snap_iface" parent "$SCGKEG_ROOT_HANDLE" 2>/dev/null
            scgkeg_set_ingress_parent "$snap_iface" 2>/dev/null
            # shellcheck disable=SC2086
            scgkeg_tc filter show dev "$snap_iface" $SCGKEG_INGRESS_PARENT 2>/dev/null
        } | "$SCGKEG_SED" -n '1,40p'
    } > "$snap_temp" 2>/dev/null || { "$SCGKEG_RM" -f "$snap_temp" 2>/dev/null; return 1; }
    "$SCGKEG_CHMOD" 0600 "$snap_temp" 2>/dev/null || true
    "$SCGKEG_MV" -f "$snap_temp" "$SNAPSHOT_FILE" 2>/dev/null || { "$SCGKEG_RM" -f "$snap_temp" 2>/dev/null; return 1; }
    return 0
)

# Print the body of one --- section of the snapshot (verbatim, without the
# marker line), or nothing when the section is missing. A section whose
# file did not exist holds the single line ABSENT.
qos_snapshot_section() (
    section_name="$1"
    [ -f "$SNAPSHOT_FILE" ] || return 1
    "$SCGKEG_AWK" -v sec="--- $section_name" '
        $0 == sec { on = 1; next }
        /^--- / { if (on) exit; on = 0 }
        on { print }
    ' "$SNAPSHOT_FILE" 2>/dev/null
)

# True when the snapshot holds a real policy file for SECTION (not ABSENT,
# not empty).
qos_snapshot_has() (
    has_body=$(qos_snapshot_section "$1" 2>/dev/null) || return 1
    [ -n "$has_body" ] && [ "$has_body" != "ABSENT" ]
)

# Row reader for a snapshot section. A section holds the literal ABSENT when the
# file did not exist at snapshot time; a loop that read the section raw tried to
# apply "ABSENT" as a device address ("per-device IPv4 address required:
# ABSENT") and, in the live-check, failed the restore for a section that simply
# had no rows.
qos_snapshot_rows() (
    qos_snapshot_section "$1" 2>/dev/null | "$SCGKEG_AWK" '$0 != "ABSENT"'
)

# Rewrite one policy file from its snapshot section (atomic temp + rename,
# mode 0600). An ABSENT or empty section removes the file: "no policy" is
# a first-class snapshot, and rolling back to it means clearing.
qos_snapshot_restore_file() (
    restore_section="$1"
    restore_target="$2"
    restore_body=$(qos_snapshot_section "$restore_section" 2>/dev/null) || return 1
    if [ -z "$restore_body" ] || [ "$restore_body" = "ABSENT" ]; then
        "$SCGKEG_RM" -f "$restore_target" 2>/dev/null || true
        return 0
    fi
    scgkeg_atomic_write "$restore_target" "$restore_body"
)

# The files that hold policy. Undo restores exactly this set, and a file that
# did not exist when the point was taken is removed by the restore, so an
# undo cannot leave a stale row behind.
undo_files() {
    printf '%s\n' "$POLICY_FILE" "$DEVICE_FILE" "$DEVICE_V6_FILE" \
        "$POLICY_UP_FILE" "$DEVICE_UP_FILE" "$DEVICE_UP_V6_FILE" \
        "$OWNER_FILE" "$OWNER_UP_FILE" "$BIND_FILE"
}

# Take the pre-change copy. $1 is the dotted action, $2 the detail; both are
# kept so `undo-info` can say what the point would take back.
undo_capture_or_warn() {
    # One entry point for the call sites: a capture that fails leaves no point
    # at all, and the older point is dropped too, because it describes an older
    # change and an undo would take back more than the user asked for.
    undo_capture "$@" && return 0
    "$SCGKEG_RM" -rf "$UNDO_LAST" "$UNDO_PENDING" 2>/dev/null || true
    scgkeg_warn "no undo point for this change"
    scgkeg_audit qos.undo-point-missing "${1:-change}"
    return 0
}

undo_capture() {
    _uc_action="${1:-change}"
    _uc_detail="${2:-}"
    "$SCGKEG_RM" -rf "$UNDO_PENDING" 2>/dev/null || true
    "$SCGKEG_MKDIR" -p "$UNDO_PENDING" 2>/dev/null || return 1
    # The manifest is what makes a restore safe. Without it, "the point has no
    # copy of this file" and "this file did not exist when the point was taken"
    # are the same thing, and a restore that removes every file it has no copy
    # of deletes policy the change never touched.
    : > "$UNDO_PENDING/files" 2>/dev/null || { "$SCGKEG_RM" -rf "$UNDO_PENDING"; return 1; }
    for _uc_file in $(undo_files); do
        _uc_base=$(basename "$_uc_file")
        if [ -f "$_uc_file" ]; then
            if "$SCGKEG_CP" "$_uc_file" "$UNDO_PENDING/$_uc_base" 2>/dev/null; then
                printf '%s|1\n' "$_uc_base" >> "$UNDO_PENDING/files" || { "$SCGKEG_RM" -rf "$UNDO_PENDING"; return 1; }
            else
                # A file that exists but could not be copied is a failed
                # capture, not a file that was absent: no point at all.
                "$SCGKEG_RM" -rf "$UNDO_PENDING"
                return 1
            fi
        else
            printf '%s|0\n' "$_uc_base" >> "$UNDO_PENDING/files" || { "$SCGKEG_RM" -rf "$UNDO_PENDING"; return 1; }
        fi
    done
    _uc_now=$("$SCGKEG_DATE" -u '+%s' 2>/dev/null || true)
    case "$_uc_now" in ''|*[!0-9]*) _uc_now=0 ;; esac
    printf 'epoch=%s\naction=%s\ndetail=%s\n' "$_uc_now" "$_uc_action" "$_uc_detail" \
        > "$UNDO_PENDING/meta" 2>/dev/null || return 1
    "$SCGKEG_CHMOD" 0700 "$UNDO_DIR" "$UNDO_PENDING" 2>/dev/null || true
    "$SCGKEG_CHMOD" 0600 "$UNDO_PENDING/meta" 2>/dev/null || true
    return 0
}

# The change succeeded: its pre-state becomes the undo point.
undo_promote() {
    [ -d "$UNDO_PENDING" ] || return 0
    "$SCGKEG_RM" -rf "$UNDO_LAST" 2>/dev/null || true
    if ! "$SCGKEG_MV" -f "$UNDO_PENDING" "$UNDO_LAST" 2>/dev/null; then
        # The change itself succeeded. Reporting the whole command as failed
        # would invite a retry that applies it twice, so this says what is
        # true: the change is in force, and there is no undo point for it.
        "$SCGKEG_RM" -rf "$UNDO_PENDING" 2>/dev/null || true
        scgkeg_warn "the change was applied, but no undo point could be kept"
        scgkeg_audit qos.undo-point-failed "${_uc_action:-change}"
        return 0
    fi
    "$SCGKEG_CHMOD" 0700 "$UNDO_LAST" 2>/dev/null || true
    return 0
}

# The change failed and rolled itself back: there is nothing to undo.
undo_discard() {
    "$SCGKEG_RM" -rf "$UNDO_PENDING" 2>/dev/null || true
    return 0
}

# What the point holds, without changing anything.
undo_info() (
    [ -d "$UNDO_LAST" ] || { printf 'nothing to undo\n'; return 0; }
    _ui_epoch=$("$SCGKEG_SED" -n 's/^epoch=//p' "$UNDO_LAST/meta" 2>/dev/null)
    _ui_action=$("$SCGKEG_SED" -n 's/^action=//p' "$UNDO_LAST/meta" 2>/dev/null)
    _ui_detail=$("$SCGKEG_SED" -n 's/^detail=//p' "$UNDO_LAST/meta" 2>/dev/null)
    _ui_now=$("$SCGKEG_DATE" -u '+%s' 2>/dev/null || true)
    case "$_ui_now" in ''|*[!0-9]*) _ui_now=0 ;; esac
    case "$_ui_epoch" in ''|*[!0-9]*) _ui_epoch=0 ;; esac
    _ui_age=$((_ui_now - _ui_epoch))
    [ "$_ui_age" -ge 0 ] || _ui_age=0
    printf 'change: %s %s\n' "${_ui_action:-unknown}" "${_ui_detail:-}"
    printf 'age: %ss\n' "$_ui_age"
    if [ "$_ui_age" -gt "$UNDO_MAX_SECONDS" ]; then
        printf 'state: expired (the point is older than %ss and will be refused)\n' "$UNDO_MAX_SECONDS"
    else
        printf 'state: usable for another %ss\n' "$((UNDO_MAX_SECONDS - _ui_age))"
    fi
    _ui_files=""
    for _ui_path in "$UNDO_LAST"/*; do
        [ -f "$_ui_path" ] || continue
        _ui_name=$(basename "$_ui_path")
        [ "$_ui_name" = meta ] && continue
        _ui_files="$_ui_files$_ui_name "
    done
    printf 'files: %s\n' "$_ui_files"
)

# Take the last change back. Restores the files, then runs reconcile so the
# kernel matches them: the files and the kernel are never left disagreeing.
# On a partial restore the point is kept (so it can be retried) and the
# command exits non-zero naming what did not come back.
undo_apply() (
    [ -d "$UNDO_LAST" ] || { printf 'nothing to undo: no change recorded since the last undo\n' >&2; return 1; }
    _ua_epoch=$("$SCGKEG_SED" -n 's/^epoch=//p' "$UNDO_LAST/meta" 2>/dev/null)
    _ua_action=$("$SCGKEG_SED" -n 's/^action=//p' "$UNDO_LAST/meta" 2>/dev/null)
    _ua_detail=$("$SCGKEG_SED" -n 's/^detail=//p' "$UNDO_LAST/meta" 2>/dev/null)
    _ua_now=$("$SCGKEG_DATE" -u '+%s' 2>/dev/null || true)
    case "$_ua_now" in ''|*[!0-9]*) _ua_now=0 ;; esac
    case "$_ua_epoch" in ''|*[!0-9]*) _ua_epoch=0 ;; esac
    _ua_age=$((_ua_now - _ua_epoch))
    if [ "$_ua_age" -gt "$UNDO_MAX_SECONDS" ]; then
        printf 'refused: the undo point is %ss old, past the %ss limit. Nothing was changed.\n' \
            "$_ua_age" "$UNDO_MAX_SECONDS" >&2
        return 1
    fi
    if [ ! -f "$UNDO_LAST/files" ]; then
        printf 'refused: this undo point has no list of the files it holds, so there is no way to tell which files it should remove. Nothing was changed.\n' >&2
        return 1
    fi
    _ua_failed=""
    while IFS='|' read -r _ua_base _ua_present; do
        [ -n "$_ua_base" ] || continue
        case "$_ua_base" in */*|*..*) _ua_failed="$_ua_failed $_ua_base"; continue ;; esac
        _ua_file=""
        for _ua_candidate in $(undo_files); do
            if [ "$(basename "$_ua_candidate")" = "$_ua_base" ]; then
                _ua_file=$_ua_candidate
                break
            fi
        done
        [ -n "$_ua_file" ] || { _ua_failed="$_ua_failed $_ua_base"; continue; }
        if [ "$_ua_present" = "1" ]; then
            if "$SCGKEG_CP" "$UNDO_LAST/$_ua_base" "$_ua_file.undo" 2>/dev/null \
                && "$SCGKEG_MV" -f "$_ua_file.undo" "$_ua_file" 2>/dev/null; then
                "$SCGKEG_CHMOD" 0600 "$_ua_file" 2>/dev/null || true
            else
                _ua_failed="$_ua_failed $_ua_base"
                "$SCGKEG_RM" -f "$_ua_file.undo" 2>/dev/null || true
            fi
        elif [ "$_ua_present" = "0" ]; then
            # The manifest says this file did not exist before the change, so
            # the change created it and taking the change back removes it.
            "$SCGKEG_RM" -f "$_ua_file" 2>/dev/null || _ua_failed="$_ua_failed $_ua_base"
        else
            _ua_failed="$_ua_failed $_ua_base"
        fi
    done < "$UNDO_LAST/files"
    # Make the kernel match the files we just restored. A reconcile that fails
    # leaves the files and the kernel disagreeing, which is a partial undo, not
    # a success.
    reconcile >/dev/null 2>&1 || _ua_failed="$_ua_failed reconcile"
    if [ -n "$_ua_failed" ]; then
        printf 'partial: these did not come back:%s\n' "$_ua_failed" >&2
        printf 'the undo point is kept so this can be retried; the kernel was reconciled to the files that did\n' >&2
        scgkeg_audit qos.undo-partial "${_ua_action:-change} failed:$_ua_failed"
        return 1
    fi
    "$SCGKEG_RM" -rf "$UNDO_LAST" 2>/dev/null || true
    scgkeg_audit qos.undo "${_ua_action:-change} ${_ua_detail:-}"
    printf 'undone: %s %s\n' "${_ua_action:-change}" "${_ua_detail:-}"
    return 0
)

# The previous rate (kbit/s, or "none") the snapshot records for TRIGGER:
# the global rate for a global apply, the device's old rate for a device
# apply. Used for the rollback log line only — never as a restore target.
qos_snapshot_previous() (
    prev_trigger="$1"
    prev_key="${2:-}"
    case "$prev_trigger" in
        apply-global)
            prev_value=$(qos_snapshot_section global.conf 2>/dev/null | "$SCGKEG_SED" -n 's/^LIMIT_KPS=//p')
            ;;
        apply-device)
            prev_value=$(qos_snapshot_section qos.devices 2>/dev/null | "$SCGKEG_AWK" -F'|' -v ip="$prev_key" '$1 == ip { print $2; exit }' 2>/dev/null)
            ;;
        apply-global-up)
            prev_value=$(qos_snapshot_section global.up.conf 2>/dev/null | "$SCGKEG_SED" -n 's/^LIMIT_KPS=//p')
            ;;
        apply-device-up)
            prev_value=$(qos_snapshot_section qos.devices.up 2>/dev/null | "$SCGKEG_AWK" -F'|' -v ip="$prev_key" '$1 == ip { print $2; exit }' 2>/dev/null)
            ;;
        *) prev_value="" ;;
    esac
    [ -n "$prev_value" ] || prev_value=none
    printf '%s\n' "$prev_value"
)

# One structured rollback-log line, kept to the last ROLLBACK_LOG_MAX:
#   epoch|trigger|iface|requested_kbps|previous_kbps|reason|baseline|after|restore_ok
qos_rollback_log() (
    log_trigger="$1"; log_iface="$2"; log_requested="$3"; log_previous="$4"
    log_reason="$5"; log_baseline="$6"; log_after="$7"; log_ok="$8"
    log_reason=$(printf '%s' "$log_reason" | "$SCGKEG_TR" '|\n' '  ' | "$SCGKEG_SED" 's/  */ /g')
    log_line="$(scgkeg_now)|$log_trigger|$log_iface|$log_requested|$log_previous|$log_reason|$log_baseline|$log_after|$log_ok"
    printf '%s\n' "$log_line" >> "$ROLLBACK_LOG" 2>/dev/null || return 1
    log_temp="${ROLLBACK_LOG}.new.$$"
    "$SCGKEG_TAIL" -n "$ROLLBACK_LOG_MAX" "$ROLLBACK_LOG" > "$log_temp" 2>/dev/null && \
        "$SCGKEG_MV" -f "$log_temp" "$ROLLBACK_LOG" 2>/dev/null
    return 0
)

# Record one IPv6 coverage gap the live-check found. With a gap file the
# gap makes the state partial: the IPv4 policy matched and the node is
# missing, which is a coverage fact about this kernel, never a reason to
# clear the IPv4 rules. Without one (binary mode) it fails the check.
st_v6_gap() {
    gap_file="${1:-}"; gap_what="${2:-}"
    [ -n "$gap_file" ] || return 1
    printf '%s\n' "$gap_what" >> "$gap_file" 2>/dev/null || return 1
    return 0
}

# Three-state live-check. Prints one word:
#   full     every recorded rule is live, both protocols
#   partial  every IPv4 rule is live; at least one IPv6 node the snapshot
#            recorded is missing, and the gap is listed in the gap file
#            (the kernel could not reinstall it, or it was lost and the
#            next tick repairs it) — the IPv4 limit stays exactly as it is
#   failed   an IPv4 rule does not match: the previous policy is not
#            restored and the caller must not claim it is
# Args: iface [gap_file]. A node this kernel cannot install is a coverage
# fact, not a restore failure: fail-opening on it would delete a limit the
# device still has (M24).
qos_live_snapshot_state() (
    check_iface="${1:-}"
    st_partial_file="${2:-}"
    if qos_snapshot_has global.conf; then
        snap_rate=$(qos_snapshot_section global.conf 2>/dev/null | "$SCGKEG_SED" -n 's/^LIMIT_KPS=//p')
        snap_iface=$(qos_snapshot_section global.conf 2>/dev/null | "$SCGKEG_SED" -n 's/^IFACE=//p')
        [ -n "$snap_rate" ] && [ -n "$snap_iface" ] || return 1
        global_state_ok "$snap_iface" "$snap_rate" || return 1
        if qos_snapshot_has qos.devices; then
            snap_devices=$(qos_snapshot_rows qos.devices)
            # The device's recorded v6 download filters are part of the
            # previous policy too. The snapshot carries them (qos.devices.v6)
            # but the check compared only the IPv4 class, so a restore that
            # could not put a v6 filter back still read as full. A missing
            # v6 node is a coverage fact: partial, the device named, and the
            # IPv4 class left exactly as it is.
            snap_dev_v6=$(qos_snapshot_rows qos.devices.v6)
            # shellcheck disable=SC2086
            for dev_row in $snap_devices; do
                dev_ip=${dev_row%%|*}; dev_rest=${dev_row#*|}
                dev_kbps=${dev_rest%%|*}; dev_rest=${dev_rest#*|}
                dev_class=${dev_rest%%|*}; dev_rest=${dev_rest#*|}
                dev_if=${dev_rest%%|*}
                [ -n "$dev_ip" ] || continue
                device_state_ok "$dev_if" "$dev_ip" "$dev_class" "$dev_kbps" || return 1
                # The want-list cannot come from the record alone: a device
                # that has a v6 address but no recorded v6 state is unknown
                # coverage, not full, and the record cannot vouch for what
                # it does not contain. The live MAC-to-IPv6 table (the same
                # source the repair path uses) is consulted too. A device
                # with no v6 address at all stays full: nothing to cover.
                dev_mac=$(printf '%s\n' "$snap_dev_v6" | "$SCGKEG_AWK" -F'|' -v c="$dev_class" -v f="$dev_if" '$3 == c && $4 == f && $5 != "" { print $5; exit }' 2>/dev/null)
                [ -n "$dev_mac" ] || dev_mac=$(bind_mac_for_ip "$dev_ip" 2>/dev/null || true)
                dev_want=$(printf '%s\n' \
                    "$(printf '%s\n' "$snap_dev_v6" | "$SCGKEG_AWK" -F'|' -v c="$dev_class" -v f="$dev_if" '$3 == c && $4 == f && $1 != "" { print $1 }' 2>/dev/null)" \
                    "$(scgkeg_ipv6_addrs_for_mac "$dev_mac" 2>/dev/null || true)" | \
                    "$SCGKEG_AWK" 'NF && !seen[$0]++' 2>/dev/null)
                for dev_v6 in $dev_want; do
                    scgkeg_filter_has_ip "$dev_if" "$SCGKEG_ROOT_HANDLE" "$dev_v6" "$dev_class" ipv6 || \
                        st_v6_gap "$st_partial_file" "$dev_ip(download,v6)" || return 1
                done
            done
        fi
    else
        # No download policy in the snapshot: no owned root may remain on
        # the snapshot owner interface or on the interface the apply ran
        # on. Only the owner record proves ownership — an htb root with
        # the module handle that another tool installed is foreign, and
        # this check must never mistake it for ours.
        snap_owner=$(qos_snapshot_section qos.owner 2>/dev/null | "$SCGKEG_SED" -n 's/^iface=//p')
        for cand in "$snap_owner" "$check_iface"; do
            [ -n "$cand" ] || continue
            scgkeg_iface_exists "$cand" || continue
            is_owned_root "$cand" 2>/dev/null && return 1
        done
    fi
    if qos_snapshot_has global.up.conf; then
        snap_up_rate=$(qos_snapshot_section global.up.conf 2>/dev/null | "$SCGKEG_SED" -n 's/^LIMIT_KPS=//p')
        snap_up_iface=$(qos_snapshot_section global.up.conf 2>/dev/null | "$SCGKEG_SED" -n 's/^IFACE=//p')
        [ -n "$snap_up_rate" ] && [ -n "$snap_up_iface" ] || return 1
        if ! scgkeg_iface_exists "$snap_up_iface"; then
            # The interface the recorded policy lived on is gone: the policy
            # cannot be verified either way. That is a named coverage fact,
            # never a silent pass and never a reason to clear the rules that
            # are still in place on another interface.
            st_v6_gap "$st_partial_file" "global(upload,iface-missing:$snap_up_iface)" || return 1
            snap_up_iface=""
        fi
        [ -z "$snap_up_iface" ] || ingress_global_single "$snap_up_iface" "$snap_up_rate" || return 1
        # A v6 catch-all is required only when the snapshot's own policy says
        # IPV6=full: a snapshot holding partial-ipv6 records a failed v6 add,
        # and demanding a node for it made every rollback read as "did not
        # match" and fail open (review 3.3).
        snap_up_v6=$(qos_snapshot_section global.up.conf 2>/dev/null | "$SCGKEG_SED" -n 's/^IPV6=//p')
        case "$snap_up_v6" in
            full)
                ingress_global_single "$snap_up_iface" "$snap_up_rate" ipv6 || \
                    st_v6_gap "$st_partial_file" "global(upload,v6)" || return 1
                ;;
            partial-ipv6|unsupported)
                # The snapshot itself records that IPv6 upload was never fully
                # installed on this kernel. Restoring it cannot make it full,
                # so the restore is partial by definition — it used to read as
                # full because the v6 node was simply not required. Binary
                # mode (the wrapper's "did the apply change anything" test)
                # keeps its old answer: the coverage is what it was.
                if [ -n "$st_partial_file" ]; then
                    st_v6_gap "$st_partial_file" "global(upload,v6)" || return 1
                fi
                ;;
        esac
        if qos_snapshot_has qos.devices.up; then
            snap_up_devices=$(qos_snapshot_rows qos.devices.up)
            snap_up_dev_v6=$(qos_snapshot_rows qos.devices.up.v6)
            # shellcheck disable=SC2086
            for up_row in $snap_up_devices; do
                up_ip=${up_row%%|*}; up_rest=${up_row#*|}
                up_kbps=${up_rest%%|*}; up_rest=${up_rest#*|}
                up_prio=${up_rest%%|*}; up_rest=${up_rest#*|}
                up_if=${up_rest%%|*}
                [ -n "$up_ip" ] || continue
                if ! scgkeg_iface_exists "$up_if"; then
                    # A recorded device row whose interface is gone: the same
                    # named coverage fact as the global branch, not a silent
                    # skip and not a reason to clear the rules that remain.
                    st_v6_gap "$st_partial_file" "$up_ip(upload,iface-missing:$up_if)" || return 1
                    continue
                fi
                ingress_device_single "$up_if" "$up_prio" "$up_ip" "$up_kbps" || return 1
                # The v6 siblings are the device's recorded v6 addresses, never
                # its IPv4 address (review 3.3): a v4 address can never match a
                # `match ip6 src <addr>/128` node.
                for up_v6 in $(printf '%s\n' "$snap_up_dev_v6" | "$SCGKEG_AWK" -F'|' -v p="$up_prio" -v f="$up_if" '$3 == p && $4 == f && $1 != "" { print $1 }' 2>/dev/null); do
                    ingress_device_single "$up_if" "$up_prio" "$up_v6" "$up_kbps" ipv6 || \
                        st_v6_gap "$st_partial_file" "$up_ip(upload,v6)" || return 1
                done
            done
        fi
    else
        # No catch-all upload policy in the snapshot: every recorded
        # device upload filter must be gone, and no police node may sit
        # at the catch-all prio on the interface the apply ran on (the
        # failed apply could have installed one without saving ownership
        # yet; the apply's foreign-filter guard means a node there is
        # ours, not another tool's).
        # Each recorded per-device cap must still be installed: those filters
        # ARE the previous policy. Demanding they be gone made every
        # per-device-only rollback read as a mismatch and fail open, wiping the
        # cap (review 3.3).
        snap_up_rows=$(qos_snapshot_rows qos.devices.up)
        snap_up_dev_v6=$(qos_snapshot_rows qos.devices.up.v6)
        # shellcheck disable=SC2086
        for up_row in $snap_up_rows; do
            up_ip=${up_row%%|*}; up_rest=${up_row#*|}
            up_kbps=${up_rest%%|*}; up_rest=${up_rest#*|}
            up_prio=${up_rest%%|*}; up_rest=${up_rest#*|}
            up_if=${up_rest%%|*}
            [ -n "$up_ip" ] || continue
            if ! scgkeg_iface_exists "$up_if"; then
                # Same condition as the global branch above: name it, do not
                # skip it silently, and do not fail the restore over it.
                st_v6_gap "$st_partial_file" "$up_ip(upload,iface-missing:$up_if)" || return 1
                continue
            fi
            ingress_device_single "$up_if" "$up_prio" "$up_ip" "$up_kbps" || return 1
            for up_v6 in $(printf '%s\n' "$snap_up_dev_v6" | "$SCGKEG_AWK" -F'|' -v p="$up_prio" -v f="$up_if" '$3 == p && $4 == f && $1 != "" { print $1 }' 2>/dev/null); do
                ingress_device_single "$up_if" "$up_prio" "$up_v6" "$up_kbps" ipv6 || \
                    st_v6_gap "$st_partial_file" "$up_ip(upload,v6)" || return 1
            done
        done
        if [ -n "$check_iface" ] && scgkeg_iface_exists "$check_iface" && ingress_present "$check_iface" 2>/dev/null; then
            [ "$(scgkeg_ingress_police_count "$check_iface" "$SCGKEG_INGRESS_GLOBAL_PRIO" ip 2>/dev/null || echo 1)" = "0" ] || return 1
            if [ "$(scgkeg_ingress_police_count "$check_iface" "$SCGKEG_INGRESS_GLOBAL_PRIO" ipv6 2>/dev/null || echo 1)" != "0" ]; then
                st_v6_gap "$st_partial_file" "global(upload,v6)" || return 1
            fi
        fi
    fi
    if [ -n "$st_partial_file" ] && [ -s "$st_partial_file" ]; then
        printf 'partial\n'
    else
        printf 'full\n'
    fi
    return 0
)

# Kernel only: remove the recorded device classes/filters and the owned
# root. No state file is touched — the caller has already restored the
# policy files from the snapshot (rollback), or the files must stay so
# the next supervisor tick retries the restore (fail open).
qos_clear_owned_down_kernel() (
    cd_iface="${1:-}"
    if [ -f "$DEVICE_FILE" ]; then
        while IFS='|' read -r dip dkbps dclass dif dts; do
            [ -n "$dip" ] || continue
            [ -n "$dclass" ] || continue
            scgkeg_iface_exists "$dif" || continue
            scgkeg_tc filter del dev "$dif" parent "$SCGKEG_ROOT_HANDLE" prio "${dclass#1:}" u32 2>/dev/null || true
            scgkeg_tc class del dev "$dif" classid "$dclass" 2>/dev/null || true
        done < "$DEVICE_FILE"
    fi
    cd_owner=$(scgkeg_get_config "$OWNER_FILE" iface 2>/dev/null || true)
    for cd_cand in "$cd_owner" "$cd_iface"; do
        [ -n "$cd_cand" ] || continue
        scgkeg_iface_exists "$cd_cand" || continue
        is_owned_root "$cd_cand" || continue
        scgkeg_tc qdisc del dev "$cd_cand" root 2>/dev/null || true
    done
    return 0
)

# Re-install the kernel state the snapshot describes, through the normal
# apply/clear functions (never raw tc replays): they carry the
# delete-then-add install, the foreign-qdisc refusal and the read-back
# verification. Device upload rows are re-applied explicitly — unlike the
# download side, apply_global_up does not re-apply them.
qos_restore_kernel() (
    rk_iface="$1"
    if qos_snapshot_has global.conf; then
        rk_rate=$(qos_snapshot_section global.conf 2>/dev/null | "$SCGKEG_SED" -n 's/^LIMIT_KPS=//p')
        rk_siface=$(qos_snapshot_section global.conf 2>/dev/null | "$SCGKEG_SED" -n 's/^IFACE=//p')
        if [ -n "$rk_rate" ] && [ -n "$rk_siface" ]; then
            apply_global "$rk_rate" "$rk_siface" >/dev/null 2>&1 || \
                scgkeg_log "rollback: could not re-apply the previous global policy on $rk_siface"
            # apply_global re-applies recorded device classes; repair any
            # it missed instead of assuming it.
            rk_devices=$(qos_snapshot_rows qos.devices)
            # shellcheck disable=SC2086
            for rk_row in $rk_devices; do
                rk_ip=${rk_row%%|*}; rk_rest=${rk_row#*|}
                rk_kbps=${rk_rest%%|*}; rk_rest=${rk_rest#*|}
                rk_class=${rk_rest%%|*}; rk_rest=${rk_rest#*|}
                rk_dif=${rk_rest%%|*}
                [ -n "$rk_ip" ] || continue
                device_state_ok "$rk_dif" "$rk_ip" "$rk_class" "$rk_kbps" 2>/dev/null || \
                    apply_device "$rk_ip" "$rk_kbps" "$rk_dif" >/dev/null 2>&1 || \
                    scgkeg_log "rollback: could not re-apply the previous limit of $rk_ip"
            done
        fi
    else
        qos_clear_owned_down_kernel "$rk_iface" || true
        # A snapshot with device rows but no global policy should not
        # happen (a device limit always builds the tree, recorded as
        # devices-only); restore the rows anyway, through the normal path.
        rk_devices=$(qos_snapshot_rows qos.devices)
        # shellcheck disable=SC2086
        for rk_row in $rk_devices; do
            rk_ip=${rk_row%%|*}; rk_rest=${rk_row#*|}
            rk_kbps=${rk_rest%%|*}; rk_rest=${rk_rest#*|}
            rk_dif=${rk_rest#*|}; rk_dif=${rk_dif%%|*}
            [ -n "$rk_ip" ] || continue
            apply_device "$rk_ip" "$rk_kbps" "$rk_dif" >/dev/null 2>&1 || \
                scgkeg_log "rollback: could not re-apply the previous limit of $rk_ip"
        done
    fi
    if qos_snapshot_has global.up.conf; then
        rk_up_rate=$(qos_snapshot_section global.up.conf 2>/dev/null | "$SCGKEG_SED" -n 's/^LIMIT_KPS=//p')
        rk_up_iface=$(qos_snapshot_section global.up.conf 2>/dev/null | "$SCGKEG_SED" -n 's/^IFACE=//p')
        if [ -n "$rk_up_rate" ] && [ -n "$rk_up_iface" ]; then
            apply_global_up "$rk_up_rate" "$rk_up_iface" >/dev/null 2>&1 || \
                scgkeg_log "rollback: could not re-apply the previous upload policy on $rk_up_iface"
        fi
    else
        rk_up_owner=$(qos_snapshot_section qos.owner.up 2>/dev/null | "$SCGKEG_SED" -n 's/^iface=//p')
        remove_owned_upload_filters "$rk_up_owner" >/dev/null 2>&1 || true
    fi
    rk_up_devices=$(qos_snapshot_rows qos.devices.up)
    # shellcheck disable=SC2086
    for rk_row in $rk_up_devices; do
        rk_ip=${rk_row%%|*}; rk_rest=${rk_row#*|}
        rk_kbps=${rk_rest%%|*}; rk_rest=${rk_rest#*|}
        rk_prio=${rk_rest%%|*}; rk_rest=${rk_rest#*|}
        rk_dif=${rk_rest%%|*}
        [ -n "$rk_ip" ] || continue
        # device_up_matches, not ingress_device_single: the recorded policy is
        # the IPv4 node plus one v6 node per recorded v6 address, so a device
        # whose v6 sibling is missing gets repaired here instead of reading as
        # "already restored" (which failed the live-check and failed open).
        device_up_matches "$rk_dif" "$rk_prio" "$rk_ip" "$rk_kbps" 2>/dev/null || \
            apply_device_up "$rk_ip" "$rk_kbps" "$rk_dif" >/dev/null 2>&1 || \
            scgkeg_log "rollback: could not re-apply the previous upload limit of $rk_ip"
    done
    return 0
)

# Remove what the failed (or connectivity-rejected) apply installed that
# the restore itself cannot reach: a root qdisc or police filter on an
# interface the previous policy does not cover, and a class/filter for a
# device the snapshot has no record for. Every deletion is gated on proof
# the apply put it there: the apply succeeded, or the kernel state changed
# across the apply (pre/post markers from the wrapper), and — for a
# device filter — the filter matches that device. Nothing foreign is ever
# deleted on this evidence alone.
qos_rollback_sweep() (
    sw_trigger="$1"; sw_iface="$2"; sw_key="${3:-}"; sw_apply_rc="${4:-1}"
    sw_pre_root="${5:-}"; sw_post_root="${6:-}"
    sw_up_prio="${7:-}"; sw_pre_up="${8:-0}"; sw_post_up="${9:-0}"
    sw_down_minor="${10:-}"; sw_pre_down="${11:-0}"; sw_post_down="${12:-0}"
    [ -n "$sw_iface" ] || return 0
    # 1. Cross-interface root: the apply installed an htb root on an
    #    interface the previous policy does not cover.
    sw_snap_iface=$(qos_snapshot_section global.conf 2>/dev/null | "$SCGKEG_SED" -n 's/^IFACE=//p')
    [ -n "$sw_snap_iface" ] || sw_snap_iface=$(qos_snapshot_section qos.owner 2>/dev/null | "$SCGKEG_SED" -n 's/^iface=//p')
    if [ "$sw_iface" != "$sw_snap_iface" ] && scgkeg_iface_exists "$sw_iface"; then
        sw_kind=$(scgkeg_root_qdisc_kind "$sw_iface" 2>/dev/null || true)
        sw_handle=$(scgkeg_root_handle "$sw_iface" 2>/dev/null || true)
        if [ "$sw_kind" = "htb" ] && [ "$sw_handle" = "$SCGKEG_ROOT_HANDLE" ]; then
            if [ "$sw_apply_rc" = "0" ] || [ "$sw_pre_root" != "$sw_post_root" ]; then
                scgkeg_tc qdisc del dev "$sw_iface" root 2>/dev/null || true
                scgkeg_log "rollback: removed the apply's root qdisc from $sw_iface (previous policy is on ${sw_snap_iface:-none})"
            fi
        fi
    fi
    # 2. Cross-interface upload filter: same, for the ingress hook.
    sw_snap_up=$(qos_snapshot_section global.up.conf 2>/dev/null | "$SCGKEG_SED" -n 's/^IFACE=//p')
    [ -n "$sw_snap_up" ] || sw_snap_up=$(qos_snapshot_section qos.owner.up 2>/dev/null | "$SCGKEG_SED" -n 's/^iface=//p')
    if [ "$sw_iface" != "$sw_snap_up" ] && [ -n "$sw_up_prio" ] && scgkeg_iface_exists "$sw_iface" && ingress_present "$sw_iface" 2>/dev/null; then
        if [ "$sw_apply_rc" = "0" ] || [ "${sw_post_up:-0}" -gt "${sw_pre_up:-0}" ] 2>/dev/null; then
            if [ "$sw_trigger" = "apply-device-up" ]; then
                # If the snapshot records this device cap and the live filter
                # now matches that record, the restore reinstalled the previous
                # policy — sweeping it here would leave the device with no cap
                # at all (review 3.3, fail-open by sweep).
                sw_snap_kbps=$(qos_snapshot_section qos.devices.up 2>/dev/null | "$SCGKEG_AWK" -F'|' -v ip="$sw_key" -v p="$sw_up_prio" '$1 == ip && $3 == p { print $2; exit }' 2>/dev/null || true)
                if [ -n "$sw_snap_kbps" ] && ingress_device_single "$sw_iface" "$sw_up_prio" "$sw_key" "$sw_snap_kbps" 2>/dev/null; then
                    :
                elif scgkeg_ingress_has_ip "$sw_iface" "$sw_up_prio" "$sw_key" ip 2>/dev/null; then
                    scgkeg_ingress_del_pref "$sw_iface" "$sw_up_prio" 2>/dev/null || \
                        scgkeg_log "WARNING: rollback sweep could not delete the apply's upload filter for $sw_key at prio $sw_up_prio from $sw_iface — delete it by hand: tc filter del dev $sw_iface ingress pref $sw_up_prio"
                    scgkeg_log "rollback: removed the apply's upload filter for $sw_key from $sw_iface"
                fi
            else
                scgkeg_ingress_del "$sw_iface" "$sw_up_prio" 2>/dev/null || true
                scgkeg_log "rollback: removed the apply's upload filter at prio $sw_up_prio from $sw_iface"
            fi
        fi
    fi
    # 3. Same-interface new-device download leftover: the apply installed
    #    a class and filter for a device the snapshot has no record for,
    #    so the restore never touched them.
    if [ "$sw_trigger" = "apply-device" ] && [ -n "$sw_key" ] && [ -n "$sw_down_minor" ]; then
        sw_has_row=$(qos_snapshot_section qos.devices 2>/dev/null | "$SCGKEG_AWK" -F'|' -v ip="$sw_key" '$1 == ip { print 1; exit }' 2>/dev/null || true)
        if [ "$sw_has_row" != "1" ] && [ "${sw_post_down:-0}" -gt "${sw_pre_down:-0}" ] 2>/dev/null; then
            if scgkeg_filter_has_ip "$sw_iface" "$SCGKEG_ROOT_HANDLE" "$sw_key" "1:$sw_down_minor" 2>/dev/null; then
                scgkeg_tc filter del dev "$sw_iface" parent "$SCGKEG_ROOT_HANDLE" prio "$sw_down_minor" u32 2>/dev/null || true
                scgkeg_tc class del dev "$sw_iface" classid "1:$sw_down_minor" 2>/dev/null || true
                scgkeg_log "rollback: removed the apply's unrecorded class 1:$sw_down_minor for $sw_key from $sw_iface"
            fi
        fi
    fi
    # 4. Same-interface new-device upload leftover.
    if [ "$sw_trigger" = "apply-device-up" ] && [ -n "$sw_key" ] && [ -n "$sw_up_prio" ]; then
        sw_has_row=$(qos_snapshot_section qos.devices.up 2>/dev/null | "$SCGKEG_AWK" -F'|' -v ip="$sw_key" -v p="$sw_up_prio" '$1 == ip && $3 == p { print 1; exit }' 2>/dev/null || true)
        if [ "$sw_has_row" != "1" ] && [ "${sw_post_up:-0}" -gt "${sw_pre_up:-0}" ] 2>/dev/null; then
            if scgkeg_ingress_has_ip "$sw_iface" "$sw_up_prio" "$sw_key" ip 2>/dev/null; then
                scgkeg_ingress_del_pref "$sw_iface" "$sw_up_prio" 2>/dev/null || \
                    scgkeg_log "WARNING: rollback sweep could not delete the apply's unrecorded upload filter for $sw_key at prio $sw_up_prio from $sw_iface — delete it by hand: tc filter del dev $sw_iface ingress pref $sw_up_prio"
                scgkeg_log "rollback: removed the apply's unrecorded upload filter for $sw_key from $sw_iface"
            fi
        fi
    fi
    # 5. Same-interface global-upload orphan: the apply installed the
    #    catch-all police filter but failed before saving ownership, so
    #    no policy file exists to restore and the guard would refuse the
    #    next apply. Fire only when the snapshot has no global upload
    #    policy and the markers prove this apply added a node at the
    #    global prio (a foreign filter fails the marker gate, because
    #    the guard refuses before mutating, so pre == post).
    if [ "$sw_trigger" = "apply-global-up" ] && ! qos_snapshot_has global.up.conf 2>/dev/null && [ "${sw_post_up:-0}" -gt "${sw_pre_up:-0}" ] 2>/dev/null; then
        if [ "$(scgkeg_ingress_police_count "$sw_iface" "$SCGKEG_INGRESS_GLOBAL_PRIO" ip 2>/dev/null || echo 0)" != "0" ] || [ "$(scgkeg_ingress_police_count "$sw_iface" "$SCGKEG_INGRESS_GLOBAL_PRIO" ipv6 2>/dev/null || echo 0)" != "0" ]; then
            scgkeg_ingress_del_pref "$sw_iface" "$SCGKEG_INGRESS_GLOBAL_PRIO" 2>/dev/null || true
            scgkeg_log "rollback: removed the failed apply's orphaned upload police filter at prio $SCGKEG_INGRESS_GLOBAL_PRIO from $sw_iface"
        fi
    fi
    # 6. Same-interface download-root orphan: the apply installed an htb
    #    root but failed before saving ownership, so no policy file exists
    #    to restore. Fire only when the snapshot has no global policy, the
    #    root appeared across the apply, it is our htb root with handle 1:,
    #    and no owner file exists (a foreign root fails the root-change
    #    gate, because the apply refuses before mutating).
    if [ "$sw_trigger" = "apply-global" ] && ! qos_snapshot_has global.conf 2>/dev/null && [ "$sw_pre_root" != "$sw_post_root" ] && [ ! -f "$OWNER_FILE" ]; then
        sw_kind=$(scgkeg_root_qdisc_kind "$sw_iface" 2>/dev/null || true)
        sw_handle=$(scgkeg_root_handle "$sw_iface" 2>/dev/null || true)
        if [ "$sw_kind" = "htb" ] && [ "$sw_handle" = "$SCGKEG_ROOT_HANDLE" ]; then
            scgkeg_tc qdisc del dev "$sw_iface" root 2>/dev/null || true
            scgkeg_log "rollback: removed the failed apply's orphaned htb root from $sw_iface"
        fi
    fi
    return 0
)

# Fail open to no-limit (D6, PROVISIONAL — see the header comment): the
# restore of the previous policy failed verification, so remove the owned
# kernel rules and say so loudly. The policy files keep describing the
# previous policy, so the next supervisor tick retries the restore.
# Returns 0 when the owned rules are verified gone, 1 otherwise.
#
# What the kernel actually holds for this module. The policy files say
# which kernel objects to look at; only the kernel says whether they are
# valid, and only the kernel may authorise a deletion. A malformed,
# missing or contradictory policy row is a reporting fact (see
# qos_policy_unverifiable_rows), never a reason to remove a live limit:
# one bad line in a file once cost a working 256Kbit catch-all.
#   kept    at least one owned rule is present, and every owned rule the
#           kernel shows is valid by the kernel's own reading (a class rate
#           tc can honour, a police rate above zero)
#   none    the kernel holds no owned rule at all; nothing was restored and
#           nothing is in place
#   broken  owned rules are present and at least one of them is not valid
#           (a class or police node at a rate tc cannot honour) — leaving
#           them would break the connection
#   unknown owned rules are present and at least one rate could not be read
#           at all. Unreadable is not wrong: nothing is removed, the limit
#           is reported as unconfirmed. In the normal restore paths an
#           unreadable rate does not survive to this read — the restore
#           rewrites the class — so this is reachable through an outside
#           hand on tc, a race, or a partially applied state, and it matters
#           because the alternative outcome here is deletion.
# Read-only.
qos_kernel_rules_state() (
    ks_iface="${1:-}"
    ks_found=0
    ks_ok=1
    ks_unknown=0
    ks_up_found=0
    ks_up_ok=1
    ks_up_unknown=0
    ks_down_found=0
    ks_down_ok=1
    ks_down_unknown=0
    # Download root: ownership comes from the owner record, the rate from
    # the kernel's class.
    for ks_cand in "$(scgkeg_get_config "$OWNER_FILE" iface 2>/dev/null || true)" "$ks_iface"; do
        [ -n "$ks_cand" ] || continue
        scgkeg_iface_exists "$ks_cand" || continue
        is_owned_root "$ks_cand" 2>/dev/null || continue
        ks_found=1
        ks_down_found=1
        ks_rate=$(scgkeg_class_rate_kbit "$ks_cand" "1:$SCGKEG_TOTAL_CLASS" 2>/dev/null || true)
        if [ -z "$ks_rate" ]; then
            # The class is there and its rate cannot be read. Not being able
            # to read something is not evidence that it is wrong.
            ks_unknown=1
            ks_down_unknown=1
        elif ! scgkeg_valid_uint "$ks_rate"; then
            ks_ok=0
            ks_down_ok=0
        elif [ "${ks_rate:-0}" -le 0 ] 2>/dev/null; then
            ks_ok=0
            ks_down_ok=0
        fi
    done
    # Every owned ingress police node the kernel shows must carry a rate tc
    # can honour. The kernel's rate is the fact; the recorded rate is not,
    # so a policy row naming a rate the kernel does not hold is a reporting
    # fact and nothing more.
    for ks_ui in "$(scgkeg_get_config "$POLICY_UP_FILE" IFACE 2>/dev/null || true)" \
                 "$(scgkeg_get_config "$OWNER_UP_FILE" iface 2>/dev/null || true)" "$ks_iface"; do
        [ -n "$ks_ui" ] || continue
        scgkeg_iface_exists "$ks_ui" || continue
        for ks_proto in ip ipv6; do
            [ "$(scgkeg_ingress_police_count "$ks_ui" "$SCGKEG_INGRESS_GLOBAL_PRIO" "$ks_proto" 2>/dev/null || echo 0)" != "0" ] || continue
            ks_found=1
            ks_up_found=1
            ks_ur=$(scgkeg_ingress_first_rate_kbit "$ks_ui" "$SCGKEG_INGRESS_GLOBAL_PRIO" "$ks_proto" 2>/dev/null || true)
            if [ -z "$ks_ur" ]; then
                ks_unknown=1
                ks_up_unknown=1
            elif ! scgkeg_valid_uint "$ks_ur"; then
                ks_ok=0
                ks_up_ok=0
            elif [ "${ks_ur:-0}" -le 0 ] 2>/dev/null; then
                ks_ok=0
                ks_up_ok=0
            fi
        done
    done
    # Device download classes: a row that names a class and an interface is
    # looked up in the kernel, and the kernel's rate on that class decides.
    # A class the kernel does not hold is not a broken rule: it is simply
    # not in place, and the next tick re-applies it.
    if [ -f "$DEVICE_FILE" ]; then
        while IFS='|' read -r ks_ip _ks_kbps ks_class ks_dev_if _ks_ts; do
            [ -n "$ks_ip" ] || continue
            [ -n "$ks_class" ] || continue
            [ -n "$ks_dev_if" ] || continue
            scgkeg_iface_exists "$ks_dev_if" || continue
            [ -n "$(scgkeg_class_line "$ks_dev_if" "$ks_class" 2>/dev/null)" ] || continue
            ks_found=1
            ks_down_found=1
            ks_cr=$(scgkeg_class_rate_kbit "$ks_dev_if" "$ks_class" 2>/dev/null || true)
            if [ -z "$ks_cr" ]; then
                ks_unknown=1
                ks_down_unknown=1
            elif ! scgkeg_valid_uint "$ks_cr"; then
                ks_ok=0
                ks_down_ok=0
            elif [ "${ks_cr:-0}" -le 0 ] 2>/dev/null; then
                ks_ok=0
                ks_down_ok=0
            fi
        done < "$DEVICE_FILE"
    fi
    # Device upload nodes: same rule, read from the kernel's police node.
    if [ -f "$DEVICE_UP_FILE" ]; then
        while IFS='|' read -r ks_ip _ks_kbps ks_prio ks_dev_if _ks_ts; do
            [ -n "$ks_ip" ] || continue
            [ -n "$ks_prio" ] || continue
            [ -n "$ks_dev_if" ] || continue
            scgkeg_iface_exists "$ks_dev_if" || continue
            [ "$(scgkeg_ingress_police_count "$ks_dev_if" "$ks_prio" ip 2>/dev/null || echo 0)" != "0" ] || continue
            ks_found=1
            ks_up_found=1
            ks_ur=$(scgkeg_ingress_first_rate_kbit "$ks_dev_if" "$ks_prio" ip 2>/dev/null || true)
            if [ -z "$ks_ur" ]; then
                ks_unknown=1
                ks_up_unknown=1
            elif ! scgkeg_valid_uint "$ks_ur"; then
                ks_ok=0
                ks_up_ok=0
            elif [ "${ks_ur:-0}" -le 0 ] 2>/dev/null; then
                ks_ok=0
                ks_up_ok=0
            fi
        done < "$DEVICE_UP_FILE"
    fi
    # Per-direction coverage, so a verdict can never be read as "everything
    # is fine": kept only means the rules that are there are valid, and it
    # says nothing about which direction they cover.
    ks_word() (
        [ "$1" = "1" ] || { printf 'not-in-place\n'; return 0; }
        [ "$2" = "1" ] || { printf 'broken\n'; return 0; }
        [ "$3" = "1" ] && { printf 'unknown\n'; return 0; }
        printf 'in-place\n'
    )
    ks_up=$(ks_word "$ks_up_found" "$ks_up_ok" "$ks_up_unknown")
    ks_down=$(ks_word "$ks_down_found" "$ks_down_ok" "$ks_down_unknown")
    if [ "$ks_found" != "1" ]; then
        printf 'none upload=%s download=%s\n' "$ks_up" "$ks_down"
    elif [ "$ks_ok" != "1" ]; then
        printf 'broken upload=%s download=%s\n' "$ks_up" "$ks_down"
    elif [ "$ks_unknown" = "1" ]; then
        printf 'unknown upload=%s download=%s\n' "$ks_up" "$ks_down"
    else
        printf 'kept upload=%s download=%s\n' "$ks_up" "$ks_down"
    fi
)

# Policy rows that cannot be turned into a kernel query at all: a rate that
# is not a positive integer, an empty class or prio, or no interface. They
# are named for the partial list, qos.error and doctor. They never decide
# anything about the kernel, and they are never a reason to delete a rule
# that is in place. Prints one token per row, e.g. `qos.devices.up:192.168.43.9`.
# Read-only.
qos_policy_unverifiable_rows() (
    if [ -f "$POLICY_UP_FILE" ]; then
        uv_if=$(scgkeg_get_config "$POLICY_UP_FILE" IFACE 2>/dev/null || true)
        uv_rate=$(scgkeg_get_config "$POLICY_UP_FILE" LIMIT_KPS 2>/dev/null || true)
        if [ -z "$uv_if" ] || ! scgkeg_valid_uint "$uv_rate" || [ "${uv_rate:-0}" -le 0 ] 2>/dev/null; then
            printf 'global.up.conf\n'
        fi
    fi
    if [ -f "$POLICY_FILE" ]; then
        uv_if=$(scgkeg_get_config "$POLICY_FILE" IFACE 2>/dev/null || true)
        uv_rate=$(scgkeg_get_config "$POLICY_FILE" LIMIT_KPS 2>/dev/null || true)
        if [ -z "$uv_if" ] || ! scgkeg_valid_uint "$uv_rate" || [ "${uv_rate:-0}" -le 0 ] 2>/dev/null; then
            printf 'global.conf\n'
        fi
    fi
    if [ -f "$DEVICE_FILE" ]; then
        while IFS='|' read -r uv_ip uv_kbps uv_class uv_if _uv_ts; do
            [ -n "$uv_ip" ] || continue
            if [ -z "$uv_class" ] || [ -z "$uv_if" ] || ! scgkeg_valid_uint "$uv_kbps" || [ "${uv_kbps:-0}" -le 0 ] 2>/dev/null; then
                printf 'qos.devices:%s\n' "$uv_ip"
            fi
        done < "$DEVICE_FILE"
    fi
    if [ -f "$DEVICE_UP_FILE" ]; then
        while IFS='|' read -r uv_ip uv_kbps uv_prio uv_if _uv_ts; do
            [ -n "$uv_ip" ] || continue
            if [ -z "$uv_prio" ] || [ -z "$uv_if" ] || ! scgkeg_valid_uint "$uv_kbps" || [ "${uv_kbps:-0}" -le 0 ] 2>/dev/null; then
                printf 'qos.devices.up:%s\n' "$uv_ip"
            fi
        done < "$DEVICE_UP_FILE"
    fi
    return 0
)

qos_fail_open() (
    fo_iface="$1"
    fo_reason="$2"
    qos_clear_owned_down_kernel "$fo_iface" || true
    fo_up_owner=$(scgkeg_get_config "$OWNER_UP_FILE" iface 2>/dev/null || true)
    remove_owned_upload_filters "$fo_up_owner" >/dev/null 2>&1 || true
    fo_ok=1
    fo_owner=$(scgkeg_get_config "$OWNER_FILE" iface 2>/dev/null || true)
    for fo_cand in "$fo_owner" "$fo_iface"; do
        [ -n "$fo_cand" ] || continue
        scgkeg_iface_exists "$fo_cand" || continue
        is_owned_root "$fo_cand" 2>/dev/null && fo_ok=0
    done
    if [ -f "$DEVICE_FILE" ]; then
        while IFS='|' read -r dip dkbps dclass dif dts; do
            [ -n "$dip" ] || continue
            device_state_ok "$dif" "$dip" "$dclass" "$dkbps" 2>/dev/null && fo_ok=0
        done < "$DEVICE_FILE"
    fi
    if [ -n "$fo_up_owner" ] && scgkeg_iface_exists "$fo_up_owner" && ingress_present "$fo_up_owner" 2>/dev/null; then
        ingress_recorded_filters_gone "$fo_up_owner" "$fo_up_owner" 2>/dev/null || fo_ok=0
    fi
    # Owner-independent: a 999 node with no owner record is still an
    # enforcing police filter (3.5 orphan). The owner-gated check above
    # skips it, so without this the "owned rules cleared" claim would
    # be false while the orphan police still enforces.
    if scgkeg_iface_exists "$fo_iface" && ingress_present "$fo_iface" 2>/dev/null; then
        [ "$(scgkeg_ingress_police_count "$fo_iface" "$SCGKEG_INGRESS_GLOBAL_PRIO" ip 2>/dev/null || echo 1)" = "0" ] || fo_ok=0
        [ "$(scgkeg_ingress_police_count "$fo_iface" "$SCGKEG_INGRESS_GLOBAL_PRIO" ipv6 2>/dev/null || echo 1)" = "0" ] || fo_ok=0
    fi
    if [ "$fo_ok" = "1" ]; then
        scgkeg_error "limit removed to keep the connection working: $fo_reason — the previous policy is still recorded, the next supervisor tick retries restoring it"
    else
        scgkeg_error "limit could not be removed cleanly and may be in a broken state: $fo_reason — the previous policy is still recorded; run qos_engine.sh emergency-cleanup or inspect tc state by hand"
    fi
    [ "$fo_ok" = "1" ]
)

# Restore the snapshot: policy files first, then kernel state, then sweep
# what the failed apply left behind, then verify. On a failed restore,
# fail open (D6). Always returns 1: the apply that led here failed.
# Args: trigger iface requested_kbps reason baseline after key apply_rc
# pre_root post_root up_prio pre_up post_up down_minor pre_down post_down.
qos_rollback() (
    rb_trigger="$1"; rb_iface="$2"; rb_requested="$3"; rb_reason="$4"
    rb_baseline="$5"; rb_after="$6"; rb_key="${7:-}"; rb_apply_rc="${8:-1}"
    rb_pre_root="${9:-}"; rb_post_root="${10:-}"
    rb_up_prio="${11:-}"; rb_pre_up="${12:-0}"; rb_post_up="${13:-0}"
    rb_down_minor="${14:-}"; rb_pre_down="${15:-0}"; rb_post_down="${16:-0}"
    rb_previous=$(qos_snapshot_previous "$rb_trigger" "$rb_key" 2>/dev/null || true)
    [ -n "$rb_previous" ] || rb_previous=none
    # Files first, then kernel: if the process dies in between, the next
    # tick's reconcile converges toward the restored (previous) policy
    # files — the safe direction. The reverse order would let reconcile
    # re-install the bad policy.
    qos_snapshot_restore_file global.conf "$POLICY_FILE" || true
    qos_snapshot_restore_file qos.devices "$DEVICE_FILE" || true
    # The device's IPv6 download records are part of the previous policy.
    # Without them a rollback has no record of which v6 filters the
    # policy had, so it can neither verify nor reinstall them.
    qos_snapshot_restore_file qos.devices.v6 "$DEVICE_V6_FILE" || true
    qos_snapshot_restore_file global.up.conf "$POLICY_UP_FILE" || true
    qos_snapshot_restore_file qos.devices.up "$DEVICE_UP_FILE" || true
    # The device's IPv6 upload records are part of the previous policy too.
    # Without them the restore cannot know which v6 siblings to reinstall, and
    # the failed apply's own rewrite of that file (only what IT managed to
    # install) would stand in for the policy it replaced.
    qos_snapshot_restore_file qos.devices.up.v6 "$DEVICE_UP_V6_FILE" || true
    qos_snapshot_restore_file qos.owner "$OWNER_FILE" || true
    qos_snapshot_restore_file qos.owner.up "$OWNER_UP_FILE" || true
    qos_snapshot_restore_file device.bind "$BIND_FILE" || true
    # The restore's internal applies are not manual applies: they must
    # not cancel or rewrite any timer record.
    SCGKEG_TIMER_INTERNAL=1
    export SCGKEG_TIMER_INTERNAL
    qos_restore_kernel "$rb_iface" || true
    qos_rollback_sweep "$rb_trigger" "$rb_iface" "$rb_key" "$rb_apply_rc" \
        "$rb_pre_root" "$rb_post_root" "$rb_up_prio" "$rb_pre_up" "$rb_post_up" \
        "$rb_down_minor" "$rb_pre_down" "$rb_post_down" || true
    rb_gaps="$SCGKEG_RUN_DIR/rollback-partial.$$"
    : > "$rb_gaps" 2>/dev/null || true
    rb_state=$(qos_live_snapshot_state "$rb_iface" "$rb_gaps" 2>/dev/null || printf 'failed\n')
    rb_partial_list=$("$SCGKEG_AWK" '!seen[$0]++ { if (n++) printf ", "; printf "%s", $0 } END { if (n) print "" }' "$rb_gaps" 2>/dev/null || true)
    "$SCGKEG_RM" -f "$rb_gaps" 2>/dev/null || true
    rb_partial_token=""
    [ -n "$rb_partial_list" ] && rb_partial_token=" partial=$rb_partial_list"
    # A policy row nobody can verify against the kernel is a reporting fact,
    # never a deletion reason. It is named in qos.error, in the rollback log
    # and in doctor, and it changes no kernel decision (M28).
    rb_unverified_list=$(qos_policy_unverifiable_rows 2>/dev/null | "$SCGKEG_AWK" '!seen[$0]++ { if (n++) printf ","; printf "%s", $0 } END { if (n) print "" }' 2>/dev/null || true)
    rb_unverified_note=""
    rb_unverified_token=""
    if [ -n "$rb_unverified_list" ]; then
        rb_unverified_note=" (policy rows that could not be verified: $(printf '%s' "$rb_unverified_list" | "$SCGKEG_SED" 's/,/, /g'))"
        rb_unverified_token=" unverified=$rb_unverified_list"
    fi
    case "$rb_state" in
        full)
            rb_restore_ok=1
            rb_error="rolled back to the previous policy${rb_unverified_note}: $rb_reason"
            ;;
        partial)
            # Every IPv4 rule is restored and verified; a recorded IPv6 node
            # could not be reinstalled. A limit that cannot be fully
            # re-applied is never replaced by no limit and never reported as
            # fully restored: keep the IPv4 rules exactly as they are, name
            # the device, and let the next tick retry the v6 node (M24).
            rb_restore_ok=partial
            rb_error="rolled back to the previous policy, IPv6 coverage is partial ($rb_partial_list)${rb_unverified_note}: $rb_reason"
            scgkeg_log "rollback: partial restore — the IPv4 rules are in place, IPv6 not reinstalled for $rb_partial_list"
            ;;
        *)
            rb_restore_ok=0
            # A failed restore is not a licence to hand back unlimited
            # bandwidth. If the rules in the kernel are coherent, they stay:
            # the user keeps the limit they have, the policy file still
            # records the previous policy, and the next tick retries the
            # restore. Rules are removed only when leaving them would break
            # the connection, and then the log and qos.error say the limit
            # was removed and why.
            # One read, one verdict: a word assembled from three separate
            # tc reads can describe a state that never existed.
            rb_kread=$(qos_kernel_rules_state "$rb_iface" 2>/dev/null || printf 'broken\n')
            rb_kstate=${rb_kread%% *}
            rb_kup=$(printf '%s' "$rb_kread" | "$SCGKEG_SED" -n 's/.*upload=\([a-z-]*\).*/\1/p')
            rb_kdown=$(printf '%s' "$rb_kread" | "$SCGKEG_SED" -n 's/.*download=\([a-z-]*\).*/\1/p')
            case "$rb_kstate" in
                kept)
                    rb_restore_ok=kept
                    # Name both directions: "the upload limit is in place"
                    # alone reads as complete when the download limit is gone.
                    rb_up_word="not in place"
                    rb_down_word="not in place"
                    [ "$rb_kup" = "in-place" ] && rb_up_word="in place"
                    [ "$rb_kdown" = "in-place" ] && rb_down_word="in place"
                    rb_error="rollback could not restore the previous policy; the kernel still holds the limits that are in place (the upload limit is $rb_up_word; the download limit is $rb_down_word) and they were left as they are${rb_unverified_note}: $rb_reason"
                    scgkeg_log "rollback: could not restore the previous policy; the kernel confirms the rules in place were kept (no limit was removed)"
                    ;;
                unknown)
                    # The rules are there and cannot be read. They stay
                    # exactly as they are: an unreadable value is never a
                    # reason to delete a limit, and the outcome is
                    # unconfirmed, not removed.
                    rb_restore_ok=unconfirmed
                    rb_error="the previous policy could not be restored and the kernel's own rules could not be read, so they were left exactly as they are and the limit is unconfirmed${rb_unverified_note}: $rb_reason"
                    scgkeg_log "rollback: the kernel's rules could not be read; nothing was removed and nothing was changed, the limit is unconfirmed"
                    ;;
                none)
                    rb_restore_ok=none-in-place
                    rb_error="the limit is not in place: nothing was restored and nothing was removed; the next supervisor tick re-applies the previous policy${rb_unverified_note} ($rb_reason)"
                    scgkeg_log "rollback: no owned rule is in the kernel; nothing was restored, nothing was removed, the next tick re-applies the previous policy"
                    ;;
                *)
                    rb_restore_ok=removed
                    qos_fail_open "$rb_iface" "$rb_reason" || true
                    rb_error="limit removed to keep the connection working${rb_unverified_note}: $rb_reason"
                    ;;
            esac
            ;;
    esac
    offload_guard || true
    write_error "$rb_error"
    scgkeg_log "rollback: trigger=$rb_trigger iface=$rb_iface requested=${rb_requested}kbit previous=${rb_previous}kbit baseline=$rb_baseline after=$rb_after restore_ok=$rb_restore_ok$rb_partial_token$rb_unverified_token reason=$rb_reason"
    rb_log_reason="$rb_reason"
    [ -n "$rb_partial_list" ] && rb_log_reason="$rb_reason; partial: $rb_partial_list"
    [ -n "$rb_unverified_list" ] && rb_log_reason="$rb_log_reason; unverified: $rb_unverified_list"
    qos_rollback_log "$rb_trigger" "$rb_iface" "$rb_requested" "$rb_previous" "$rb_log_reason" "$rb_baseline" "$rb_after" "$rb_restore_ok" || true
    return 1
)

# One REACHABLE IPv4 client on IFACE (or any interface when the snapshot
# does not name one): the T2 target for the connectivity test.
qos_reachable_client() (
    [ -f "$CLIENTS_FILE" ] || return 1
    "$SCGKEG_AWK" -F'|' -v iface="$1" '$3 == "REACHABLE" && ($5 == "" || $5 == "ipv4") && ($4 == "" || $4 == iface) { print $1; exit }' "$CLIENTS_FILE" 2>/dev/null
)

# Run scripts/connectivity.sh test with the gateway and one reachable
# client. Prints verdict|detail; never fails — an unusable test is an
# inconclusive verdict, not a script error.
qos_connectivity_test() (
    ct_iface="$1"
    ct_gw=$(scgkeg_run "$ROOTDIR/scripts/hotspot.sh" gateway 2>/dev/null || true)
    ct_client=$(qos_reachable_client "$ct_iface" 2>/dev/null || true)
    ct_out=$(scgkeg_run "$ROOTDIR/scripts/connectivity.sh" test "$ct_gw" "$ct_client" 2>/dev/null || true)
    [ -n "$ct_out" ] || ct_out='inconclusive|connectivity test could not run'
    printf '%s\n' "$ct_out"
)

# Write the live kernel state of the given interfaces to FILE (one
# qdisc / class / egress-filter / ingress-filter listing per interface,
# no counters): a fingerprint for "did this apply change anything".
# Used by the wrapper to tell a refusal before any mutation (foreign
# qdisc, bad interface — no rollback) from a half-installed tree (roll
# back). Comparing against the snapshot would be wrong here: state that
# drifted before the apply is reconcile's job, not rollback's.
qos_kernel_capture() (
    cap_file="$1"; shift
    : > "$cap_file" 2>/dev/null || return 1
    for cap_iface in "$@"; do
        {
            printf '== %s\n' "$cap_iface"
            scgkeg_tc qdisc show dev "$cap_iface" 2>/dev/null
            scgkeg_tc class show dev "$cap_iface" 2>/dev/null
            scgkeg_tc filter show dev "$cap_iface" parent "$SCGKEG_ROOT_HANDLE" 2>/dev/null
            scgkeg_set_ingress_parent "$cap_iface" 2>/dev/null
            # shellcheck disable=SC2086
            scgkeg_tc filter show dev "$cap_iface" $SCGKEG_INGRESS_PARENT 2>/dev/null
        } >> "$cap_file" 2>/dev/null || true
    done
    return 0
)

# The shared wrapper around the four applies: snapshot -> baseline ->
# install (unchanged) -> kernel verification (unchanged) -> connectivity
# test -> commit or rollback. Args: trigger rate iface-arg apply-fn, then
# the apply function's own arguments. A rate that does not parse, an
# interface that cannot be resolved, or rollback_auto=0 runs the apply
# exactly as before, with no snapshot and no test.
qos_guarded_apply() (
    ga_trigger="$1"; ga_rate="$2"; ga_iface_arg="$3"; ga_fn="$4"; shift 4
    case "$ga_trigger" in
        apply-device|apply-device-up) ga_key="$1" ;;
        *) ga_key="" ;;
    esac
    case "$ga_trigger" in
        *-up)
            if [ -n "$ga_iface_arg" ]; then ga_iface="$ga_iface_arg";
            else ga_iface=$(ingress_iface_from_state 2>/dev/null || true); fi
            ;;
        *)
            if [ -n "$ga_iface_arg" ]; then ga_iface="$ga_iface_arg";
            else ga_iface=$(iface_from_state 2>/dev/null || true); fi
            ;;
    esac
    ga_kbps=$(scgkeg_rate_kbps "$ga_rate" 2>/dev/null) || { "$ga_fn" "$@"; return $?; }
    if [ -z "$ga_iface" ] || ! qos_rollback_auto; then
        "$ga_fn" "$@"
        return $?
    fi
    qos_snapshot_take "$ga_trigger" "$ga_iface" "$ga_kbps" || {
        write_error "could not snapshot the previous policy before applying; refusing to change the policy"
        return 1
    }
    ga_baseline=$(qos_connectivity_test "$ga_iface" 2>/dev/null || true)
    ga_baseline_verdict=${ga_baseline%%|*}
    [ -n "$ga_baseline_verdict" ] || ga_baseline_verdict=inconclusive
    # Kernel fingerprint before the apply, on the target interface and on
    # the previous owner interface when it differs: apply_global deletes
    # the old interface's root before installing, so a failure there must
    # count as a change even when the target interface looks untouched.
    ga_cap_ifaces="$ga_iface"
    ga_prev_owner=$(owner_iface 2>/dev/null || true)
    if [ -n "$ga_prev_owner" ] && [ "$ga_prev_owner" != "$ga_iface" ]; then
        ga_cap_ifaces="$ga_cap_ifaces $ga_prev_owner"
    fi
    ga_pre_cap="$SCGKEG_RUN_DIR/kernel-pre.$$.txt"
    ga_post_cap="$SCGKEG_RUN_DIR/kernel-post.$$.txt"
    # shellcheck disable=SC2086
    qos_kernel_capture "$ga_pre_cap" $ga_cap_ifaces || true
    # Pre/post markers for the rollback sweep: whether the apply changed
    # the root qdisc or added a filter node at the allocation it used.
    ga_pre_root=$(scgkeg_tc qdisc show dev "$ga_iface" 2>/dev/null | "$SCGKEG_SED" -n '1p')
    ga_prio=""; ga_pre_up=0; ga_post_up=0
    ga_minor=""; ga_pre_down=0; ga_post_down=0
    case "$ga_trigger" in
        apply-device)
            ga_minor=$(device_minor_for "$ga_key" 2>/dev/null || true)
            ga_minor=${ga_minor#*:}
            [ -n "$ga_minor" ] || ga_minor=$(device_alloc_minor 2>/dev/null || true)
            ga_pre_down=$(scgkeg_egress_filter_count "$ga_iface" "$ga_minor" 2>/dev/null || true)
            [ -n "$ga_pre_down" ] || ga_pre_down=0
            ;;
        apply-device-up)
            ga_prio=$(device_up_prio_for "$ga_key" 2>/dev/null || true)
            [ -n "$ga_prio" ] || ga_prio=$(device_up_alloc_prio 2>/dev/null || true)
            ga_pre_up=$(( $(scgkeg_ingress_police_count "$ga_iface" "$ga_prio" ip 2>/dev/null || echo 0) + $(scgkeg_ingress_police_count "$ga_iface" "$ga_prio" ipv6 2>/dev/null || echo 0) ))
            [ -n "$ga_pre_up" ] || ga_pre_up=0
            ;;
        apply-global-up)
            ga_prio="$SCGKEG_INGRESS_GLOBAL_PRIO"
            ga_pre_up=$(( $(scgkeg_ingress_police_count "$ga_iface" "$ga_prio" ip 2>/dev/null || echo 0) + $(scgkeg_ingress_police_count "$ga_iface" "$ga_prio" ipv6 2>/dev/null || echo 0) ))
            [ -n "$ga_pre_up" ] || ga_pre_up=0
            ;;
    esac
    "$ga_fn" "$@"
    ga_rc=$?
    ga_post_root=$(scgkeg_tc qdisc show dev "$ga_iface" 2>/dev/null | "$SCGKEG_SED" -n '1p')
    case "$ga_trigger" in
        apply-device)
            ga_post_down=$(scgkeg_egress_filter_count "$ga_iface" "$ga_minor" 2>/dev/null || true)
            [ -n "$ga_post_down" ] || ga_post_down=0
            ;;
        apply-device-up|apply-global-up)
            ga_post_up=$(( $(scgkeg_ingress_police_count "$ga_iface" "$ga_prio" ip 2>/dev/null || echo 0) + $(scgkeg_ingress_police_count "$ga_iface" "$ga_prio" ipv6 2>/dev/null || echo 0) ))
            [ -n "$ga_post_up" ] || ga_post_up=0
            ;;
    esac
    if [ "$ga_rc" -ne 0 ]; then
        # A refusal before any mutation (foreign qdisc, bad interface)
        # leaves the kernel fingerprint unchanged: report the error and
        # do not invent a rollback for a change that never happened.
        # shellcheck disable=SC2086
        qos_kernel_capture "$ga_post_cap" $ga_cap_ifaces || true
        ga_changed=1
        "$SCGKEG_CMP" -s "$ga_pre_cap" "$ga_post_cap" 2>/dev/null && ga_changed=0
        "$SCGKEG_RM" -f "$ga_pre_cap" "$ga_post_cap" 2>/dev/null || true
        if [ "$ga_changed" = "0" ]; then
            scgkeg_log "apply failed but the kernel state is unchanged; nothing to roll back"
            return 1
        fi
        ga_reason=$("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null || true)
        [ -n "$ga_reason" ] || ga_reason="apply failed"
        qos_rollback "$ga_trigger" "$ga_iface" "$ga_kbps" "kernel verification failed: $ga_reason" \
            "$ga_baseline_verdict" "-" "$ga_key" "$ga_rc" \
            "$ga_pre_root" "$ga_post_root" "$ga_prio" "$ga_pre_up" "$ga_post_up" \
            "$ga_minor" "$ga_pre_down" "$ga_post_down"
        return 1
    fi
    "$SCGKEG_RM" -f "$ga_pre_cap" 2>/dev/null || true
    ga_after=$(qos_connectivity_test "$ga_iface" 2>/dev/null || true)
    ga_after_verdict=${ga_after%%|*}
    [ -n "$ga_after_verdict" ] || ga_after_verdict=inconclusive
    case "$ga_after_verdict" in
        fail)
            if [ "$ga_baseline_verdict" = "pass" ]; then
                qos_rollback "$ga_trigger" "$ga_iface" "$ga_kbps" \
                    "connectivity test failed after apply (passed before)" \
                    "$ga_baseline_verdict" "$ga_after_verdict" "$ga_key" "$ga_rc" \
                    "$ga_pre_root" "$ga_post_root" "$ga_prio" "$ga_pre_up" "$ga_post_up" \
                    "$ga_minor" "$ga_pre_down" "$ga_post_down"
                return 1
            fi
            scgkeg_warn "connectivity test failed after apply, but the baseline also failed ($ga_baseline_verdict); the new policy stays — the test cannot tell a broken apply from a broken upstream"
            ;;
        inconclusive)
            scgkeg_warn "connectivity test inconclusive after apply (baseline $ga_baseline_verdict); the new policy stays"
            ;;
    esac
    return 0
)

# Emergency cleanup (manual only — never from reconcile or doctor):
# remove the module's own rules and the policy files that describe them,
# then verify nothing owned remains. This is cleanup() exposed as a
# command, not a new removal mechanism: foreign qdiscs and filters are
# never touched, a shared clsact hook stays in place, and on failure the
# state files are kept so a later run can retry. The policy files are
# cleared too: a cleanup the supervisor silently re-installs within one
# tick would be worse than useless, and this is an explicit user action.
# A filter at a module prio that survives the cleanup is foreign and is
# reported, not deleted.
emergency_cleanup() (
    ec_ifaces=""
    ec_owner=$(scgkeg_get_config "$OWNER_FILE" iface 2>/dev/null || true)
    [ -n "$ec_owner" ] && ec_ifaces="$ec_ifaces $ec_owner"
    ec_up_owner=$(scgkeg_get_config "$OWNER_UP_FILE" iface 2>/dev/null || true)
    [ -n "$ec_up_owner" ] && case " $ec_ifaces " in *" $ec_up_owner "*) ;; *) ec_ifaces="$ec_ifaces $ec_up_owner" ;; esac
    ec_devices="$DEVICE_FILE $DEVICE_UP_FILE"
    # shellcheck disable=SC2086
    for ec_file in $ec_devices; do
        [ -f "$ec_file" ] || continue
        ec_list=$("$SCGKEG_AWK" -F'|' '!seen[$4]++ && $4 != "" { print $4 }' "$ec_file" 2>/dev/null || true)
        # shellcheck disable=SC2086
        for ec_iface in $ec_list; do
            case " $ec_ifaces " in *" $ec_iface "*) ;; *) ec_ifaces="$ec_ifaces $ec_iface" ;; esac
        done
    done
    # The recorded allocations, for the verify step: cleanup deletes the
    # records, so they are captured before it runs.
    ec_classes=""
    if [ -f "$DEVICE_FILE" ]; then
        ec_classes=$("$SCGKEG_AWK" -F'|' '$1 != "" && $3 != "" { print $4 "|" $3 }' "$DEVICE_FILE" 2>/dev/null || true)
    fi
    ec_up_prios=""
    if [ -f "$DEVICE_UP_FILE" ]; then
        ec_up_prios=$("$SCGKEG_AWK" -F'|' '$1 != "" && $3 != "" { print $4 "|" $3 }' "$DEVICE_UP_FILE" 2>/dev/null || true)
    fi
    if ! cleanup; then
        ec_err=$("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null || true)
        [ -n "$ec_err" ] || ec_err="cleanup failed"
        qos_rollback_log emergency-cleanup "${ec_ifaces:-none}" - - "emergency cleanup failed: $ec_err" - - 0 || true
        write_error "emergency cleanup failed: $ec_err"
        return 1
    fi
    ec_leftover=""
    # shellcheck disable=SC2086
    for ec_pair in $ec_classes; do
        ec_if=${ec_pair%%|*}; ec_class=${ec_pair#*|}
        [ -n "$ec_if" ] || continue
        scgkeg_iface_exists "$ec_if" || continue
        if [ -n "$(scgkeg_class_line "$ec_if" "$ec_class" 2>/dev/null || true)" ]; then
            ec_leftover="$ec_leftover $ec_if(class $ec_class)"
        fi
    done
    # shellcheck disable=SC2086
    for ec_pair in $ec_up_prios; do
        ec_if=${ec_pair%%|*}; ec_prio=${ec_pair#*|}
        [ -n "$ec_if" ] || continue
        scgkeg_iface_exists "$ec_if" || continue
        ingress_present "$ec_if" 2>/dev/null || continue
        if [ "$(scgkeg_ingress_police_count "$ec_if" "$ec_prio" 2>/dev/null)" != "0" ]; then
            ec_leftover="$ec_leftover $ec_if(ingress prio $ec_prio)"
        fi
    done
    if [ -n "$ec_owner" ] && scgkeg_iface_exists "$ec_owner"; then
        if is_owned_root "$ec_owner" 2>/dev/null; then
            ec_leftover="$ec_leftover $ec_owner(root)"
        fi
    fi
    if [ -n "$ec_up_owner" ] && scgkeg_iface_exists "$ec_up_owner" && ingress_present "$ec_up_owner" 2>/dev/null; then
        if [ "$(scgkeg_ingress_police_count "$ec_up_owner" "$SCGKEG_INGRESS_GLOBAL_PRIO" 2>/dev/null)" != "0" ]; then
            ec_leftover="$ec_leftover $ec_up_owner(ingress prio $SCGKEG_INGRESS_GLOBAL_PRIO)"
        fi
    fi
    if [ -n "$ec_leftover" ]; then
        write_error "emergency cleanup left owned rules behind:$ec_leftover"
        qos_rollback_log emergency-cleanup "${ec_ifaces:-none}" - - "emergency cleanup left owned rules behind" - - 0 || true
        return 1
    fi
    # A police filter at a module prio that is still there now is foreign:
    # it is reported, not deleted.
    ec_foreign=""
    # shellcheck disable=SC2086
    for ec_iface in $ec_ifaces; do
        scgkeg_iface_exists "$ec_iface" || continue
        ingress_present "$ec_iface" 2>/dev/null || continue
        ec_prios=$(scgkeg_ingress_listing "$ec_iface" 2>/dev/null | "$SCGKEG_AWK" '
            /^filter / { cur = ""; for (i = 1; i <= NF; i++) if ($i == "pref" || $i == "prio") cur = $(i + 1) }
            /police/ && cur != "" && !seen[cur]++ { print cur }' 2>/dev/null || true)
        # shellcheck disable=SC2086
        for ec_prio in $ec_prios; do
            if [ "$ec_prio" -ge "$SCGKEG_INGRESS_PRIO_MIN" ] 2>/dev/null && [ "$ec_prio" -le "$SCGKEG_INGRESS_PRIO_MAX" ] 2>/dev/null; then
                ec_foreign="$ec_foreign $ec_iface(prio $ec_prio)"
            elif [ "$ec_prio" = "$SCGKEG_INGRESS_GLOBAL_PRIO" ]; then
                ec_foreign="$ec_foreign $ec_iface(prio $ec_prio)"
            fi
        done
    done
    scgkeg_log "emergency cleanup: all SCGKEG-owned rules removed${ec_foreign:+; foreign filters left in place:$ec_foreign}"
    qos_rollback_log emergency-cleanup "${ec_ifaces:-none}" - - "emergency cleanup by user${ec_foreign:+; foreign filters left in place:$ec_foreign}" - - 1 || true
    printf 'Emergency cleanup done: all SCGKEG-owned rules removed.\n'
    [ -n "$ec_foreign" ] && printf 'Left in place (not owned by SCGKEG):%s\n' "$ec_foreign"
    return 0
    )
# Record a partial-IPv6-coverage note where the WebUI/status can show it,
# without failing the command that just succeeded. Used only under Strict
# Dual-Stack Enforcement: the IPv4 limit is installed, but the device is
# not fully limited, and the apply must not print a bare success. The note
# is overwritten by the next success or failure, like any last-error line.
note_partial_ipv6() (
    printf '%s\n' "$*" > "${ERROR_FILE}.new" 2>/dev/null || true
    "$SCGKEG_MV" -f "${ERROR_FILE}.new" "$ERROR_FILE" 2>/dev/null || true
    scgkeg_log "WARNING: $*"
)

capabilities() (
    if scgkeg_tc_resolve; then tc_ok=1; else tc_ok=0; fi
    printf 'tc_available=%s\n' "$tc_ok"
    printf 'tc_command=%s\n' "${SCGKEG_TC_CMD:-none}"
    printf 'tc_kind=%s\n' "${SCGKEG_TC_KIND:-none}"
    printf 'tc_source=%s\n' "${SCGKEG_TC_SOURCE:-none}"
    printf 'tc_bundled=%s\n' "$(scgkeg_bundled_tc_status)"
    printf 'tc_htb=%s\n' "${SCGKEG_TC_HTB:-0}"
    printf 'ip_command=%s\n' "$SCGKEG_IP"
    printf 'ip_available=%s\n' "$(scgkeg_cmd_usable "$SCGKEG_IP" && printf 1 || printf 0)"
    printf 'tc_clsact=%s\n' "$(scgkeg_tc qdisc show 2>/dev/null | "$SCGKEG_GREP" -q 'clsact' && printf 1 || printf 0)"
    printf 'root_handle=%s\n' "$SCGKEG_ROOT_HANDLE"
    printf 'global_class=1:%s\n' "$SCGKEG_GLOBAL_CLASS"
    printf 'tc_ingress=%s\n' "$SCGKEG_TC_HTB"
    printf 'tc_fq_codel=%s\n' "$(fq_codel_capability_text)"
    printf 'upload_mode=ingress-police\n'
    # tc_ipv6 is the live capability probe (common.sh): 1 when this tc and
    # kernel accept `match ip6` filters, 0 when they reject them, unknown
    # when the probe could not run (no htb root and no ingress hook).
    cap_iface=$(iface_from_state 2>/dev/null || true)
    cap_ipv6=unknown
    if [ -n "$cap_iface" ]; then
        if scgkeg_tc_ipv6 "$cap_iface" 2>/dev/null; then
            cap_ipv6=1
        else
            cap_rc=$?
            [ "$cap_rc" = "1" ] && cap_ipv6=0 || cap_ipv6=unknown
        fi
    fi
    printf 'tc_ipv6=%s\n' "$cap_ipv6"
    [ "$cap_ipv6" = "0" ] && printf 'tc_ipv6_error=%s\n' "${SCGKEG_TC_IPV6_ERROR:-probe failed}"
    # The line above is conditional, so a healthy device that could not probe
    # ipv6 used to end the subshell on a failed test and report exit 1 for a
    # report it had printed in full. Any caller that checks the status then
    # threw the report away.
    return 0
)

require_tc() {
    scgkeg_require_root || return 1
    if ! scgkeg_tc_resolve; then
        write_error "no traffic-control binary found (no /system/bin/tc, no bundled bin/tc, no busybox tc applet)"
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

iface_from_state() (
    # One hotspot detect per process. This used to run `hotspot.sh detect`
    # on every call — and it is called from apply, status, reconcile and
    # every ingress lookup, so one command could detect half a dozen times.
    # The result is cached in a file named after this process ($$ is the same
    # in every subshell of this process), read back with the shell's `read`
    # builtin (no new process), and removed on exit. A new process
    # re-detects, so nothing goes stale across cycles. A cached name that no
    # longer exists is dropped and detection runs again.
    if [ -f "$SCGKEG_IFACE_CACHE_FILE" ]; then
        IFS= read -r iface < "$SCGKEG_IFACE_CACHE_FILE" 2>/dev/null || iface=""
        iface=$(scgkeg_trim "$iface")
        if scgkeg_iface_exists "$iface"; then
            printf '%s\n' "$iface"
            return 0
        fi
        "$SCGKEG_RM" -f "$SCGKEG_IFACE_CACHE_FILE" 2>/dev/null || true
    fi
    # Detect first, every time. The stored name is only a fallback for the few
    # cycles where detection finds nothing (the startup grace period).
    hotspot="$ROOTDIR/scripts/hotspot.sh"
    if [ -f "$hotspot" ]; then
        iface=$(scgkeg_run "$hotspot" detect 2>/dev/null || true)
        if scgkeg_iface_exists "$iface"; then
            printf '%s\n' "$iface" > "$SCGKEG_IFACE_CACHE_FILE" 2>/dev/null || true
            printf '%s\n' "$iface"
            return 0
        fi
    fi
    if [ -f "$SCGKEG_RUN_DIR/active_iface" ]; then
        iface=$(scgkeg_trim "$("$SCGKEG_CAT" "$SCGKEG_RUN_DIR/active_iface" 2>/dev/null)")
        if scgkeg_iface_exists "$iface"; then
            printf '%s\n' "$iface" > "$SCGKEG_IFACE_CACHE_FILE" 2>/dev/null || true
            printf '%s\n' "$iface"
            return 0
        fi
    fi
    return 1
)

owner_iface() (
    [ -f "$OWNER_FILE" ] || return 1
    scgkeg_get_config "$OWNER_FILE" iface
)

# True when the root qdisc on the interface is the one this module installed:
# recorded interface, recorded handle and recorded kind all match reality.
is_owned_root() (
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
)

save_owner() (
    iface="$1"
    kind="$2"
    scgkeg_atomic_write "$OWNER_FILE" "iface=$iface
root=$SCGKEG_ROOT_HANDLE
kind=$kind"
)

allow_foreign_replace() (
    settings="$SCGKEG_CONFIG_DIR/settings.conf"
    [ -f "$settings" ] || return 1
    [ "$(scgkeg_get_config "$settings" allow_replace_foreign 2>/dev/null)" = "1" ]
)

# Refuse to touch a qdisc that is neither a kernel/Android default nor ours.
root_replaceable() (
    iface="$1"
    kind="$2"
    [ -n "$kind" ] || return 0
    scgkeg_is_default_qdisc "$kind" && return 0
    is_owned_root "$iface" && return 0
    allow_foreign_replace && return 0
    return 1
)

# The live state matches the saved policy: root kind, total cap and default
# class all carry the requested rate. Rates are compared as numbers, so the
# unit tc chooses to print cannot turn a correct setup into a failure.
global_state_ok() (
    gs_iface="$1"
    gs_kbps="$2"
    scgkeg_valid_uint "$gs_kbps" || return 1
    kind=$(scgkeg_root_qdisc_kind "$gs_iface" 2>/dev/null || true)
    case "$kind" in
        htb)
            # The total class holds the global rate plus every device
            # rate, so it is checked against the computed ceiling — not
            # the global rate. The passed rate is the global part: the
            # policy file may hold a different (newer or snapshot) rate
            # than the one being checked. Without this a device above
            # the global would read as drift and reconcile would shrink
            # the total back every cycle.
            gs_total=$(scgkeg_total_ceiling_kbps "$gs_iface" "$gs_kbps" 2>/dev/null || true)
            scgkeg_valid_uint "$gs_total" || return 1
            scgkeg_class_rate_ok "$gs_iface" "1:$SCGKEG_TOTAL_CLASS" "$gs_total" || return 1
            scgkeg_class_rate_ok "$gs_iface" "1:$SCGKEG_GLOBAL_CLASS" "$gs_kbps" || return 1
            return 0
            ;;
        tbf)
            scgkeg_qdisc_rate_ok "$gs_iface" "$gs_kbps"
            return $?
            ;;
    esac
    return 1
)

# Kept for callers that still ask the old question.
state_matches() (
    global_state_ok "$@"
)

# Android puts a multiqueue root (mq/mqprio) on Wi-Fi interfaces, and the
# kernel refuses to modify one in place: "Exclusivity flag on, cannot modify".
# Anything that wants the root has to delete it first.
clear_exclusive_root() (
    iface="$1"
    kind=$(scgkeg_root_qdisc_kind "$iface" 2>/dev/null || true)
    case "$kind" in
        mq|mqprio) scgkeg_tc qdisc del dev "$iface" root 2>/dev/null || true ;;
    esac
)

# --- fq_codel leaf qdiscs ------------------------------------------------
# The recorded capability from the last leaf install attempt: 1 when a
# leaf installed and read back, 0 when the install failed, empty when no
# leaf install has ever been attempted.
fq_codel_recorded() (
    [ -f "$FQ_CODEL_FILE" ] || return 1
    scgkeg_get_config "$FQ_CODEL_FILE" supported 2>/dev/null
)

# 1 when fq_codel leaves are known supported, 0 when known unsupported,
# "unknown" before any leaf install has probed the kernel.
fq_codel_capability_text() (
    [ "${SCGKEG_FQ_CODEL_OVERRIDE:-}" = "1" ] && { printf '1\n'; return 0; }
    [ "${SCGKEG_FQ_CODEL_OVERRIDE:-}" = "0" ] && { printf '0\n'; return 0; }
    recorded=$(fq_codel_recorded 2>/dev/null || true)
    [ -n "$recorded" ] && printf '%s\n' "$recorded" || printf 'unknown\n'
)

# True when the kernel is known not to support fq_codel: forced by
# SCGKEG_FQ_CODEL_OVERRIDE=0, or a recorded negative probed less than
# SCGKEG_FQ_CODEL_REPROBE_SECONDS ago. A negative older than that is
# re-probed, so a kernel that gains fq_codel later does not stay
# leaf-less forever. A record without a usable timestamp is trusted:
# the safe direction is to skip a doomed install, not to retry it.
fq_codel_known_unsupported() (
    [ "${SCGKEG_FQ_CODEL_OVERRIDE:-}" = "0" ] && return 0
    [ "${SCGKEG_FQ_CODEL_OVERRIDE:-}" = "1" ] && return 1
    recorded=$(fq_codel_recorded 2>/dev/null || true)
    [ "$recorded" = "0" ] || return 1
    probed=$(scgkeg_get_config "$FQ_CODEL_FILE" ts 2>/dev/null || true)
    scgkeg_valid_uint "$probed" || return 0
    now=$(scgkeg_now 2>/dev/null || true)
    scgkeg_valid_uint "$now" || return 0
    [ $((now - probed)) -lt "$SCGKEG_FQ_CODEL_REPROBE_SECONDS" ]
)

# Record the outcome of a leaf install attempt. A positive never ages
# out, so it is only written when it changes; a negative is always
# rewritten, so a failed re-probe refreshes its timestamp instead of
# leaving a stale record that forces an install attempt on every apply.
record_fq_codel_capability() (
    value="$1"
    current=$(fq_codel_recorded 2>/dev/null || true)
    [ "$current" = "$value" ] && [ "$value" = "1" ] && return 0
    scgkeg_atomic_write "$FQ_CODEL_FILE" "supported=$value
ts=$(scgkeg_now)" || true
)

# Attach the fq_codel leaf under one HTB class. Best-effort and never
# fatal: a kernel without fq_codel leaves the class working without a
# leaf, and the missing capability is recorded so later applies skip the
# attempt instead of retrying it. `qdisc replace` with an explicit
# handle installs or replaces in place, so a repeated apply leaves
# exactly one leaf per class.
ensure_leaf_fq_codel() (
    leaf_iface="$1"
    leaf_class="$2"
    # Resolve here, not via the caller's copy: SCGKEG_TC_HTB is set by
    # scgkeg_tc_resolve in the subshell that called it, and the tc reads
    # reconcile does before this one all ran in their own subshells, so
    # the flag is empty here unless this function resolves it itself.
    scgkeg_tc_resolve 2>/dev/null || return 0
    [ "$SCGKEG_TC_HTB" = "1" ] || return 0
    scgkeg_valid_iface "$leaf_iface" || return 0
    # The leaf hangs off the class: without the class there is nothing to
    # attach to, and a failed install here would wrongly record the kernel
    # as fq_codel-less (a restore that just failed to rebuild the class).
    [ -n "$(scgkeg_class_line "$leaf_iface" "$leaf_class" 2>/dev/null || true)" ] || return 0
    scgkeg_leaf_fq_codel_ok "$leaf_iface" "$leaf_class" 2>/dev/null && return 0
    fq_codel_known_unsupported && return 0
    handle=$(scgkeg_leaf_handle_for "$leaf_class")
    if scgkeg_tc qdisc replace dev "$leaf_iface" parent "$leaf_class" handle "$handle" fq_codel 2>/dev/null && \
        scgkeg_leaf_fq_codel_ok "$leaf_iface" "$leaf_class" 2>/dev/null; then
        record_fq_codel_capability 1
    else
        record_fq_codel_capability 0
        scgkeg_log "fq_codel leaf not available on $leaf_iface (class $leaf_class works without one)"
    fi
    return 0
)

# Sum of the recorded per-device download rates (kbit/s) for IFACE.
# $2/$3 optionally replace the rate of one device (used by apply_device
# before its record is written: the file still holds the old rate, or no
# row at all for a new device).
scgkeg_device_rate_sum_kbps() (
    _sum_iface="$1"
    _sum_override_ip="${2:-}"
    _sum_override_kbps="${3:-}"
    _sum=0
    _sum_seen=0
    [ -n "$_sum_iface" ] || return 1
    if [ -f "$DEVICE_FILE" ]; then
        while IFS='|' read -r _sum_ip _sum_kbps _sum_class _sum_if _sum_ts; do
            [ -n "$_sum_ip" ] || continue
            [ "$_sum_if" = "$_sum_iface" ] || continue
            if [ -n "$_sum_override_ip" ] && [ "$_sum_ip" = "$_sum_override_ip" ]; then
                _sum_kbps="$_sum_override_kbps"
                _sum_seen=1
            fi
            scgkeg_valid_uint "$_sum_kbps" || continue
            _sum=$((_sum + _sum_kbps))
        done < "$DEVICE_FILE"
    fi
    if [ -n "$_sum_override_ip" ] && [ "$_sum_seen" = "0" ]; then
        scgkeg_valid_uint "$_sum_override_kbps" && _sum=$((_sum + _sum_override_kbps))
    fi
    printf '%s\n' "$_sum"
)

# Total ceiling for the HTB tree on IFACE: the global rate plus the sum of
# the recorded per-device download rates, capped at SCGKEG_UNLIMITED_KBPS.
# $2 optionally supplies the global rate (used by apply_root_htb and
# apply_global, where the policy file still holds the previous rate);
# without it the rate is read from the policy file — 0 when the file is
# absent (no global policy). In devices-only mode the recorded LIMIT_KPS
# is already the unlimited value, so the total stays there. $3/$4
# optionally replace one device's rate (see scgkeg_device_rate_sum_kbps).
scgkeg_total_ceiling_kbps() (
    _tot_iface="$1"
    _tot_global="${2:-}"
    _tot_override_ip="${3:-}"
    _tot_override_kbps="${4:-}"
    [ -n "$_tot_iface" ] || return 1
    if [ -z "$_tot_global" ]; then
        _tot_global=$(scgkeg_get_config "$POLICY_FILE" LIMIT_KPS 2>/dev/null || true)
        scgkeg_valid_uint "$_tot_global" || _tot_global=0
    fi
    scgkeg_valid_uint "$_tot_global" || _tot_global=0
    _tot_sum=$(scgkeg_device_rate_sum_kbps "$_tot_iface" "$_tot_override_ip" "$_tot_override_kbps" 2>/dev/null || true)
    scgkeg_valid_uint "$_tot_sum" || _tot_sum=0
    _tot_total=$((_tot_global + _tot_sum))
    [ "$_tot_total" -gt "$SCGKEG_UNLIMITED_KBPS" ] 2>/dev/null && _tot_total="$SCGKEG_UNLIMITED_KBPS"
    printf '%s\n' "$_tot_total"
)

# The single place that owns the total class (1:1) rate: replace it with
# the computed ceiling and verify the read-back. $2 optionally supplies
# the total; without it the total is computed from the policy file and
# the device records. Callers that change the global rate pass the new
# total explicitly, because the policy file still holds the old rate
# until the apply succeeds. A total that already matches costs no tc
# write, so a reconcile that finds the tree correct stays silent.
apply_total_class() (
    _atc_iface="$1"
    _atc_total="${2:-}"
    [ -n "$_atc_iface" ] || { write_error "no interface for the total class"; return 1; }
    if [ -z "$_atc_total" ]; then
        _atc_total=$(scgkeg_total_ceiling_kbps "$_atc_iface" 2>/dev/null || true)
    fi
    scgkeg_valid_uint "$_atc_total" || { write_error "cannot compute the total ceiling on $_atc_iface"; return 1; }
    _atc_current=$(scgkeg_class_ceil_kbit "$_atc_iface" "1:$SCGKEG_TOTAL_CLASS" 2>/dev/null || true)
    if scgkeg_valid_uint "$_atc_current" && [ "$_atc_current" -eq "$_atc_total" ] 2>/dev/null; then
        return 0
    fi
    scgkeg_tc class replace dev "$_atc_iface" parent "$SCGKEG_ROOT_HANDLE" \
        classid "1:$SCGKEG_TOTAL_CLASS" htb rate "${_atc_total}kbit" ceil "${_atc_total}kbit" \
        quantum "$SCGKEG_HTB_QUANTUM_BYTES" \
        2>"$ERROR_FILE" || {
        write_error "failed to install the total htb class on $_atc_iface: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
        return 1
    }
    if ! scgkeg_class_rate_ok "$_atc_iface" "1:$SCGKEG_TOTAL_CLASS" "$_atc_total"; then
        write_error "verification failed: total class 1:$SCGKEG_TOTAL_CLASS on $_atc_iface is not ${_atc_total}kbit"
        return 1
    fi
    return 0
)

apply_root_htb() (
    iface="$1"
    kbps="$2"
    kind=$(scgkeg_root_qdisc_kind "$iface" 2>/dev/null || true)
    if [ "$kind" != "htb" ]; then
        # A multiqueue root (mq/mqprio, what Android puts on Wi-Fi interfaces)
        # cannot be replaced in place: the kernel answers "Exclusivity flag on,
        # cannot modify". Remove it first; netd recreates one if it still wants
        # one, and the module's own root is what carries the policy.
        clear_exclusive_root "$iface"
        r2q=$(scgkeg_r2q_for "$kbps")
        if ! scgkeg_tc qdisc replace dev "$iface" root handle "$SCGKEG_ROOT_HANDLE" htb \
            default "$SCGKEG_GLOBAL_CLASS" r2q "$r2q" 2>"$ERROR_FILE"; then
            # Second attempt after clearing the root: some drivers only accept
            # a fresh add once the old root is gone.
            scgkeg_tc qdisc del dev "$iface" root 2>/dev/null || true
            scgkeg_tc qdisc add dev "$iface" root handle "$SCGKEG_ROOT_HANDLE" htb \
                default "$SCGKEG_GLOBAL_CLASS" r2q "$r2q" 2>"$ERROR_FILE" || {
                write_error "failed to install htb root on $iface: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
                return 1
            }
        fi
        installed=$(scgkeg_root_qdisc_kind "$iface" 2>/dev/null || true)
        if [ "$installed" != "htb" ]; then
            write_error "verification failed: root qdisc on $iface is ${installed:-unknown}, expected htb"
            scgkeg_tc qdisc del dev "$iface" root 2>/dev/null || true
            return 1
        fi
    fi

    # Total ceiling: the global rate plus every recorded per-device
    # download rate. The global cap lives on the default class (1:10),
    # not on 1:1: a device class under a too-small total is silently
    # capped by HTB at the parent's ceil, so 1:1 must hold the sum of
    # all configured caps.
    total=$(scgkeg_total_ceiling_kbps "$iface" "$kbps" 2>/dev/null || true)
    scgkeg_valid_uint "$total" || { write_error "cannot compute the total ceiling on $iface"; scgkeg_tc qdisc del dev "$iface" root 2>/dev/null || true; return 1; }
    scgkeg_tc class replace dev "$iface" parent "$SCGKEG_ROOT_HANDLE" \
        classid "1:$SCGKEG_TOTAL_CLASS" htb rate "${total}kbit" ceil "${total}kbit" \
        quantum "$SCGKEG_HTB_QUANTUM_BYTES" \
        2>"$ERROR_FILE" || {
        write_error "failed to install the total htb class on $iface: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
        scgkeg_tc qdisc del dev "$iface" root 2>/dev/null || true
        return 1
    }
    scgkeg_tc class replace dev "$iface" parent "1:$SCGKEG_TOTAL_CLASS" \
        classid "1:$SCGKEG_GLOBAL_CLASS" htb rate "${kbps}kbit" ceil "${kbps}kbit" \
        quantum "$SCGKEG_HTB_QUANTUM_BYTES" \
        2>"$ERROR_FILE" || {
        write_error "failed to install global htb class on $iface: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
        scgkeg_tc qdisc del dev "$iface" root 2>/dev/null || true
        return 1
    }
    if ! scgkeg_class_rate_ok "$iface" "1:$SCGKEG_TOTAL_CLASS" "$total"; then
        write_error "verification failed: total class 1:$SCGKEG_TOTAL_CLASS on $iface is not ${total}kbit"
        scgkeg_tc qdisc del dev "$iface" root 2>/dev/null || true
        return 1
    fi
    if ! scgkeg_class_rate_ok "$iface" "1:$SCGKEG_GLOBAL_CLASS" "$kbps"; then
        write_error "verification failed: default class 1:$SCGKEG_GLOBAL_CLASS on $iface is not ${kbps}kbit"
        scgkeg_tc qdisc del dev "$iface" root 2>/dev/null || true
        return 1
    fi
    # The default class carries the leaf too: unmatched traffic gets the
    # AQM, not just the devices with their own class. The total class
    # (1:1) is an interior class, not a leaf, so it gets none.
    ensure_leaf_fq_codel "$iface" "1:$SCGKEG_GLOBAL_CLASS"
    return 0
)

apply_root_tbf() (
    iface="$1"
    kbps="$2"
    burst=$(scgkeg_police_burst_bytes "$kbps")
    clear_exclusive_root "$iface"
    scgkeg_tc qdisc replace dev "$iface" root handle "$SCGKEG_ROOT_HANDLE" tbf \
        rate "${kbps}kbit" burst "$burst" latency 200ms 2>"$ERROR_FILE" || {
        write_error "failed to install tbf root on $iface: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
        return 1
    }
    if ! scgkeg_qdisc_rate_ok "$iface" "$kbps"; then
        write_error "verification failed: tbf root on $iface does not carry ${kbps}kbit"
        scgkeg_tc qdisc del dev "$iface" root 2>/dev/null || true
        return 1
    fi
    return 0
)

apply_global() (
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
        # The total follows the new global rate and the current device
        # rows: a device applied before the global must keep its rate.
        # apply_root_htb already set it, so this is a repair, not a
        # rebuild — and a failure here does not fail the apply.
        total=$(scgkeg_total_ceiling_kbps "$iface" "$kbps" 2>/dev/null || true)
        if ! apply_total_class "$iface" "$total" 2>/dev/null; then
            scgkeg_log "WARNING: total class on $iface could not be raised after a global apply; reconcile repairs it"
        fi
    else
        apply_root_tbf "$iface" "$kbps" || return 1
        mode=global-tbf
        save_owner "$iface" tbf || { write_error "could not save QoS ownership state"; return 1; }
    fi

    # The unlimited ceiling is the per-device-only tree, not a user limit.
    [ "$kbps" = "$SCGKEG_UNLIMITED_KBPS" ] && [ "$mode" = "global-htb" ] && mode=devices-only
    scgkeg_atomic_write "$POLICY_FILE" "LIMIT_KPS=$kbps
LIMIT_KBIT=${kbps}kbit
IFACE=$iface
MODE=$mode
TS=$(scgkeg_now)" || return 1
    clear_error
    if [ "$mode" = "devices-only" ]; then
        scgkeg_log "per-device htb tree ready: iface=$iface (no global limit)"
        printf 'Per-device tree ready on %s (no global limit)\n' "$iface"
    else
        scgkeg_log "global QoS applied: iface=$iface rate=${kbps}kps mode=$mode"
        printf 'Applied global limit: %skbit/s on %s (%s)\n' "$kbps" "$iface" "$mode"
    fi
    return 0
)

clear_global() (
    [ -f "$OWNER_FILE" ] || { "$SCGKEG_RM" -f "$POLICY_FILE" 2>/dev/null; clear_limit_lost global; return 0; }
    iface=$(owner_iface 2>/dev/null || true)
    # Per-device limits still need the htb tree: drop only the global cap by
    # going back to the unlimited ceiling, and keep the device classes.
    if [ -s "$DEVICE_FILE" ] && [ -n "$iface" ] && is_owned_root "$iface" && \
        [ "$(scgkeg_root_qdisc_kind "$iface" 2>/dev/null || true)" = "htb" ]; then
        if apply_global "$SCGKEG_UNLIMITED_KBPS" "$iface" >/dev/null 2>&1; then
            scgkeg_log "global limit removed on $iface; per-device limits kept"
            clear_limit_lost global
            return 0
        fi
    fi
    if [ -n "$iface" ] && is_owned_root "$iface" && scgkeg_iface_exists "$iface"; then
        scgkeg_tc qdisc del dev "$iface" root 2>/dev/null || {
            write_error "failed to remove SCGKEG root qdisc from $iface"
            return 1
        }
        scgkeg_log "global QoS removed: iface=$iface"
    fi
    "$SCGKEG_RM" -f "$OWNER_FILE" "$POLICY_FILE" "$DEVICE_FILE" "$DEVICE_V6_FILE" "$ERROR_FILE" 2>/dev/null || true
    clear_limit_lost global
    return 0
)

# --- Upload (ingress) policing -------------------------------------------
# Download shaping is egress on the hotspot interface. Upload from a connected
# device arrives on that interface's ingress, where the kernel cannot queue and
# schedule, so it is policed instead: traffic above the rate is dropped. Drops
# are counted by the kernel and visible in `tc -s filter show`.
#
#   ingress qdisc ffff:
#     prio 10..99   per-device police filters, matched on source IPv4
#     prio 999      catch-all police filter for everything else

ingress_iface_from_state() (
    if [ -f "$OWNER_UP_FILE" ]; then
        recorded=$(scgkeg_get_config "$OWNER_UP_FILE" iface 2>/dev/null || true)
        if [ -n "$recorded" ] && scgkeg_iface_exists "$recorded"; then
            printf '%s\n' "$recorded"
            return 0
        fi
    fi
    iface_from_state
)

# The police action and u32 match exist only in iproute2; BusyBox tc cannot do
# either, so refuse with a diagnostic rather than installing nothing.
require_ingress_tc() {
    if [ "$SCGKEG_TC_HTB" != "1" ]; then
        write_error "upload limits need iproute2 tc (u32 match plus the police action); current tc is $SCGKEG_TC_KIND ($SCGKEG_TC_CMD)"
        return 1
    fi
    return 0
}

ingress_ensure_qdisc() (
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
)

save_owner_up() (
    iface="$1"
    scgkeg_atomic_write "$OWNER_UP_FILE" "iface=$iface
root=$SCGKEG_INGRESS_HANDLE
kind=ingress"
)

# tc prints the filter slot as "pref" and the police rate as e.g. "512Kbit";
# accept either spelling of the slot so this survives iproute2 wording changes.
# The third argument names the protocol (default `ip`): the IPv6 catch-all
# shares prio 999 with the IPv4 one, so the rate check must look at the
# node of its own protocol. Real tc prints the police action on the
# continuation line after the `filter ... pref N` line, while the test mock
# prints the whole node on one line; the awk tracks the protocol of the
# current filter block, so both layouts work.
ingress_global_matches() (
    iface="$1"
    kbps="$2"
    proto="${3:-ip}"
    scgkeg_set_ingress_parent "$iface"
    # shellcheck disable=SC2086
    listing=$(scgkeg_tc filter show dev "$iface" $SCGKEG_INGRESS_PARENT 2>/dev/null | scgkeg_strip_noise)
    [ -n "$listing" ] || return 1
    printf '%s\n' "$listing" | "$SCGKEG_AWK" -v want="$kbps" -v proto="$proto" -v prio="$SCGKEG_INGRESS_GLOBAL_PRIO" '
        /^filter / {
            cur = ""; pr = ""
            for (i = 1; i <= NF; i++) {
                if ($i == "pref" || $i == "prio") cur = $(i + 1)
                if ($i == "protocol") pr = $(i + 1)
            }
        }
        /rate/ && cur == prio && pr == proto {
            for (i = 1; i < NF; i++) if ($i == "rate") {
                text = tolower($(i + 1))
                value = text
                sub(/[^0-9.].*$/, "", value)
                mult = 1
                if (text ~ /mbit|mbps/) mult = 1000
                if (text ~ /gbit|gbps/) mult = 1000000
                if (value != "" && (value * mult) + 0.5 >= want - 1 && (value * mult) - 0.5 <= want + 1) { found = 1 }
            }
        }
        END { exit found ? 0 : 1 }
    '
)

# True when a filter already sits at the catch-all priority.
ingress_global_prio_taken() (
    iface="$1"
    scgkeg_valid_iface "$iface" || return 1
    scgkeg_set_ingress_parent "$iface"
    # shellcheck disable=SC2086
    listing=$(scgkeg_tc filter show dev "$iface" $SCGKEG_INGRESS_PARENT 2>/dev/null | scgkeg_strip_noise)
    [ -n "$listing" ] || return 1
    printf '%s\n' "$listing" | "$SCGKEG_GREP" -Eqi "(pref|prio)[[:space:]]+$SCGKEG_INGRESS_GLOBAL_PRIO([[:space:]]|$)"
)

# Install one upload police filter. The caller deletes the module's old
# node at the pref first: a `filter replace` without a handle creates a
# NEW u32 node instead of replacing the old one, so a plain replace
# stacks duplicates. `filter add` is also the form verified on-device
# (v1.3.4 only verified `add`); after the pre-delete the pref is empty,
# so `add` cannot fail with EEXIST.
install_global_up_filter() (
    iface="$1"; kbps="$2"; burst="$3"
    scgkeg_set_ingress_parent "$iface"
    # shellcheck disable=SC2086
    scgkeg_tc filter add dev "$iface" $SCGKEG_INGRESS_PARENT protocol ip \
        prio "$SCGKEG_INGRESS_GLOBAL_PRIO" u32 match u32 0 0 \
        police rate "${kbps}kbit" burst "$burst" drop 2>"$ERROR_FILE"
)

# The IPv6 catch-all: same prio 999, same rate, `protocol ipv6`. It is a
# second police node, not a second limit: upload is policed per protocol,
# so the global upload cap is R per protocol (2R in total) — see the
# file header comment on DEVICE_V6_FILE.
install_global_up_filter6() (
    iface="$1"; kbps="$2"; burst="$3"
    scgkeg_set_ingress_parent "$iface"
    # shellcheck disable=SC2086
    scgkeg_tc filter add dev "$iface" $SCGKEG_INGRESS_PARENT protocol ipv6 \
        prio "$SCGKEG_INGRESS_GLOBAL_PRIO" u32 match u32 0 0 \
        police rate "${kbps}kbit" burst "$burst" drop 2>"$ERROR_FILE"
)

install_device_up_filter() (
    iface="$1"; prio="$2"; address="$3"; kbps="$4"; burst="$5"
    scgkeg_set_ingress_parent "$iface"
    # shellcheck disable=SC2086
    scgkeg_tc filter add dev "$iface" $SCGKEG_INGRESS_PARENT protocol ip \
        prio "$prio" u32 match ip src "$address"/32 \
        police rate "${kbps}kbit" burst "$burst" drop 2>"$ERROR_FILE"
)

# The IPv6 sibling of a per-device upload police filter: same prio, same
# rate, `match ip6 src <addr>/128`.
install_device_up_filter6() (
    iface="$1"; prio="$2"; address="$3"; kbps="$4"; burst="$5"
    scgkeg_set_ingress_parent "$iface"
    # shellcheck disable=SC2086
    scgkeg_tc filter add dev "$iface" $SCGKEG_INGRESS_PARENT protocol ipv6 \
        prio "$prio" u32 match ip6 src "$address"/128 \
        police rate "${kbps}kbit" burst "$burst" drop 2>"$ERROR_FILE"
)

# The IPv6 addresses a device's upload cap covers, from its recorded v6 rows
# (qos.devices.up.v6: addr|kbps|prio|iface|mac|ts). A device with no v6 record
# is not required to have a v6 node: the v6 add may have failed, or the device
# may have no global v6 address at all.
device_up_v6_addrs() (
    duv_prio="$1"; duv_iface="$2"
    [ -f "$DEVICE_UP_V6_FILE" ] || exit 0
    "$SCGKEG_AWK" -F'|' -v p="$duv_prio" -v f="$duv_iface" '$3 == p && $4 == f && $1 != "" { print $1 }' "$DEVICE_UP_V6_FILE" 2>/dev/null
)

# The whole recorded per-device upload policy for one device: the IPv4 node,
# plus one IPv6 node per recorded v6 address. Never the IPv4 address as a v6
# key (review 3.3).
device_up_matches() (
    dum_iface="$1"; dum_prio="$2"; dum_addr="$3"; dum_kbps="$4"
    ingress_device_single "$dum_iface" "$dum_prio" "$dum_addr" "$dum_kbps" || exit 1
    for dum_v6 in $(device_up_v6_addrs "$dum_prio" "$dum_iface"); do
        ingress_device_single "$dum_iface" "$dum_prio" "$dum_v6" "$dum_kbps" ipv6 || exit 1
    done
    exit 0
)

# True when the catch-all pref holds exactly one police node of PROTOCOL
# and it carries the requested rate. The old check (any node matches)
# passed with three stacked nodes while the kernel enforced the oldest.
ingress_global_single() (
    iface="$1"; kbps="$2"; proto="${3:-ip}"
    [ "$(scgkeg_ingress_police_count "$iface" "$SCGKEG_INGRESS_GLOBAL_PRIO" "$proto" 2>/dev/null)" = "1" ] || return 1
    ingress_global_matches "$iface" "$kbps" "$proto"
)

# True when the device pref holds exactly one police node, it matches the
# device address, and it carries the requested rate. For IPv6 the count
# is per address: a device with two IPv6 addresses has two nodes at one
# prio by design.
ingress_device_single() (
    iface="$1"; prio="$2"; address="$3"; kbps="$4"; proto="${5:-ip}"
    if [ "$proto" = "ipv6" ]; then
        [ "$(scgkeg_ingress_police_count_for_ip "$iface" "$prio" "$address/128" ipv6 2>/dev/null)" = "1" ] || return 1
        rate=$(scgkeg_ingress_rate_for_ip "$iface" "$prio" "$address" ipv6 2>/dev/null || true)
        [ -n "$rate" ] && [ "$rate" = "$kbps" ] || return 1
        scgkeg_ingress_has_ip6 "$iface" "$prio" "$address" 2>/dev/null
        return $?
    fi
    [ "$(scgkeg_ingress_police_count "$iface" "$prio" ip 2>/dev/null)" = "1" ] || return 1
    rate=$(scgkeg_ingress_first_rate_kbit "$iface" "$prio" ip 2>/dev/null || true)
    [ -n "$rate" ] && [ "$rate" = "$kbps" ] || return 1
    scgkeg_set_ingress_parent "$iface"
    # shellcheck disable=SC2086
    listing=$(scgkeg_tc filter show dev "$iface" $SCGKEG_INGRESS_PARENT 2>/dev/null | scgkeg_strip_noise)
    [ -n "$listing" ] || return 1
    # Prio-constrained, block-tracked, offset-checked via the shared
    # helper (external P1-5 / P1-11): the old tail scanned the whole
    # listing with no prio constraint.
    scgkeg_ingress_has_ip "$iface" "$prio" "$address" ip
)

# One IPv6 catch-all failure, recorded the same way by the apply and by the
# reconcile retry: keep tc's own words before anything clears them
# (ERROR_FILE holds the stderr of the failed add), snapshot the ingress
# filter list for the bundle, drop any half-installed v6 node, log the
# warning and write the data file. The two call sites had their own copy of
# this block and had already drifted, so there is one helper now. CONTEXT is
# the verb phrase that genuinely differs between them; SUFFIX is appended to
# the log line.
record_up_v6_failure() (
    iface="$1"; kbps="$2"; context="$3"; suffix="${4:-}"
    reason=$("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null | "$SCGKEG_TR" '\n' ' ' | "$SCGKEG_CUT" -c1-200)
    [ -n "$reason" ] || reason="no tc error output (add returned success or read-back found no single ipv6 node)"
    scgkeg_set_ingress_parent "$iface"
    # shellcheck disable=SC2086
    listing=$(scgkeg_tc filter show dev "$iface" $SCGKEG_INGRESS_PARENT 2>&1 | "$SCGKEG_HEAD" -n 40)
    scgkeg_ingress_del "$iface" "$SCGKEG_INGRESS_GLOBAL_PRIO" ipv6 2>/dev/null || true
    scgkeg_log "WARNING: IPv6 upload catch-all $context on $iface; global upload is IPv4-only (tc: $reason)$suffix"
    scgkeg_atomic_write "$UP_V6_ERROR_FILE" "iface=$iface
rate_kbps=$kbps
ts=$(scgkeg_now)
tc_error=$reason
ingress_filters_at_failure:
$listing" 2>/dev/null || true
)

# The upload health check is protocol-blind by itself: ingress_global_matches
# defaults to IPv4, so an apply that installed only the IPv4 catch-all reads
# as healthy every tick and the IPv6 gap is never looked at again. This step
# notices an IPv6-only gap and retries the IPv6 node alone, never touching
# the verified IPv4 node. Guards, in order, so a device that cannot do it is
# not retried forever and the tick does not turn into noise:
#   1. a verified IPv6 node at the policy rate: nothing to do;
#   2. this (iface, rate) was already attempted and failed since the last
#      successful install: nothing to do;
#   3. the capability must say IPv6 is supported (the probe runs at most
#      once per signature, because it is only reached after 1 and 2).
# A gap is also a lost limit, so it is recorded as an upload-ipv6 event and
# cleared when the node is back: the bundle can then show lost-then-restored
# for IPv6 the way it already does for IPv4.
reconcile_up_ipv6() (
    iface="$1"; kbps="$2"
    if ingress_global_matches "$iface" "$kbps" ipv6; then
        clear_limit_lost upload-ipv6
        return 0
    fi
    sig="$iface|$kbps"
    [ "$("$SCGKEG_CAT" "$UP_V6_TRIED_FILE" 2>/dev/null || true)" = "$sig" ] && return 0
    scgkeg_tc_ipv6 "$iface" || return 0
    scgkeg_atomic_write "$UP_V6_TRIED_FILE" "$sig" 2>/dev/null || true
    record_limit_lost upload-ipv6 upload-ipv6-lost "iface=$iface rate=${kbps}kps"
    scgkeg_set_ingress_parent "$iface"
    burst=$(scgkeg_police_burst_bytes "$kbps")
    scgkeg_ingress_del "$iface" "$SCGKEG_INGRESS_GLOBAL_PRIO" ipv6 2>/dev/null || true
    if install_global_up_filter6 "$iface" "$kbps" "$burst" && ingress_global_single "$iface" "$kbps" ipv6; then
        scgkeg_set_config "$POLICY_UP_FILE" IPV6 full 2>/dev/null || true
        "$SCGKEG_RM" -f "$UP_V6_ERROR_FILE" 2>/dev/null || true
        # The attempt marker is there to stop a FAILING retry from running
        # every tick, not to make the recovery one-shot. A retry that worked
        # clears it, so a second loss in the same boot (a tc flush, a rebuilt
        # clsact) gets its own attempt instead of waiting for a reboot. A
        # retry that failed keeps it, so a permanent failure still fires once.
        "$SCGKEG_RM" -f "$UP_V6_TRIED_FILE" 2>/dev/null || true
        clear_limit_lost upload-ipv6
        scgkeg_log "upload IPv6 catch-all restored: iface=$iface rate=${kbps}kps (the IPv4 node was untouched)"
        return 0
    fi
    record_up_v6_failure "$iface" "$kbps" "retry failed" " (not retried again for this rate until reboot)"
    clear_error
    return 0
)

apply_global_up() (
    rate="$1"
    iface="${2:-$(ingress_iface_from_state 2>/dev/null || true)}"
    [ -n "$iface" ] || { write_error "no hotspot interface available"; return 1; }
    scgkeg_iface_exists "$iface" || { write_error "interface does not exist: $iface"; return 1; }
    kbps=$(scgkeg_rate_kbps "$rate") || { write_error "invalid rate: $rate"; return 1; }
    require_tc || return 1
    require_ingress_tc || return 1
    ingress_ensure_qdisc "$iface" || return 1
    scgkeg_set_ingress_parent "$iface"

    # A `filter replace` at prio 999 would silently destroy whatever filter
    # already sits there, so refuse when the slot is taken and the module
    # holds no owner record for this interface saying it is its own
    # (a re-apply after a drift may replace its own filter). Per-device
    # slots (10-99) are allocated from the module's own records only and
    # are not covered here.
    if ingress_global_prio_taken "$iface" && \
        [ "$(scgkeg_get_config "$OWNER_UP_FILE" iface 2>/dev/null || true)" != "$iface" ]; then
        write_error "prio $SCGKEG_INGRESS_GLOBAL_PRIO on $iface is already used by a filter this module does not own; refusing to replace it"
        return 1
    fi

    burst=$(scgkeg_police_burst_bytes "$kbps")
    # Delete-then-add. A `filter replace` without a handle creates a NEW
    # u32 node instead of replacing the old one: three applies left three
    # pref-999 nodes on-device (256, 256, 1024) and the kernel enforced the
    # oldest, 256, while the status reported 1024. The foreign-filter
    # guard above has already refused when the slot is not ours, so this
    # delete only ever removes our own node; deleting a filter that is
    # already gone is expected (EINVAL) and is ignored.
    scgkeg_ingress_del "$iface" "$SCGKEG_INGRESS_GLOBAL_PRIO" 2>/dev/null || true
    if ! install_global_up_filter "$iface" "$kbps" "$burst"; then
        write_error "failed to install upload police filter on $iface: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
        return 1
    fi
    if ! ingress_global_single "$iface" "$kbps"; then
        # The pre-delete should have left the pref empty. If a duplicate
        # survived it, clear the pref and install once more before giving
        # up, instead of reporting a limit the kernel does not enforce.
        scgkeg_log "upload police filter on $iface pref $SCGKEG_INGRESS_GLOBAL_PRIO is not a single ${kbps}kbit node; reinstalling once"
        scgkeg_ingress_del "$iface" "$SCGKEG_INGRESS_GLOBAL_PRIO" 2>/dev/null || true
        if ! install_global_up_filter "$iface" "$kbps" "$burst"; then
            write_error "failed to reinstall upload police filter on $iface: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
            return 1
        fi
        if ! ingress_global_single "$iface" "$kbps"; then
            # The reinstalled node is live but unverified: delete it before
            # returning, or the next apply is refused by the foreign-filter
            # guard (3.5). Both protocols: the IPv6 catch-all is not installed
            # yet here, but a stale v6 node from an earlier partial state
            # must not survive either.
            scgkeg_ingress_del_pref "$iface" "$SCGKEG_INGRESS_GLOBAL_PRIO" || \
                scgkeg_log "WARNING: could not delete the unverified upload police filter on $iface pref $SCGKEG_INGRESS_GLOBAL_PRIO; the next apply may be refused — delete it by hand: tc filter del dev $iface ingress pref $SCGKEG_INGRESS_GLOBAL_PRIO"
            write_error "verification failed: upload police filter on $iface is not a single ${kbps}kbit node at pref $SCGKEG_INGRESS_GLOBAL_PRIO"
            return 1
        fi
    fi

    # IPv6 catch-all, same prio and rate, installed after the IPv4 node is
    # verified. A v6 failure rolls back only the v6 node: the verified IPv4
    # catch-all above stays in place and the apply still succeeds, with the
    # gap logged and reported — never a silent IPv4-only limit, and never a
    # failed IPv4 apply because IPv6 could not be installed.
    up_v6=unknown
    if scgkeg_tc_ipv6 "$iface"; then
        scgkeg_ingress_del "$iface" "$SCGKEG_INGRESS_GLOBAL_PRIO" ipv6 2>/dev/null || true
        if install_global_up_filter6 "$iface" "$kbps" "$burst" && ingress_global_single "$iface" "$kbps" ipv6; then
            up_v6=full
            "$SCGKEG_RM" -f "$UP_V6_ERROR_FILE" 2>/dev/null || true
            clear_limit_lost upload-ipv6
        else
            up_v6=partial-ipv6
            record_up_v6_failure "$iface" "$kbps" "could not be installed"
            # IPv6 upload is open right now, and that is a lost limit like
            # any other: record it once so status, the WebUI and the bundle
            # show lost-then-restored for IPv6 instead of silence. The next
            # successful install or reconcile retry clears it.
            record_limit_lost upload-ipv6 upload-ipv6-lost "iface=$iface rate=${kbps}kps"
        fi
    else
        [ "$?" = "1" ] && up_v6=unsupported || up_v6=unknown
        scgkeg_log "IPv6 upload catch-all not installed on $iface (capability: $up_v6); global upload is IPv4-only"
    fi

    save_owner_up "$iface" || { write_error "could not save upload ownership state"; scgkeg_ingress_del_pref "$iface" "$SCGKEG_INGRESS_GLOBAL_PRIO" 2>/dev/null || scgkeg_log "WARNING: could not delete the orphaned upload police filter on $iface pref $SCGKEG_INGRESS_GLOBAL_PRIO; the next apply may be refused — delete it by hand: tc filter del dev $iface ingress pref $SCGKEG_INGRESS_GLOBAL_PRIO"; return 1; }
    # IPV6= is a record of what this apply managed to install, kept for the
    # diagnostic bundle. Nothing reads it back as state: the authoritative
    # answer to "is the IPv6 node there" is tc itself (ingress_global_matches
    # with the ipv6 selector), which is what the reconcile retry asks.
    scgkeg_atomic_write "$POLICY_UP_FILE" "LIMIT_KPS=$kbps
LIMIT_KBIT=${kbps}kbit
IFACE=$iface
MODE=ingress-police
IPV6=$up_v6
TS=$(scgkeg_now)" || { scgkeg_ingress_del_pref "$iface" "$SCGKEG_INGRESS_GLOBAL_PRIO" 2>/dev/null || scgkeg_log "WARNING: could not delete the orphaned upload police filter on $iface pref $SCGKEG_INGRESS_GLOBAL_PRIO; the next apply may be refused — delete it by hand: tc filter del dev $iface ingress pref $SCGKEG_INGRESS_GLOBAL_PRIO"; return 1; }
    # Deliberately NOT recording the attempt here: the reconcile retry is what
    # records it, so an apply that left the IPv6 node missing still gets its
    # one retry this boot. Recording it here made the retry unreachable on a
    # device, because the first apply after boot is the one that writes it.
    clear_error
    scgkeg_log "upload policy applied: iface=$iface rate=${kbps}kps mode=ingress-police ipv6=$up_v6"
    case "$up_v6" in
        full) printf 'Applied upload limit: %skbit/s on %s (ingress policing, excess dropped; IPv6 catch-all installed, fully limited)\n' "$kbps" "$iface" ;;
        partial-ipv6) printf 'Applied upload limit: %skbit/s on %s (ingress policing, excess dropped; IPv6 catch-all NOT installed — IPv4 only)\n' "$kbps" "$iface" ;;
        unsupported) printf 'Applied upload limit: %skbit/s on %s (ingress policing, excess dropped; IPv6 unsupported by this tc/kernel — IPv4 only)\n' "$kbps" "$iface" ;;
        *) printf 'Applied upload limit: %skbit/s on %s (ingress policing, excess dropped; IPv6 capability unknown — IPv4 only)\n' "$kbps" "$iface" ;;
    esac
    return 0
)

# True when none of the module's RECORDED upload filters remains on the
# ingress hook of IFACE: the per-device prios recorded for that interface
# plus the catch-all 999 when IFACE is the owner interface in $2. A
# foreign filter at a module prio (10-99, 999) no longer blocks the
# verification: it is not ours to delete, and the old check (any filter
# in 10-99/999) made cleanup fail — and keep the module's state files —
# whenever another tool owned a filter in that range.
ingress_recorded_filters_gone() (
    iface="$1"
    owner="${2:-}"
    scgkeg_valid_iface "$iface" || return 1
    scgkeg_set_ingress_parent "$iface"
    # shellcheck disable=SC2086
    listing=$(scgkeg_tc filter show dev "$iface" $SCGKEG_INGRESS_PARENT 2>/dev/null | scgkeg_strip_noise)
    [ -n "$listing" ] || return 0
    if [ -f "$DEVICE_UP_FILE" ]; then
        while IFS='|' read -r dip dkbps dprio dif dts; do
            [ "$dif" = "$iface" ] || continue
            [ -n "$dprio" ] || continue
            printf '%s\n' "$listing" | "$SCGKEG_GREP" -Eqi "(pref|prio)[[:space:]]+$dprio([[:space:]]|$)" && return 1
        done < "$DEVICE_UP_FILE"
    fi
    if [ "$owner" = "$iface" ]; then
        printf '%s\n' "$listing" | "$SCGKEG_GREP" -Eqi "(pref|prio)[[:space:]]+$SCGKEG_INGRESS_GLOBAL_PRIO([[:space:]]|$)" && return 1
    fi
    return 0
)

# Standalone removal of the module's own upload police filters. Reads all
# upload records (DEVICE_UP_FILE plus the owner interface in $1), deletes
# the catch-all filter and each per-device filter by its recorded
# iface/prio, and verifies from `tc filter show` that no SCGKEG police
# filter remains. It never deletes a qdisc — a shared clsact hook belongs
# to Android — and it deletes no ownership or state file itself; callers
# drop the state files only after this returns 0. A filter is only deleted
# when `filter show` still lists it, so a filter the kernel already
# dropped (reboot, netd) does not fail the removal. Clear and Uninstall
# share this one path (clear_global_up() and cleanup() both call it).
remove_owned_upload_filters() (
    owner="${1:-}"
    if [ -f "$DEVICE_UP_FILE" ]; then
        while IFS='|' read -r dip dkbps dprio dif dts; do
            [ -n "$dip" ] || continue
            [ -n "$dif" ] || continue
            scgkeg_iface_exists "$dif" || continue
            ingress_present "$dif" || continue
            scgkeg_set_ingress_parent "$dif"
            # shellcheck disable=SC2086
            listing=$(scgkeg_tc filter show dev "$dif" $SCGKEG_INGRESS_PARENT 2>/dev/null | scgkeg_strip_noise)
            printf '%s\n' "$listing" | "$SCGKEG_GREP" -Eqi "(pref|prio)[[:space:]]+$dprio([[:space:]]|$)" || continue
            scgkeg_ingress_del "$dif" "$dprio" 2>"$ERROR_FILE" || {
                write_error "failed to delete upload police filter prio $dprio for $dip on $dif: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
                return 1
            }
            # The IPv6 sibling shares the prio: a pref-scoped delete that
            # names only one protocol would leave the other behind, and
            # the verification below (any protocol at the prio) would
            # then fail the removal.
            # The IPv6 sibling only exists where its install succeeded. On this
            # kernel it does not, and deleting a filter that was never there
            # writes RTNETLINK 'Invalid argument' into the error file and fails
            # the removal for a filter nobody installed.
            if [ "$(scgkeg_ingress_police_count "$dif" "$dprio" ipv6 2>/dev/null || echo 0)" != "0" ]; then
                scgkeg_ingress_del "$dif" "$dprio" ipv6 2>"$ERROR_FILE" || {
                    write_error "failed to delete IPv6 upload police filter prio $dprio for $dip on $dif: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
                    return 1
                }
            fi
        done < "$DEVICE_UP_FILE"
    fi
    if [ -n "$owner" ] && scgkeg_iface_exists "$owner" && ingress_present "$owner"; then
        scgkeg_set_ingress_parent "$owner"
        # shellcheck disable=SC2086
        listing=$(scgkeg_tc filter show dev "$owner" $SCGKEG_INGRESS_PARENT 2>/dev/null | scgkeg_strip_noise)
        if printf '%s\n' "$listing" | "$SCGKEG_GREP" -Eqi "(pref|prio)[[:space:]]+$SCGKEG_INGRESS_GLOBAL_PRIO([[:space:]]|$)"; then
            scgkeg_ingress_del "$owner" "$SCGKEG_INGRESS_GLOBAL_PRIO" 2>"$ERROR_FILE" || {
                write_error "failed to delete upload police filter prio $SCGKEG_INGRESS_GLOBAL_PRIO on $owner: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
                return 1
            }
            if [ "$(scgkeg_ingress_police_count "$owner" "$SCGKEG_INGRESS_GLOBAL_PRIO" ipv6 2>/dev/null || echo 0)" != "0" ]; then
                scgkeg_ingress_del "$owner" "$SCGKEG_INGRESS_GLOBAL_PRIO" ipv6 2>"$ERROR_FILE" || {
                    write_error "failed to delete IPv6 upload police filter prio $SCGKEG_INGRESS_GLOBAL_PRIO on $owner: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
                    return 1
                }
            fi
        fi
    fi
    # Verify only after every deletion (device and catch-all): checking
    # between them would always fail while the catch-all is still installed.
    # A while loop over a pipe would run in a subshell and swallow the
    # return, so the interface list goes through a temp file.
    ifaces_list="${DEVICE_UP_FILE}.ifaces.$$"
    if [ -f "$DEVICE_UP_FILE" ]; then
        "$SCGKEG_AWK" -F'|' '!seen[$4]++ && $4 != "" { print $4 }' "$DEVICE_UP_FILE" > "$ifaces_list" 2>/dev/null || : > "$ifaces_list"
    else
        : > "$ifaces_list" 2>/dev/null || true
    fi
    [ -n "$owner" ] && printf '%s\n' "$owner" >> "$ifaces_list" 2>/dev/null
    while IFS= read -r dif; do
        [ -n "$dif" ] || continue
        scgkeg_iface_exists "$dif" || continue
        ingress_present "$dif" || continue
        if ! ingress_recorded_filters_gone "$dif" "$owner"; then
            write_error "upload police filters still present on $dif after removal"
            "$SCGKEG_RM" -f "$ifaces_list" 2>/dev/null || true
            return 1
        fi
    done < "$ifaces_list"
    "$SCGKEG_RM" -f "$ifaces_list" 2>/dev/null || true
    return 0
)

clear_global_up() (
    iface=$(scgkeg_get_config "$OWNER_UP_FILE" iface 2>/dev/null || true)
    if [ -n "$iface" ] && scgkeg_iface_exists "$iface" && ingress_present "$iface"; then
        if ingress_shared "$iface"; then
            # clsact belongs to Android; removing it would break netd's own
            # filters, so the qdisc stays — but the module's own police
            # filters must still be deleted one by one and verified gone
            # before any state file is touched. Deleting the records first
            # would orphan the filters in the kernel.
            if ! remove_owned_upload_filters "$iface"; then
                return 1
            fi
            scgkeg_log "upload policy removed: iface=$iface (clsact left in place, module filters deleted)"
        else
            scgkeg_tc qdisc del dev "$iface" ingress 2>/dev/null || {
                write_error "failed to remove ingress qdisc from $iface"
                return 1
            }
            scgkeg_log "upload policy removed: iface=$iface"
        fi
    elif [ -z "$iface" ] && [ -f "$DEVICE_UP_FILE" ]; then
        # No ownership record, but per-device upload records survive: remove
        # the filters they name, on the interface each record names, without
        # touching any qdisc (nothing proves which one is ours).
        if ! remove_owned_upload_filters ""; then
            return 1
        fi
    fi
    "$SCGKEG_RM" -f "$OWNER_UP_FILE" "$POLICY_UP_FILE" "$DEVICE_UP_FILE" "$DEVICE_UP_V6_FILE" 2>/dev/null || true
    clear_limit_lost upload
    return 0
)

device_up_prio_for() (
    address="$1"
    [ -f "$DEVICE_UP_FILE" ] || return 1
    "$SCGKEG_AWK" -F'|' -v ip="$address" '$1 == ip { print $3; exit }' "$DEVICE_UP_FILE" 2>/dev/null
)

device_up_alloc_prio() (
    used=""
    if [ -f "$DEVICE_UP_FILE" ]; then
        used=$("$SCGKEG_AWK" -F'|' '{ print $3 }' "$DEVICE_UP_FILE" 2>/dev/null | "$SCGKEG_TR" '\n' ' ')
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
)

# --- IPv6 per-device shaping ----------------------------------------------
# A device limit is installed for the IPv4 address and, when the tc/kernel
# accepts `match ip6` filters, for every known global IPv6 address of the
# same MAC. Download: one filter per address, all pointing at the same HTB
# class, so IPv4+IPv6 download share one cap. Upload: one police node per
# address at the same prio, each at the device rate — policing holds no
# shared state, so upload is R per protocol (2R in total). That asymmetry
# is inherent to the two mechanisms and is documented, not hidden.
#
# Every helper in this section prints a coverage word and returns 0: the
# IPv4 limit is installed and verified before any of this runs, and an
# IPv6 failure must never fail the IPv4 apply. A failure leaves only that
# address uninstalled — the verified IPv4 limit and any verified IPv6
# siblings stand, and the follow pass in reconcile() retries the missing
# address next cycle. Coverage words:
#   full | partial-ipv6 | unsupported | unknown | none
# `none` means the device has no known global IPv6 address (or no MAC to
# look one up by): there is nothing to shape, and the apply made no extra
# tc call at all — not even the probe.

# Rewrite the IPv6 record file for one device slot (classid for download,
# prio for upload): drop every row for that slot on that interface, then
# append one row per installed address. Records are
# addr|kbps|slot|iface|mac|ts, 0600, atomic rename.
write_device_v6_records() (
    file="$1"; slot="$2"; iface="$3"; mac="$4"; kbps="$5"; addrs="$6"
    temp="${file}.new.$$"
    if [ -f "$file" ]; then
        "$SCGKEG_AWK" -F'|' -v s="$slot" -v f="$iface" '$3 != s || $4 != f' "$file" > "$temp" 2>/dev/null || : > "$temp"
    else
        : > "$temp"
    fi
    now=$(scgkeg_now)
    for w_addr in $addrs; do
        printf '%s|%s|%s|%s|%s|%s\n' "$w_addr" "$kbps" "$slot" "$iface" "$mac" "$now" >> "$temp"
    done
    "$SCGKEG_CHMOD" 0600 "$temp" 2>/dev/null || true
    "$SCGKEG_MV" -f "$temp" "$file" 2>/dev/null
    [ -s "$file" ] || "$SCGKEG_RM" -f "$file" 2>/dev/null
)

# Drop every IPv6 record for one slot on one interface.
drop_device_v6_records() (
    file="$1"; slot="$2"; iface="$3"
    [ -f "$file" ] || return 0
    temp="${file}.new.$$"
    "$SCGKEG_AWK" -F'|' -v s="$slot" -v f="$iface" '$3 != s || $4 != f' "$file" > "$temp" 2>/dev/null || { "$SCGKEG_RM" -f "$temp" 2>/dev/null; return 1; }
    "$SCGKEG_MV" -f "$temp" "$file" 2>/dev/null || return 1
    [ -s "$file" ] || "$SCGKEG_RM" -f "$file" 2>/dev/null
    return 0
)

# Install one IPv6 download filter for ADDRESS at PRIO pointing at
# CLASSID, delete-then-add, verified by read-back.
install_device_v6_filter() (
    iface="$1"; prio="$2"; address="$3"; classid="$4"
    scgkeg_egress_v6_del "$iface" "$prio" "$address" 2>/dev/null || true
    if ! scgkeg_tc filter add dev "$iface" parent "$SCGKEG_ROOT_HANDLE" protocol ipv6 prio "$prio" u32 \
        match ip6 dst "$address"/128 flowid "$classid" 2>>"$ERROR_FILE"; then
        return 1
    fi
    scgkeg_filter_has_ip "$iface" "$SCGKEG_ROOT_HANDLE" "$address" "$classid" ipv6 || return 1
    [ "$(scgkeg_egress_filter_count_for_ip "$iface" "$prio" "$address/128" ipv6 2>/dev/null)" = "1" ] || return 1
    return 0
)

# Install the IPv6 download siblings for one device limit. Prints the
# coverage word.
apply_device_v6() (
    iface="$1"; address="$2"; minor="$3"; classid="$4"; kbps="$5"
    mac=$(bind_mac_for_ip "$address" 2>/dev/null || true)
    [ -n "$mac" ] || { printf 'none\n'; return 0; }
    addrs=$(scgkeg_ipv6_addrs_for_mac "$mac" 2>/dev/null || true)
    [ -n "$addrs" ] || { printf 'none\n'; return 0; }
    if scgkeg_tc_ipv6 "$iface"; then
        :
    else
        [ "$?" = "1" ] && { printf 'unsupported\n'; return 0; } || { printf 'unknown\n'; return 0; }
    fi
    installed=""; uncovered=""
    for v6_addr in $addrs; do
        if install_device_v6_filter "$iface" "$minor" "$v6_addr" "$classid"; then
            installed="$installed $v6_addr"
        else
            uncovered="$uncovered $v6_addr"
        fi
    done
    installed=$(printf '%s' "$installed" | "$SCGKEG_SED" 's/^ //')
    uncovered=$(printf '%s' "$uncovered" | "$SCGKEG_SED" 's/^ //')
    write_device_v6_records "$DEVICE_V6_FILE" "$classid" "$iface" "$mac" "$kbps" "$installed" || true
    if [ -n "$uncovered" ]; then
        scgkeg_log "WARNING: IPv6 download filter(s) could not be installed for $address (mac=$mac): $uncovered"
        printf 'partial-ipv6\n'
    else
        printf 'full\n'
    fi
    return 0
)

# Install the IPv6 upload siblings for one device upload limit. Prints the
# coverage word: full | partial-ipv6 | unsupported | unknown | none |
# unidentified. `none` means the device is known and has no IPv6 address,
# so there is nothing to shape. `unidentified` means the module could not
# tell which device this is: its IPv6 coverage is unconfirmed, not absent,
# and the two must never share a sentence.
apply_device_up_v6() (
    iface="$1"; address="$2"; prio="$3"; kbps="$4"
    mac=$(bind_mac_for_ip "$address" 2>/dev/null || true)
    [ -n "$mac" ] || { printf 'unidentified\n'; return 0; }
    addrs=$(scgkeg_ipv6_addrs_for_mac "$mac" 2>/dev/null || true)
    [ -n "$addrs" ] || { printf 'none\n'; return 0; }
    if scgkeg_tc_ipv6 "$iface"; then
        :
    else
        [ "$?" = "1" ] && { printf 'unsupported\n'; return 0; } || { printf 'unknown\n'; return 0; }
    fi
    burst=$(scgkeg_police_burst_bytes "$kbps")
    installed=""; uncovered=""
    for v6_addr in $addrs; do
        scgkeg_ingress_v6_del "$iface" "$prio" "$v6_addr" 2>/dev/null || true
        if install_device_up_filter6 "$iface" "$prio" "$v6_addr" "$kbps" "$burst" && \
            ingress_device_single "$iface" "$prio" "$v6_addr" "$kbps" ipv6; then
            installed="$installed $v6_addr"
        else
            scgkeg_ingress_v6_del "$iface" "$prio" "$v6_addr" 2>/dev/null || true
            uncovered="$uncovered $v6_addr"
        fi
    done
    installed=$(printf '%s' "$installed" | "$SCGKEG_SED" 's/^ //')
    uncovered=$(printf '%s' "$uncovered" | "$SCGKEG_SED" 's/^ //')
    write_device_v6_records "$DEVICE_UP_V6_FILE" "$prio" "$iface" "$mac" "$kbps" "$installed" || true
    if [ -n "$uncovered" ]; then
        scgkeg_log "WARNING: IPv6 upload filter(s) could not be installed for $address (mac=$mac): $uncovered"
        printf 'partial-ipv6\n'
    else
        printf 'full\n'
    fi
    return 0
)

# Remove every IPv6 filter and record for one device slot (classid for
# download, prio for upload) on one interface. The v4 removal that calls
# this has already decided the slot is ours.
remove_device_v6_slot() (
    file="$1"; slot="$2"; iface="$3"; direction="$4"
    [ -f "$file" ] || return 0
    while IFS='|' read -r v6_addr _ v6_slot v6_iface _; do
        [ -n "$v6_addr" ] || continue
        [ "$v6_slot" = "$slot" ] || continue
        [ "$v6_iface" = "$iface" ] || continue
        if [ "$direction" = "up" ]; then
            scgkeg_ingress_v6_del "$iface" "$slot" "$v6_addr" 2>/dev/null || true
        else
            scgkeg_egress_v6_del "$iface" "$slot" "$v6_addr" 2>/dev/null || true
        fi
    done < "$file"
    drop_device_v6_records "$file" "$slot" "$iface" || true
    return 0
)

apply_device_up() (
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
    scgkeg_set_ingress_parent "$iface"

    prio=$(device_up_prio_for "$address" 2>/dev/null || true)
    [ -n "$prio" ] || prio=$(device_up_alloc_prio) || { write_error "no free upload filter slot available"; return 1; }
    burst=$(scgkeg_police_burst_bytes "$kbps")

    # Delete-then-add, like the global upload filter: a `filter replace`
    # without a handle stacks a new node per apply instead of replacing
    # the old one. The prio comes from this module's own record, so the
    # delete only ever removes our own node for this device.
    scgkeg_ingress_del "$iface" "$prio" 2>/dev/null || true
    if ! install_device_up_filter "$iface" "$prio" "$address" "$kbps" "$burst"; then
        write_error "failed to install upload filter for $address: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
        return 1
    fi
    if ! ingress_device_single "$iface" "$prio" "$address" "$kbps"; then
        scgkeg_log "upload filter for $address on $iface prio $prio is not a single ${kbps}kbit node; reinstalling once"
        scgkeg_ingress_del "$iface" "$prio" 2>/dev/null || true
        if ! install_device_up_filter "$iface" "$prio" "$address" "$kbps" "$burst"; then
            write_error "failed to reinstall upload filter for $address: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
            return 1
        fi
        if ! ingress_device_single "$iface" "$prio" "$address" "$kbps"; then
            write_error "verification failed: upload filter on $iface for $address is not a single ${kbps}kbit node at prio $prio"
            scgkeg_ingress_del_pref "$iface" "$prio" 2>/dev/null || \
                scgkeg_log "WARNING: could not delete the unverified upload filter for $address on $iface prio $prio; the next apply may be refused — delete it by hand: tc filter del dev $iface ingress pref $prio"
            return 1
        fi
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

    up_v6=$(apply_device_up_v6 "$iface" "$address" "$prio" "$kbps" 2>/dev/null || printf 'unknown')
    clear_error
    scgkeg_log "device upload policy applied: ip=$address rate=${kbps}kps iface=$iface prio=$prio ipv6=$up_v6"
    case "$up_v6" in
        full) printf 'Applied upload limit: %skbit/s for %s on %s (police prio %s; IPv6 upload fully limited)\n' "$kbps" "$address" "$iface" "$prio" ;;
        partial-ipv6)
            printf 'Applied upload limit: %skbit/s for %s on %s (police prio %s; IPv6 upload PARTIAL — some global IPv6 addresses are not covered, see status)\n' "$kbps" "$address" "$iface" "$prio"
            if scgkeg_strict_dual_stack; then
                note_partial_ipv6 "IPv6 upload for $address is partially limited: some global IPv6 addresses have no police filter (see status)"
            fi
            ;;
        unsupported) printf 'Applied upload limit: %skbit/s for %s on %s (police prio %s; IPv6 unsupported by this tc/kernel — IPv4 only)\n' "$kbps" "$address" "$iface" "$prio" ;;
        unknown) printf 'Applied upload limit: %skbit/s for %s on %s (police prio %s; IPv6 capability unknown — IPv4 only)\n' "$kbps" "$address" "$iface" "$prio" ;;
        none) printf 'Applied upload limit: %skbit/s for %s on %s (police prio %s; IPv4 only — no IPv6 address is recorded for this device, so its IPv6 upload is not limited)\n' "$kbps" "$address" "$iface" "$prio" ;;
        unidentified) printf 'Applied upload limit: %skbit/s for %s on %s (police prio %s; IPv4 only — this device could not be identified, so its IPv6 upload is not confirmed)\n' "$kbps" "$address" "$iface" "$prio" ;;
        *) printf 'Applied upload limit: %skbit/s for %s on %s (police prio %s; IPv6 upload not confirmed — see status)\n' "$kbps" "$address" "$iface" "$prio" ;;
    esac
    return 0
)

remove_device_up() (
    address="$1"
    scgkeg_valid_ipv4 "$address" || { write_error "per-device IPv4 address required: ${address:-<empty>}"; return 1; }
    [ -f "$DEVICE_UP_FILE" ] || return 0
    found=1
    removed_prio=""; removed_iface=""
    temp="${DEVICE_UP_FILE}.new.$$"
    : > "$temp" || return 1
    while IFS='|' read -r dip dkbps dprio dif dts; do
        [ -n "$dip" ] || continue
        if [ "$dip" = "$address" ]; then
            found=0
            removed_prio="$dprio"; removed_iface="$dif"
            if scgkeg_iface_exists "$dif"; then
                scgkeg_ingress_del "$dif" "$dprio" 2>/dev/null || true
            fi
            scgkeg_log "device upload policy removed: ip=$address prio=$dprio iface=$dif"
        else
            printf '%s|%s|%s|%s|%s\n' "$dip" "$dkbps" "$dprio" "$dif" "$dts" >> "$temp"
        fi
    done < "$DEVICE_UP_FILE"
    "$SCGKEG_MV" -f "$temp" "$DEVICE_UP_FILE" 2>/dev/null || return 1
    if [ -n "$removed_prio" ] && [ -n "$removed_iface" ]; then
        # The IPv6 siblings share the prio; remove them by address, then
        # drop their records.
        remove_device_v6_slot "$DEVICE_UP_V6_FILE" "$removed_prio" "$removed_iface" up || true
    fi
    return "$found"
)

device_minor_for() (
    address="$1"
    [ -f "$DEVICE_FILE" ] || return 1
    "$SCGKEG_AWK" -F'|' -v ip="$address" '$1 == ip { print $3; exit }' "$DEVICE_FILE" 2>/dev/null
)

device_alloc_minor() (
    used=""
    if [ -f "$DEVICE_FILE" ]; then
        used=$("$SCGKEG_AWK" -F'|' '{ print $3 }' "$DEVICE_FILE" 2>/dev/null | "$SCGKEG_TR" '\n' ' ')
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
)

apply_device() (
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
        # No global limit yet: build the htb tree with an unlimited ceiling, so
        # one device can be limited while everyone else runs at full speed.
        # apply_global keeps the foreign-qdisc refusal and the ownership record.
        if ! apply_global "$SCGKEG_UNLIMITED_KBPS" "$iface" >/dev/null 2>&1; then
            write_error "could not create the per-device htb tree on $iface: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
            return 1
        fi
    fi

    # The record stores the full class id ("1:100"); the minor is what follows
    # the colon. Without this a second limit on the same device built the class
    # id "1:1:100", which tc rejects.
    minor=$(device_minor_for "$address" 2>/dev/null || true)
    minor=${minor#*:}
    [ -n "$minor" ] || minor=$(device_alloc_minor) || { write_error "no free device class available"; return 1; }
    classid="1:$minor"

    # The class hangs off the total class, not off the root. The total
    # class holds the global rate plus every device rate, so a device
    # limit above the global rate still applies in full; the global cap
    # for everyone else lives on the default class (1:10).
    #
    # Raise the total before creating the class: a device class under a
    # too-small total is silently capped by HTB at the parent's ceil.
    # The new total counts the requested rate (replacing this device's
    # old rate when it has one); the record is still written later, so
    # the override below is what makes the new rate count. The global
    # part is read from the installed default class (1:10), not the
    # policy file: during a global apply the policy file still holds
    # the previous rate while the tree already carries the new one, so
    # the file would compute a stale total and re-applying the devices
    # would undo the new total. The policy file is only a fallback for
    # a tree without a readable default class.
    dev_global=$(scgkeg_class_ceil_kbit "$iface" "1:$SCGKEG_GLOBAL_CLASS" 2>/dev/null || true)
    scgkeg_valid_uint "$dev_global" || dev_global=$(scgkeg_get_config "$POLICY_FILE" LIMIT_KPS 2>/dev/null || true)
    scgkeg_valid_uint "$dev_global" || dev_global=0
    dev_total=$(scgkeg_total_ceiling_kbps "$iface" "$dev_global" "$address" "$kbps" 2>/dev/null || true)
    if ! apply_total_class "$iface" "$dev_total"; then
        write_error "could not raise the total ceiling on $iface for $address"
        return 1
    fi
    scgkeg_tc class replace dev "$iface" parent "1:$SCGKEG_TOTAL_CLASS" classid "$classid" \
        htb rate "${kbps}kbit" ceil "${kbps}kbit" quantum "$SCGKEG_HTB_QUANTUM_BYTES" 2>"$ERROR_FILE" || {
        write_error "failed to install device class $classid for $address: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
        return 1
    }
    # Delete-then-add for the filter, like the upload side: a `filter
    # replace` without a handle appends a new u32 node (four identical
    # nodes at pref 101 were found on-device). The class itself is
    # replaced in place by classid, so only the filter needs this.
    # Deleting a filter that is already gone is expected (EINVAL).
    scgkeg_tc filter del dev "$iface" parent "$SCGKEG_ROOT_HANDLE" prio "$minor" u32 2>/dev/null || true
    if ! scgkeg_tc filter add dev "$iface" parent "$SCGKEG_ROOT_HANDLE" protocol ip prio "$minor" u32 \
        match ip dst "$address"/32 flowid "$classid" 2>>"$ERROR_FILE"; then
        scgkeg_tc class del dev "$iface" classid "$classid" 2>/dev/null || true
        write_error "failed to install device filter for $address: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
        return 1
    fi
    if ! scgkeg_class_rate_ok "$iface" "$classid" "$kbps"; then
        write_error "verification failed: class $classid on $iface does not carry ${kbps}kbit"
        return 1
    fi
    if ! scgkeg_filter_has_ip "$iface" "$SCGKEG_ROOT_HANDLE" "$address" "$classid"; then
        write_error "verification failed: no filter on $iface sends $address to $classid"
        return 1
    fi
    if [ "$(scgkeg_egress_filter_count "$iface" "$minor" 2>/dev/null)" != "1" ]; then
        scgkeg_log "device filter for $address on $iface prio $minor is not a single node; reinstalling once"
        scgkeg_tc filter del dev "$iface" parent "$SCGKEG_ROOT_HANDLE" prio "$minor" u32 2>/dev/null || true
        scgkeg_tc filter add dev "$iface" parent "$SCGKEG_ROOT_HANDLE" protocol ip prio "$minor" u32 \
            match ip dst "$address"/32 flowid "$classid" 2>>"$ERROR_FILE" || {
            scgkeg_tc class del dev "$iface" classid "$classid" 2>/dev/null || true
            write_error "failed to reinstall device filter for $address: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
            return 1
        }
        if [ "$(scgkeg_egress_filter_count "$iface" "$minor" 2>/dev/null)" != "1" ]; then
            write_error "verification failed: $address does not have exactly one filter node at pref $minor on $iface"
            return 1
        fi
    fi

    # The leaf is best-effort: a kernel without fq_codel still shapes
    # through the class, so this runs after every verification and can
    # never fail the apply. A 1 kbit/s soft-block class gets a leaf like
    # any other: HTB still enforces the rate, the leaf only manages the
    # queue inside it.
    ensure_leaf_fq_codel "$iface" "$classid"

    temp="${DEVICE_FILE}.new.$$"
    if [ -f "$DEVICE_FILE" ]; then
        "$SCGKEG_AWK" -F'|' -v ip="$address" '$1 != ip' "$DEVICE_FILE" > "$temp" 2>/dev/null || : > "$temp"
    else
        : > "$temp"
    fi
    printf '%s|%s|%s|%s|%s\n' "$address" "$kbps" "$classid" "$iface" "$(scgkeg_now)" >> "$temp"
    "$SCGKEG_CHMOD" 0600 "$temp" 2>/dev/null || true
    "$SCGKEG_MV" -f "$temp" "$DEVICE_FILE" 2>/dev/null || return 1

    # IPv6 siblings for the same device: one filter per known global IPv6
    # address of its MAC, all pointing at the class above, so IPv4+IPv6
    # download share one cap. Runs after the IPv4 limit is installed and
    # verified, and never fails it.
    dev_v6=$(apply_device_v6 "$iface" "$address" "$minor" "$classid" "$kbps" 2>/dev/null || printf 'unknown')
    clear_error
    scgkeg_log "device QoS applied: ip=$address rate=${kbps}kps iface=$iface class=$classid ipv6=$dev_v6"
    case "$dev_v6" in
        full) printf 'Applied device limit: %skbit/s for %s on %s (IPv6: fully limited)\n' "$kbps" "$address" "$iface" ;;
        partial-ipv6)
            printf 'Applied device limit: %skbit/s for %s on %s (IPv6: PARTIAL — some global IPv6 addresses are not covered, see status)\n' "$kbps" "$address" "$iface"
            if scgkeg_strict_dual_stack; then
                note_partial_ipv6 "IPv6 download for $address is partially limited: some global IPv6 addresses have no filter (see status)"
            fi
            ;;
        unsupported) printf 'Applied device limit: %skbit/s for %s on %s (IPv6 unsupported by this tc/kernel — IPv4 only)\n' "$kbps" "$address" "$iface" ;;
        unknown) printf 'Applied device limit: %skbit/s for %s on %s (IPv6 capability unknown — IPv4 only)\n' "$kbps" "$address" "$iface" ;;
        *) printf 'Applied device limit: %skbit/s for %s on %s\n' "$kbps" "$address" "$iface" ;;
    esac
    return 0
)

reapply_devices() (
    iface="$1"
    [ -f "$DEVICE_FILE" ] || return 0
    while IFS='|' read -r dip dkbps dclass dif dts; do
        [ -n "$dip" ] || continue
        [ -n "$dclass" ] || continue
        scgkeg_tc class replace dev "$iface" parent "1:$SCGKEG_TOTAL_CLASS" classid "$dclass" \
            htb rate "${dkbps}kbit" ceil "${dkbps}kbit" quantum "$SCGKEG_HTB_QUANTUM_BYTES" 2>/dev/null || continue
        # Delete-then-add: a bare `filter replace` stacks a new node per
        # call, and this runs on every global apply.
        scgkeg_tc filter del dev "$iface" parent "$SCGKEG_ROOT_HANDLE" prio "${dclass#1:}" u32 2>/dev/null || true
        scgkeg_tc filter add dev "$iface" parent "$SCGKEG_ROOT_HANDLE" protocol ip \
            prio "${dclass#1:}" u32 match ip dst "$dip"/32 flowid "$dclass" 2>/dev/null || true
        # The IPv6 siblings point at the same class. Only when this
        # device has a global IPv6 address at all — otherwise not even
        # the capability probe runs, so a re-apply stays byte-identical
        # to the pre-IPv6 behaviour for IPv4-only devices.
        re_mac=$(bind_mac_for_ip "$dip" 2>/dev/null || true)
        if [ -n "$re_mac" ]; then
            re_addrs=$(scgkeg_ipv6_addrs_for_mac "$re_mac" 2>/dev/null || true)
            if [ -n "$re_addrs" ] && scgkeg_tc_ipv6 "$iface"; then
                re_installed=""
                for re_addr in $re_addrs; do
                    if install_device_v6_filter "$iface" "${dclass#1:}" "$re_addr" "$dclass" 2>/dev/null; then
                        re_installed="$re_installed $re_addr"
                    fi
                done
                write_device_v6_records "$DEVICE_V6_FILE" "$dclass" "$iface" "$re_mac" "$dkbps" "$(printf '%s' "$re_installed" | "$SCGKEG_SED" 's/^ //')" || true
            fi
        fi
        ensure_leaf_fq_codel "$iface" "$dclass"
    done < "$DEVICE_FILE"
    return 0
)

remove_device() (
    address="$1"
    scgkeg_valid_ipv4 "$address" || { write_error "per-device IPv4 address required: ${address:-<empty>}"; return 1; }
    [ -f "$DEVICE_FILE" ] || return 0
    found=1
    removed_class=""; removed_iface=""
    temp="${DEVICE_FILE}.new.$$"
    : > "$temp" || return 1
    while IFS='|' read -r dip dkbps dclass dif dts; do
        [ -n "$dip" ] || continue
        if [ "$dip" = "$address" ]; then
            found=0
            removed_class="$dclass"; removed_iface="$dif"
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
    if [ -n "$removed_class" ] && [ -n "$removed_iface" ]; then
        # The IPv6 siblings point at the same class; remove them by
        # address, then drop their records.
        remove_device_v6_slot "$DEVICE_V6_FILE" "$removed_class" "$removed_iface" down || true
    fi
    # The last device limit of a per-device-only tree: take the tree down too,
    # so nothing is left installed that no longer limits anything.
    if [ ! -s "$DEVICE_FILE" ] && \
        [ "$(scgkeg_get_config "$POLICY_FILE" MODE 2>/dev/null || true)" = "devices-only" ]; then
        clear_global >/dev/null 2>&1 || true
    elif [ -n "$removed_iface" ]; then
        # Shrink the total back: the removed device's rate no longer
        # counts. Best-effort — the record is already gone, so a
        # failure here is repaired by the next reconcile cycle.
        apply_total_class "$removed_iface" 2>/dev/null || true
    fi
    clear_limit_lost device "ip=$address "
    return "$found"
)

cleanup() (
    if [ -f "$DEVICE_FILE" ]; then
        while IFS='|' read -r dip dkbps dclass dif dts; do
            [ -n "$dif" ] || continue
            if scgkeg_iface_exists "$dif"; then
                scgkeg_tc filter del dev "$dif" parent "$SCGKEG_ROOT_HANDLE" prio "${dclass#1:}" u32 2>/dev/null || true
                scgkeg_tc class del dev "$dif" classid "$dclass" 2>/dev/null || true
                remove_device_v6_slot "$DEVICE_V6_FILE" "$dclass" "$dif" down || true
            fi
        done < "$DEVICE_FILE"
    fi
    "$SCGKEG_RM" -f "$DEVICE_FILE" "$DEVICE_V6_FILE" 2>/dev/null || true
    clear_global
    # Upload: Clear and Uninstall share remove_owned_upload_filters() as
    # the removal path. On a shared clsact hook the filters are removed
    # here, while DEVICE_UP_FILE still exists, and the upload state files
    # are dropped only after verification has passed; uninstall.sh keeps
    # the state and writes cleanup.pending when this fails, so a later
    # reinstall can retry. On a private ingress qdisc the whole qdisc
    # (filters included) is removed by clear_global_up().
    up_iface=$(scgkeg_get_config "$OWNER_UP_FILE" iface 2>/dev/null || true)
    if [ -n "$up_iface" ] && scgkeg_iface_exists "$up_iface" && ingress_present "$up_iface" && ingress_shared "$up_iface"; then
        if ! remove_owned_upload_filters "$up_iface"; then
            write_error "cleanup could not remove the module upload police filters from $up_iface; upload state kept"
            return 1
        fi
        "$SCGKEG_RM" -f "$OWNER_UP_FILE" "$POLICY_UP_FILE" "$DEVICE_UP_FILE" "$DEVICE_UP_V6_FILE" 2>/dev/null || true
    else
        clear_global_up
    fi
    "$SCGKEG_RM" -f "$DEVICE_FILE" "$ERROR_FILE" "$BIND_FILE" "$SCGKEG_DATA_DIR/timers.conf" "$SCGKEG_DATA_DIR/quotas.conf" "$SCGKEG_DATA_DIR/quotas.state" "$DEVICE_V6_FILE" "$DEVICE_UP_V6_FILE" "$EVENTS_FILE" 2>/dev/null || true
    return 0
)

# One device policy is live when its class carries the saved rate, its
# filter still sends that address to that class, and the total class is
# big enough to let the rate through: a device limit above a too-small
# total is silently capped by HTB at the parent's ceil, so the leaf rate
# alone cannot prove the policy is live.
device_state_ok() (
    ds_iface="$1"
    ds_address="$2"
    ds_class="$3"
    ds_kbps="$4"
    scgkeg_class_rate_ok "$ds_iface" "$ds_class" "$ds_kbps" || return 1
    ds_total_ceil=$(scgkeg_class_ceil_kbit "$ds_iface" "1:$SCGKEG_TOTAL_CLASS" 2>/dev/null || true)
    scgkeg_valid_uint "$ds_total_ceil" || return 1
    [ "$ds_total_ceil" -ge "$ds_kbps" ] 2>/dev/null || return 1
    scgkeg_filter_has_ip "$ds_iface" "$SCGKEG_ROOT_HANDLE" "$ds_address" "$ds_class"
)

# --- Device identity binding ------------------------------------------------
bind_mac_for_ip() (
    [ -f "$CLIENTS_FILE" ] || return 1
    mac=$("$SCGKEG_AWK" -F'|' -v ip="$1" '$1 == ip && $2 ~ /^[0-9A-Fa-f][0-9A-Fa-f](:[0-9A-Fa-f][0-9A-Fa-f])+$/ { print tolower($2); exit }' "$CLIENTS_FILE" 2>/dev/null)
    [ -n "$mac" ] || return 1
    printf '%s\n' "$mac"
)

# The IPv4 address a MAC uses now. A live neighbour state beats a stale one; a
# failed or incomplete entry is ignored.
bind_ip_for_mac() (
    [ -f "$CLIENTS_FILE" ] || return 1
    "$SCGKEG_AWK" -F'|' -v mac="$1" -v cur="${2:--}" '
        tolower($2) == mac && ($5 == "" || $5 == "ipv4") && $3 != "FAILED" && $3 != "INCOMPLETE" {
            r = ($3 == "REACHABLE") ? 4 : ($3 == "DELAY") ? 3 : ($3 == "PROBE") ? 2 : 1
            rank[$1] = r
            order[++n] = $1
        }
        END {
            # Keep the address the limit is on unless another one is strictly
            # fresher, so two live addresses never make the limit flap.
            best = 0; ip = ""
            if (cur != "-" && (cur in rank)) { best = rank[cur]; ip = cur }
            for (i = 1; i <= n; i++) if (rank[order[i]] > best) { best = rank[order[i]]; ip = order[i] }
            if (ip != "") print ip; else exit 1
        }' "$CLIENTS_FILE" 2>/dev/null
)

bind_write() (
    kind="$1"; mac="$2"; kbps="$3"; ip="$4"
    temp="${BIND_FILE}.new.$$"
    if [ -f "$BIND_FILE" ]; then
        "$SCGKEG_AWK" -F'|' -v k="$kind" -v m="$mac" -v ip="$ip" '!($1 == k && ($2 == m || ($4 == ip && ip != "-")))' "$BIND_FILE" > "$temp" 2>/dev/null || : > "$temp"
    else
        : > "$temp"
    fi
    printf '%s|%s|%s|%s\n' "$kind" "$mac" "$kbps" "$ip" >> "$temp"
    "$SCGKEG_CHMOD" 0600 "$temp" 2>/dev/null || true
    "$SCGKEG_MV" -f "$temp" "$BIND_FILE" 2>/dev/null
)

# Called after a limit is installed on an address: remember whose it is.
bind_set() (
    kind="$1"; ip="$2"; rate="$3"
    mac=$(bind_mac_for_ip "$ip" 2>/dev/null) || return 0
    kbps=$(scgkeg_rate_kbps "$rate" 2>/dev/null) || return 0
    bind_write "$kind" "$mac" "$kbps" "$ip"
)

bind_drop() (
    [ -f "$BIND_FILE" ] || return 0
    temp="${BIND_FILE}.new.$$"
    "$SCGKEG_AWK" -F'|' -v k="$1" -v ip="$2" '!($1 == k && $4 == ip)' "$BIND_FILE" > "$temp" 2>/dev/null || { "$SCGKEG_RM" -f "$temp" 2>/dev/null; return 1; }
    "$SCGKEG_MV" -f "$temp" "$BIND_FILE" 2>/dev/null
    [ -s "$BIND_FILE" ] || "$SCGKEG_RM" -f "$BIND_FILE" 2>/dev/null
    return 0
)

# A limit from before MAC binding whose address nobody uses any more (the
# hotspot picked a new subnet). When it is the only limit of its kind and
# exactly one IPv4 client is connected, that client is the owner.
bind_adopt_orphan() (
    kind="$1"; ip="$2"; kbps="$3"; file="$4"
    [ -f "$CLIENTS_FILE" ] || return 0
    "$SCGKEG_AWK" -F'|' -v ip="$ip" '$1 == ip { f = 1 } END { exit f ? 0 : 1 }' "$CLIENTS_FILE" 2>/dev/null && return 0
    [ "$("$SCGKEG_AWK" -F'|' 'NF >= 2 { n++ } END { print n + 0 }' "$file" 2>/dev/null)" = "1" ] || return 0
    macs=$("$SCGKEG_AWK" -F'|' '($5 == "" || $5 == "ipv4") && $3 != "FAILED" && $3 != "INCOMPLETE" && $2 ~ /^[0-9A-Fa-f][0-9A-Fa-f](:[0-9A-Fa-f][0-9A-Fa-f])+$/ { m[tolower($2)] = 1 } END { for (k in m) print k }' "$CLIENTS_FILE" 2>/dev/null)
    [ -n "$macs" ] || return 0
    [ "$(printf '%s\n' "$macs" | "$SCGKEG_AWK" 'END { print NR }')" = "1" ] || return 0
    if [ -f "$BIND_FILE" ] && "$SCGKEG_AWK" -F'|' -v k="$kind" -v m="$macs" '$1 == k && $2 == m { f = 1 } END { exit !f }' "$BIND_FILE" 2>/dev/null; then
        return 0
    fi
    bind_write "$kind" "$macs" "$kbps" "$ip"
    scgkeg_log "orphan device limit adopted: $ip (unused address) -> mac=$macs"
)

# Installed limits that predate the binding file get one the first time their
# device is visible.
bind_migrate() (
    for pair in "down:$DEVICE_FILE" "up:$DEVICE_UP_FILE"; do
        kind=${pair%%:*}; file=${pair#*:}
        [ -f "$file" ] || continue
        while IFS='|' read -r mip mkbps rest; do
            [ -n "$mip" ] || continue
            if [ -f "$BIND_FILE" ] && "$SCGKEG_AWK" -F'|' -v k="$kind" -v ip="$mip" '$1 == k && $4 == ip { f = 1 } END { exit !f }' "$BIND_FILE" 2>/dev/null; then
                continue
            fi
            bind_set "$kind" "$mip" "$mkbps" || true
            bind_adopt_orphan "$kind" "$mip" "$mkbps" "$file"
        done < "$file"
    done
    return 0
)

rebind_devices() (
    active="$1"
    bind_migrate
    [ -f "$BIND_FILE" ] || return 0
    [ -f "$CLIENTS_FILE" ] || return 0
    snapshot=$("$SCGKEG_CAT" "$BIND_FILE" 2>/dev/null)
    printf '%s\n' "$snapshot" | while IFS='|' read -r kind mac kbps applied; do
        [ -n "$mac" ] || continue
        cur=$(bind_ip_for_mac "$mac" "$applied" 2>/dev/null || true)
        if [ -z "$cur" ]; then
            # The device is away. If its old address now belongs to another
            # device, take the limit off that address instead of throttling a
            # stranger; the limit stays on record for when the device returns.
            [ "$applied" != "-" ] || continue
            owner=$("$SCGKEG_AWK" -F'|' -v ip="$applied" '$1 == ip { print tolower($2); exit }' "$CLIENTS_FILE" 2>/dev/null)
            if [ -n "$owner" ] && [ "$owner" != "$mac" ]; then
                if [ "$kind" = "down" ]; then remove_device "$applied" >/dev/null 2>&1 || true
                else remove_device_up "$applied" >/dev/null 2>&1 || true; fi
                bind_write "$kind" "$mac" "$kbps" "-"
                scgkeg_log "device limit parked: mac=$mac ($applied now belongs to another device)"
            fi
            continue
        fi
        [ "$cur" != "$applied" ] || continue
        if [ "$kind" = "down" ]; then
            apply_device "$cur" "$kbps" "$active" >/dev/null 2>&1 || { scgkeg_log "WARNING: could not move the limit of $mac to $cur"; continue; }
            [ "$applied" = "-" ] || remove_device "$applied" >/dev/null 2>&1 || true
            scgkeg_timer_rekey device "$applied" "$cur" || true
        else
            apply_device_up "$cur" "$kbps" "$active" >/dev/null 2>&1 || { scgkeg_log "WARNING: could not move the upload limit of $mac to $cur"; continue; }
            [ "$applied" = "-" ] || remove_device_up "$applied" >/dev/null 2>&1 || true
        fi
        bind_write "$kind" "$mac" "$kbps" "$cur"
        scgkeg_log "device limit followed its device: mac=$mac ${applied} -> $cur (${kind}, ${kbps}kbit)"
    done
    return 0
)

# Sync one device's IPv6 download filters with the snapshot: install the
# filters for addresses present in the snapshot and missing from the
# records, remove the filters for addresses that left the snapshot, and
# rewrite the records to match what is actually installed. Runs the
# capability probe only when the device has a global IPv6 address at all.
reconcile_device_v6_down() (
    iface="$1"; mac="$2"; classid="$3"; kbps="$4"
    # No class, no filters: the class is the thing the filters point at,
    # so a device whose class restore failed gets nothing installed for it
    # until the class is back.
    scgkeg_class_rate_ok "$iface" "$classid" "$kbps" 2>/dev/null || return 0
    want=$(scgkeg_ipv6_addrs_for_mac "$mac" 2>/dev/null || true)
    have=""
    if [ -f "$DEVICE_V6_FILE" ]; then
        have=$("$SCGKEG_AWK" -F'|' -v s="$classid" -v f="$iface" '$3 == s && $4 == f { print $1 }' "$DEVICE_V6_FILE" 2>/dev/null)
    fi
    [ -n "$want" ] || [ -n "$have" ] || return 0
    scgkeg_tc_ipv6 "$iface" || return 0
    minor=${classid#1:}
    final=""
    for r_addr in $want; do
        if printf '%s\n' "$have" | "$SCGKEG_GREP" -qxF "$r_addr"; then
            if scgkeg_filter_has_ip "$iface" "$SCGKEG_ROOT_HANDLE" "$r_addr" "$classid" ipv6 2>/dev/null; then
                final="$final $r_addr"
            elif install_device_v6_filter "$iface" "$minor" "$r_addr" "$classid" 2>/dev/null; then
                final="$final $r_addr"
                scgkeg_log "IPv6 download filter restored for $r_addr (mac=$mac, class $classid)"
            else
                scgkeg_log "WARNING: could not install IPv6 download filter for $r_addr (mac=$mac)"
            fi
        elif install_device_v6_filter "$iface" "$minor" "$r_addr" "$classid" 2>/dev/null; then
            final="$final $r_addr"
            scgkeg_log "IPv6 download filter installed for $r_addr (mac=$mac, class $classid)"
        else
            scgkeg_log "WARNING: could not install IPv6 download filter for $r_addr (mac=$mac)"
        fi
    done
    for r_addr in $have; do
        printf '%s\n' "$want" | "$SCGKEG_GREP" -qxF "$r_addr" && continue
        scgkeg_egress_v6_del "$iface" "$minor" "$r_addr" 2>/dev/null || true
        scgkeg_log "IPv6 download filter removed for $r_addr (mac=$mac, address left the snapshot)"
    done
    write_device_v6_records "$DEVICE_V6_FILE" "$classid" "$iface" "$mac" "$kbps" "$(printf '%s' "$final" | "$SCGKEG_SED" 's/^ //')" || true
    return 0
)

# Sync one device's IPv6 upload police filters with the snapshot. Same
# shape as the download side; the police nodes share the device's prio.
reconcile_device_v6_up() (
    iface="$1"; mac="$2"; prio="$3"; kbps="$4"
    want=$(scgkeg_ipv6_addrs_for_mac "$mac" 2>/dev/null || true)
    have=""
    if [ -f "$DEVICE_UP_V6_FILE" ]; then
        have=$("$SCGKEG_AWK" -F'|' -v s="$prio" -v f="$iface" '$3 == s && $4 == f { print $1 }' "$DEVICE_UP_V6_FILE" 2>/dev/null)
    fi
    [ -n "$want" ] || [ -n "$have" ] || return 0
    scgkeg_tc_ipv6 "$iface" || return 0
    burst=$(scgkeg_police_burst_bytes "$kbps")
    final=""
    for r_addr in $want; do
        if printf '%s\n' "$have" | "$SCGKEG_GREP" -qxF "$r_addr"; then
            if scgkeg_ingress_has_ip6 "$iface" "$prio" "$r_addr" 2>/dev/null; then
                final="$final $r_addr"
            elif install_device_up_filter6 "$iface" "$prio" "$r_addr" "$kbps" "$burst" 2>/dev/null && \
                ingress_device_single "$iface" "$prio" "$r_addr" "$kbps" ipv6 2>/dev/null; then
                final="$final $r_addr"
                scgkeg_log "IPv6 upload filter restored for $r_addr (mac=$mac, prio $prio)"
            else
                scgkeg_log "WARNING: could not install IPv6 upload filter for $r_addr (mac=$mac)"
            fi
        elif install_device_up_filter6 "$iface" "$prio" "$r_addr" "$kbps" "$burst" 2>/dev/null && \
            ingress_device_single "$iface" "$prio" "$r_addr" "$kbps" ipv6 2>/dev/null; then
            final="$final $r_addr"
            scgkeg_log "IPv6 upload filter installed for $r_addr (mac=$mac, prio $prio)"
        else
            scgkeg_ingress_v6_del "$iface" "$prio" "$r_addr" 2>/dev/null || true
            scgkeg_log "WARNING: could not install IPv6 upload filter for $r_addr (mac=$mac)"
        fi
    done
    for r_addr in $have; do
        printf '%s\n' "$want" | "$SCGKEG_GREP" -qxF "$r_addr" && continue
        scgkeg_ingress_v6_del "$iface" "$prio" "$r_addr" 2>/dev/null || true
        scgkeg_log "IPv6 upload filter removed for $r_addr (mac=$mac, address left the snapshot)"
    done
    write_device_v6_records "$DEVICE_UP_V6_FILE" "$prio" "$iface" "$mac" "$kbps" "$(printf '%s' "$final" | "$SCGKEG_SED" 's/^ //')" || true
    return 0
)

# Follow the IPv6 address SET of every limited device (D2/D3): a
# privacy-rotating client gains a new temporary address and loses the old
# one, and the module only learns about it from the neighbour snapshot.
# The window between a rotation and the next supervisor tick is a brief
# bypass of at most one tick plus neighbour-table detection lag, and it is
# a documented property of the feature, not a bug to fix by shortening
# the tick. Runs only when there is anything to follow — a global IPv6
# address in the snapshot on a MAC that has a policy, or an existing v6
# record file — so a reconcile on an IPv4-only setup costs no tc call at
# all, not even the capability probe.
reconcile_ipv6() (
    iface="$1"
    has_v6=0
    if [ -f "$DEVICE_V6_FILE" ] || [ -f "$DEVICE_UP_V6_FILE" ]; then
        has_v6=1
    elif [ -f "$CLIENTS_FILE" ] && [ -f "$BIND_FILE" ]; then
        has_v6=$("$SCGKEG_AWK" -F'|' -v bind="$BIND_FILE" '
            BEGIN { while ((getline line < bind) > 0) { split(line, f, "|"); macs[tolower(f[2])] = 1 } close(bind) }
            $5 == "ipv6" && $3 != "FAILED" && $3 != "INCOMPLETE" && tolower($1) ~ /^[23]/ && tolower($2) in macs { found = 1; print 1; exit }
            END { if (!found) print 0 }' "$CLIENTS_FILE" 2>/dev/null)
    fi
    [ "${has_v6:-0}" = "1" ] || return 0
    # Sweep orphans first: v6 records whose download class / upload prio
    # no longer exists — a rebind to a new IPv4 address allocates a new
    # class, so the old slot's v6 records would otherwise linger.
    if [ -f "$DEVICE_V6_FILE" ]; then
        tmp="$DEVICE_V6_FILE.sweep.$$"
        : > "$tmp" || return 0
        while IFS='|' read -r s_addr s_kbps s_slot s_iface s_mac s_ts; do
            [ -n "$s_addr" ] || continue
            if [ "$s_iface" = "$iface" ] && [ -f "$DEVICE_FILE" ] && \
                ! "$SCGKEG_AWK" -F'|' -v slot="$s_slot" -v ifc="$s_iface" '$3 == slot && $4 == ifc { found = 1 } END { exit !found }' "$DEVICE_FILE" 2>/dev/null; then
                scgkeg_egress_v6_del "$iface" "${s_slot#1:}" "$s_addr" 2>/dev/null || true
                scgkeg_log "removed orphaned IPv6 download filter for $s_addr (class $s_slot no longer exists)"
                continue
            fi
            printf '%s|%s|%s|%s|%s|%s\n' "$s_addr" "$s_kbps" "$s_slot" "$s_iface" "$s_mac" "$s_ts" >> "$tmp"
        done < "$DEVICE_V6_FILE"
        "$SCGKEG_MV" -f "$tmp" "$DEVICE_V6_FILE" 2>/dev/null || true
        [ -s "$DEVICE_V6_FILE" ] || "$SCGKEG_RM" -f "$DEVICE_V6_FILE" 2>/dev/null
    fi
    if [ -f "$DEVICE_UP_V6_FILE" ]; then
        tmp="$DEVICE_UP_V6_FILE.sweep.$$"
        : > "$tmp" || return 0
        while IFS='|' read -r s_addr s_kbps s_slot s_iface s_mac s_ts; do
            [ -n "$s_addr" ] || continue
            if [ "$s_iface" = "$iface" ] && [ -f "$DEVICE_UP_FILE" ] && \
                ! "$SCGKEG_AWK" -F'|' -v slot="$s_slot" -v ifc="$s_iface" '$3 == slot && $4 == ifc { found = 1 } END { exit !found }' "$DEVICE_UP_FILE" 2>/dev/null; then
                scgkeg_ingress_v6_del "$iface" "$s_slot" "$s_addr" 2>/dev/null || true
                scgkeg_log "removed orphaned IPv6 upload filter for $s_addr (prio $s_slot no longer exists)"
                continue
            fi
            printf '%s|%s|%s|%s|%s|%s\n' "$s_addr" "$s_kbps" "$s_slot" "$s_iface" "$s_mac" "$s_ts" >> "$tmp"
        done < "$DEVICE_UP_V6_FILE"
        "$SCGKEG_MV" -f "$tmp" "$DEVICE_UP_V6_FILE" 2>/dev/null || true
        [ -s "$DEVICE_UP_V6_FILE" ] || "$SCGKEG_RM" -f "$DEVICE_UP_V6_FILE" 2>/dev/null
    fi
    [ -f "$BIND_FILE" ] || return 0
    macs_file="$SCGKEG_RUN_DIR/reconcile-v6-macs.$$"
    "$SCGKEG_AWK" -F'|' '!seen[tolower($2)]++ { print tolower($2) }' "$BIND_FILE" > "$macs_file" 2>/dev/null || return 0
    while IFS= read -r f_mac; do
        [ -n "$f_mac" ] || continue
        f_down_ip=$("$SCGKEG_AWK" -F'|' -v m="$f_mac" 'tolower($2) == m && $1 == "down" { print $4; exit }' "$BIND_FILE" 2>/dev/null)
        f_down_kbps=$("$SCGKEG_AWK" -F'|' -v m="$f_mac" 'tolower($2) == m && $1 == "down" { print $3; exit }' "$BIND_FILE" 2>/dev/null)
        if [ -n "$f_down_ip" ] && [ "$f_down_ip" != "-" ] && [ -f "$DEVICE_FILE" ]; then
            f_class=$("$SCGKEG_AWK" -F'|' -v ip="$f_down_ip" '$1 == ip { print $3; exit }' "$DEVICE_FILE" 2>/dev/null)
            [ -n "$f_class" ] && reconcile_device_v6_down "$iface" "$f_mac" "$f_class" "$f_down_kbps" || true
        fi
        f_up_ip=$("$SCGKEG_AWK" -F'|' -v m="$f_mac" 'tolower($2) == m && $1 == "up" { print $4; exit }' "$BIND_FILE" 2>/dev/null)
        f_up_kbps=$("$SCGKEG_AWK" -F'|' -v m="$f_mac" 'tolower($2) == m && $1 == "up" { print $3; exit }' "$BIND_FILE" 2>/dev/null)
        if [ -n "$f_up_ip" ] && [ "$f_up_ip" != "-" ] && [ -f "$DEVICE_UP_FILE" ]; then
            f_prio=$("$SCGKEG_AWK" -F'|' -v ip="$f_up_ip" '$1 == ip { print $3; exit }' "$DEVICE_UP_FILE" 2>/dev/null)
            [ -n "$f_prio" ] && reconcile_device_v6_up "$iface" "$f_mac" "$f_prio" "$f_up_kbps" || true
        fi
    done < "$macs_file"
    "$SCGKEG_RM" -f "$macs_file" 2>/dev/null || true
    return 0
)

# --- "Limit lost" events (V2-K) -------------------------------------------
# Reconcile repairs a limit the kernel no longer has; the repair used to be
# visible only as a line in service.log. The loss is now also recorded as a
# structured event in data/qos.events so the user can see it, in status()
# and in the diagnostic bundle:
#   timestamp|scope|reason|detail|state
# scope is global, device, upload or upload-ipv6; reason is root-missing,
# root-changed, rate-mismatch, device-policy-lost, upload-policy-lost,
# upload-ipv6-lost or repair-failed;
# state is lost until the limit is verified back in place, then restored.
# The file is bounded to the last SCGKEG_EVENTS_MAX events (default 20),
# pruned like analytics. A loss that is still unresolved is recorded once,
# not once per supervisor tick: recording skips an event identical to one
# already open. The timestamp is wall-clock local time, like service.log.
events_prune() (
    [ -f "$EVENTS_FILE" ] || return 0
    count=$("$SCGKEG_WC" -l < "$EVENTS_FILE" 2>/dev/null | "$SCGKEG_TR" -d ' ' || true)
    case "$count" in ''|*[!0-9]*) return 0 ;; esac
    [ "$count" -gt "$SCGKEG_EVENTS_MAX" ] || return 0
    temp="${EVENTS_FILE}.new.$$"
    "$SCGKEG_TAIL" -n "$SCGKEG_EVENTS_MAX" "$EVENTS_FILE" > "$temp" 2>/dev/null || { "$SCGKEG_RM" -f "$temp" 2>/dev/null; return 0; }
    "$SCGKEG_CHMOD" 0600 "$temp" 2>/dev/null || true
    "$SCGKEG_MV" -f "$temp" "$EVENTS_FILE" 2>/dev/null || true
    return 0
)

# Record a loss, unless the same loss is already open. Scope, reason and
# detail come from fixed internal strings plus validated values (interface
# name, IPv4 address, numeric rate), so no field ever contains '|' or a
# newline. Never fails the caller: a lost event is a report, not a reason
# to fail the repair that found it.
record_limit_lost() (
    scope="$1"; reason="$2"; detail="$3"
    case "$scope" in global|device|upload|upload-ipv6) ;; *) return 0 ;; esac
    case "$reason" in root-missing|root-changed|rate-mismatch|device-policy-lost|upload-policy-lost|upload-ipv6-lost|repair-failed) ;; *) return 0 ;; esac
    [ -n "$detail" ] || return 0
    case "$detail" in *'|'*) return 0 ;; esac
    if [ -f "$EVENTS_FILE" ] && "$SCGKEG_AWK" -F'|' -v s="$scope" -v r="$reason" -v d="$detail" \
        '$2 == s && $3 == r && $4 == d && $5 == "lost" { found = 1 } END { exit !found }' "$EVENTS_FILE" 2>/dev/null; then
        return 0
    fi
    stamp=$("$SCGKEG_DATE" -u '+%Y-%m-%d %H:%M:%S' 2>/dev/null || true)
    [ -n "$stamp" ] || stamp="unknown"
    printf '%s|%s|%s|%s|lost\n' "$stamp" "$scope" "$reason" "$detail" >> "$EVENTS_FILE" 2>/dev/null || return 0
    "$SCGKEG_CHMOD" 0600 "$EVENTS_FILE" 2>/dev/null || true
    events_prune
    scgkeg_log "limit lost: scope=$scope reason=$reason $detail"
    return 0
)

# Mark every still-open event for SCOPE as restored. MATCH, when given, is
# a detail prefix (e.g. "ip=192.168.43.5 ") so one device's healthy check
# does not clear another device's open event. A no-op when no open event
# matches, so a quiet tick costs one read and no flash write.
clear_limit_lost() (
    scope="$1"; match="${2:-}"
    [ -f "$EVENTS_FILE" ] || return 0
    "$SCGKEG_AWK" -F'|' -v s="$scope" -v m="$match" \
        '$2 == s && $5 == "lost" && (m == "" || index($4, m) == 1) { found = 1 } END { exit !found }' \
        "$EVENTS_FILE" 2>/dev/null || return 0
    temp="${EVENTS_FILE}.new.$$"
    "$SCGKEG_AWK" -F'|' -v s="$scope" -v m="$match" 'BEGIN { OFS = "|" }
        $2 == s && $5 == "lost" && (m == "" || index($4, m) == 1) { $5 = "restored" }
        { print }' "$EVENTS_FILE" > "$temp" 2>/dev/null || { "$SCGKEG_RM" -f "$temp" 2>/dev/null; return 0; }
    "$SCGKEG_CHMOD" 0600 "$temp" 2>/dev/null || true
    "$SCGKEG_MV" -f "$temp" "$EVENTS_FILE" 2>/dev/null || true
    return 0
)

# The most recent event, for status(): "timestamp scope reason detail (state)".
latest_limit_event() (
    [ -f "$EVENTS_FILE" ] && [ -s "$EVENTS_FILE" ] || return 1
    line=$("$SCGKEG_TAIL" -n 1 "$EVENTS_FILE" 2>/dev/null || true)
    [ -n "$line" ] || return 1
    ev_ts=${line%%|*}; ev_rest=${line#*|}
    ev_scope=${ev_rest%%|*}; ev_rest=${ev_rest#*|}
    ev_reason=${ev_rest%%|*}; ev_rest=${ev_rest#*|}
    ev_detail=${ev_rest%%|*}; ev_state=${ev_rest#*|}
    printf '%s %s %s %s (%s)\n' "$ev_ts" "$ev_scope" "$ev_reason" "$ev_detail" "$ev_state"
)

reconcile() (
    active=$(iface_from_state 2>/dev/null || true)
    [ -n "$active" ] || return 0

    # Download (egress) policy first: upload filters sit on the same interface.
    if [ -f "$POLICY_FILE" ]; then
        rate=$(scgkeg_get_config "$POLICY_FILE" LIMIT_KPS 2>/dev/null || true)
        saved_iface=$(scgkeg_get_config "$POLICY_FILE" IFACE 2>/dev/null || true)
        if [ -n "$rate" ]; then
            if [ "$active" = "$saved_iface" ] && global_state_ok "$active" "$rate"; then
                :    # already correct: no tc churn, no flash writes
                clear_limit_lost global
            else
                before=$(scgkeg_root_qdisc_kind "$active" 2>/dev/null || true)
                if apply_global "$rate" "$active" >/dev/null 2>&1; then
                    after=$(scgkeg_root_qdisc_kind "$active" 2>/dev/null || true)
                    if [ -z "$before" ]; then
                        reason="root-missing"
                    elif [ "$before" != "$after" ]; then
                        reason="root-changed"
                    else
                        reason="rate-mismatch"
                    fi
                    record_limit_lost global "$reason" "iface=$active rate=${rate}kps"
                    [ "$before" = "$after" ] || \
                        scgkeg_log "qos repaired: iface=$active root ${before:-none} -> $after rate=${rate}kps"
                else
                    record_limit_lost global repair-failed "iface=$active rate=${rate}kps"
                    scgkeg_log "WARNING: qos repair failed on $active: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
                fi
            fi
        fi
    fi

    # A missing leaf is restored without rebuilding the tree: the classes
    # and filters are fine, only the AQM is gone. Best-effort, like the
    # install: a kernel without fq_codel simply stays leaf-less, and the
    # read-back inside ensure_leaf_fq_codel means a matching tree costs
    # no tc write at all.
    if [ "$(scgkeg_root_qdisc_kind "$active" 2>/dev/null || true)" = "htb" ] && is_owned_root "$active"; then
        ensure_leaf_fq_codel "$active" "1:$SCGKEG_GLOBAL_CLASS"
    fi

    # Move device limits whose device changed address before they are verified.
    rebind_devices "$active"

    # The total follows the device records: a drifted or foreign-reset
    # total is repaired every cycle, before the device checks run — a
    # device limit above a too-small total would otherwise fail its
    # ceiling check and log a spurious repair-failure. Idempotent: a
    # correct total costs no tc write.
    if [ "$(scgkeg_root_qdisc_kind "$active" 2>/dev/null || true)" = "htb" ] && is_owned_root "$active"; then
        apply_total_class "$active" >/dev/null 2>&1 || \
            scgkeg_log "WARNING: total class repair failed on $active: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
    fi

    # Per-device policies are checked every cycle, not only after a fresh
    # global apply: a driver reset or another tool can drop one class while the
    # global class survives, and the old reconcile called that success.
    if [ -f "$DEVICE_FILE" ] && \
        [ "$(scgkeg_root_qdisc_kind "$active" 2>/dev/null || true)" = "htb" ] && \
        is_owned_root "$active"; then
        while IFS='|' read -r dip dkbps dclass dif dts; do
            [ -n "$dip" ] || continue
            [ -n "$dclass" ] || continue
            [ "$dif" = "$active" ] || continue
            if device_state_ok "$active" "$dip" "$dclass" "$dkbps"; then
            ensure_leaf_fq_codel "$active" "$dclass"
                clear_limit_lost device "ip=$dip "
                continue
            fi
            if ! scgkeg_tc class replace dev "$active" parent "1:$SCGKEG_TOTAL_CLASS" classid "$dclass" \
                htb rate "${dkbps}kbit" ceil "${dkbps}kbit" quantum "$SCGKEG_HTB_QUANTUM_BYTES" 2>/dev/null; then
                record_limit_lost device repair-failed "ip=$dip class=$dclass rate=${dkbps}kps"
                continue
            fi
            ensure_leaf_fq_codel "$active" "$dclass"
            # Delete-then-add: a bare `filter replace` stacks a new node
            # per repair cycle instead of replacing the lost one.
            scgkeg_tc filter del dev "$active" parent "$SCGKEG_ROOT_HANDLE" prio "${dclass#1:}" u32 2>/dev/null || true
            scgkeg_tc filter add dev "$active" parent "$SCGKEG_ROOT_HANDLE" protocol ip \
                prio "${dclass#1:}" u32 match ip dst "$dip"/32 flowid "$dclass" 2>/dev/null || true
            ensure_leaf_fq_codel "$active" "$dclass"
            if device_state_ok "$active" "$dip" "$dclass" "$dkbps"; then
                record_limit_lost device device-policy-lost "ip=$dip class=$dclass rate=${dkbps}kps"
                scgkeg_log "device policy restored: ip=$dip class=$dclass rate=${dkbps}kps iface=$active"
            else
                record_limit_lost device repair-failed "ip=$dip class=$dclass rate=${dkbps}kps"
            fi
        done < "$DEVICE_FILE"
    fi

    # IPv6 address-set following: a rotating privacy address is picked up
    # (and a stale one dropped) at most one supervisor tick after the
    # neighbour table sees it.
    reconcile_ipv6 "$active"

    # Upload (ingress) policy: independent of the download limit, because a
    # user may only want to cap what connected devices send.
    up_rate=$(scgkeg_get_config "$POLICY_UP_FILE" LIMIT_KPS 2>/dev/null || true)
    up_iface=$(scgkeg_get_config "$POLICY_UP_FILE" IFACE 2>/dev/null || true)
    if [ -n "$up_rate" ] && [ "$up_iface" = "$active" ]; then
        # A matching IPv4 catch-all means the policy is installed: the IPv6
        # half is reconcile_up_ipv6's job (it retries once per boot), so a
        # missing v6 node must not send this down the full re-apply path —
        # that churned the IPv4 node every tick and made the retry
        # unreachable (review 3.3).
        if ingress_global_matches "$active" "$up_rate"; then
            clear_limit_lost upload
            reconcile_up_ipv6 "$active" "$up_rate"
        elif apply_global_up "$up_rate" "$active" >/dev/null 2>&1; then
            record_limit_lost upload upload-policy-lost "iface=$active rate=${up_rate}kps"
            # "restored" is a claim about the whole recorded policy, and the
            # v4 catch-all alone cannot support it: on a kernel that rejects
            # IPv6 filters the re-apply leaves IPv6 upload open while the v4
            # node reads fine. Gate the claim on the same two facts the
            # rollback's live-check uses — what the policy now records, and
            # whether the kernel holds the v6 node (M29).
            up_v6_after=$(scgkeg_get_config "$POLICY_UP_FILE" IPV6 2>/dev/null || true)
            if [ "$up_v6_after" = "full" ] && ingress_global_matches "$active" "$up_rate" ipv6; then
                scgkeg_log "upload limit restored: iface=$active rate=${up_rate}kps"
            else
                scgkeg_log "upload limit restored for IPv4 only: iface=$active rate=${up_rate}kps ipv6=${up_v6_after:-unknown} — IPv6 upload is not limited"
            fi
        else
            record_limit_lost upload repair-failed "iface=$active rate=${up_rate}kps"
            scgkeg_log "WARNING: upload limit repair failed on $active: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
        fi
    fi

    # Per-device upload filters are repaired the same way as the download
    # classes above: a driver reset or another tool can drop one filter
    # while the global police survives, and the old reconcile never
    # re-checked them — a quota upload action (or any per-device upload
    # limit) would silently vanish. Only the recorded filters for this
    # interface are touched, and only when the single-node read-back
    # disagrees with the record. Resolve tc here: every tc call above
    # runs in a child subshell, so the parent reconcile process has not
    # resolved SCGKEG_TC_HTB yet.
    scgkeg_tc_resolve >/dev/null 2>&1 || true
    if [ -f "$DEVICE_UP_FILE" ] && [ "$SCGKEG_TC_HTB" = "1" ]; then
        while IFS='|' read -r dip dkbps dprio dif dts; do
            [ -n "$dip" ] || continue
            [ -n "$dprio" ] || continue
            [ "$dif" = "$active" ] || continue
            device_up_matches "$active" "$dprio" "$dip" "$dkbps" && continue
            ingress_present "$active" || ingress_ensure_qdisc "$active" >/dev/null 2>&1 || continue
            burst=$(scgkeg_police_burst_bytes "$dkbps")
            # Never a pref-scoped delete here. Whether a pref-scoped
            # `filter del` takes both protocols is unestablished on real
            # kernels (Q3), and this device shares its pref with its IPv6
            # siblings: on a kernel where it does, every repair cycle emptied
            # the pref (the cap blinked) and re-installed IPv4 only, so the
            # v6 siblings never came back. Delete this device's IPv4 node by
            # protocol and match, and only when that node is actually wrong.
            if ! ingress_device_single "$active" "$dprio" "$dip" "$dkbps"; then
                scgkeg_ingress_v4_del "$active" "$dprio" "$dip" 2>/dev/null || true
                install_device_up_filter "$active" "$dprio" "$dip" "$dkbps" "$burst" 2>/dev/null || continue
            fi
            # Repair the v6 siblings in the same pass: the reason this row was
            # repaired is often exactly a missing v6 node, and leaving it out
            # made the next tick repair the row again forever.
            up_v6_state=$(apply_device_up_v6 "$active" "$dip" "$dprio" "$dkbps" 2>/dev/null || printf 'unknown')
            if ! ingress_device_single "$active" "$dprio" "$dip" "$dkbps"; then
                scgkeg_log "WARNING: device upload policy for $dip could not be restored on $active"
            elif [ "$up_v6_state" = "full" ] || [ "$up_v6_state" = "none" ] || [ -z "$up_v6_state" ]; then
                scgkeg_log "device upload policy restored: ip=$dip prio=$dprio rate=${dkbps}kps iface=$active ipv6=$up_v6_state"
            else
                scgkeg_log "device upload policy restored on IPv4 only: ip=$dip prio=$dprio rate=${dkbps}kps iface=$active ipv6=$up_v6_state"
            fi
        done < "$DEVICE_UP_FILE"
    fi
    # The IPA offload path is switched on when the hotspot starts, before
    # any limit is applied — so a restart can leave the setting lost while
    # limits still exist. Re-assert the guard every cycle: ensure() is
    # silent while the setting is already 1, and only logs when it has to
    # set, restore or report a failure.
    offload_guard
    return 0
)

status() (
    iface=$(scgkeg_get_config "$POLICY_FILE" IFACE 2>/dev/null || true)
    active=$(iface_from_state 2>/dev/null || true)
    printf 'Interface: %s\n' "${iface:-<none>}"
    printf 'Active interface: %s\n' "${active:-<none>}"
    saved_mode=$(scgkeg_get_config "$POLICY_FILE" MODE 2>/dev/null || printf '<none>')
    saved_rate=$(scgkeg_get_config "$POLICY_FILE" LIMIT_KPS 2>/dev/null || printf '<none>')
    if [ "$saved_mode" = "devices-only" ]; then
        printf 'Saved policy: none (per-device limits only)\n'
    else
        printf 'Saved policy: %s\n' "$saved_rate"
    fi
    printf 'Saved mode: %s\n' "$saved_mode"
    # Mode is what the kernel is doing, not what was once written down.
    live_mode="none"
    if [ -n "$active" ] && scgkeg_iface_exists "$active" && scgkeg_tc_ready; then
        live_kind=$(scgkeg_root_qdisc_kind "$active" 2>/dev/null || true)
        if [ "$saved_mode" = "<none>" ]; then
            live_mode="none"
        elif is_owned_root "$active" && global_state_ok "$active" "${saved_rate:-0}"; then
            live_mode="$saved_mode"
        else
            live_mode="not applied (root: ${live_kind:-none})"
        fi
    fi
    printf 'Mode: %s\n' "$live_mode"
    if scgkeg_service_pid >/dev/null 2>&1; then
        svc_age=$(scgkeg_service_heartbeat_age 2>/dev/null || true)
        if [ -n "$svc_age" ]; then
            svc_threshold=$(scgkeg_service_stale_threshold 2>/dev/null || true)
            [ -n "$svc_threshold" ] || svc_threshold=180
            if [ "$svc_age" -le "$svc_threshold" ] 2>/dev/null; then
                printf 'Supervisor: running (heartbeat %ss ago)\n' "$svc_age"
            else
                printf 'Supervisor: stale (heartbeat %ss ago)\n' "$svc_age"
            fi
        else
            printf 'Supervisor: running (heartbeat unknown)\n'
        fi
    else
        printf 'Supervisor: not running\n'
    fi
    
    if [ -n "$active" ] && scgkeg_iface_exists "$active" && scgkeg_tc_ready; then
        printf 'Root qdisc: %s\n' "$(scgkeg_root_qdisc_kind "$active" 2>/dev/null || printf unknown)"
        if is_owned_root "$active"; then printf 'Owned: yes\n'; else printf 'Owned: no\n'; fi
        printf 'Owner record: %s/%s\n' \
            "$(scgkeg_get_config "$OWNER_FILE" iface 2>/dev/null || printf '<none>')" \
            "$(scgkeg_get_config "$OWNER_FILE" kind 2>/dev/null || printf '<none>')"
        if ! global_state_ok "$active" "$(scgkeg_get_config "$POLICY_FILE" LIMIT_KPS 2>/dev/null || printf 0)"; then
            printf 'Live state: differs from the saved policy (the next cycle repairs it)\n'
        else
            printf 'Live state: matches the saved policy\n'
        fi
        printf 'Verified state:\n'
        scgkeg_tc qdisc show dev "$active" 2>/dev/null | "$SCGKEG_SED" -n '1,6p'
        scgkeg_tc class show dev "$active" 2>/dev/null | "$SCGKEG_SED" -n '1,20p'
        printf 'Filters:\n'
        scgkeg_tc filter show dev "$active" parent "$SCGKEG_ROOT_HANDLE" 2>/dev/null | "$SCGKEG_SED" -n '1,20p'
        edups=""
        if [ "$live_kind" = "htb" ]; then
            leaf_count=$(scgkeg_fq_codel_leaf_count "$active" 2>/dev/null || true)
            if [ "$(fq_codel_recorded 2>/dev/null || true)" = "0" ] || \
                [ "${SCGKEG_FQ_CODEL_OVERRIDE:-}" = "0" ]; then
                printf 'Leaf qdiscs: none (fq_codel is not supported by this kernel; classes work without one)\n'
            elif [ "${leaf_count:-0}" -gt 0 ]; then
                printf 'Leaf qdiscs: %s fq_codel leaf(s) under HTB classes\n' "$leaf_count"
            else
                printf 'Leaf qdiscs: none installed yet\n'
            fi
        fi
        # shellcheck disable=SC2086
        for dup_proto in ip ipv6; do
            edups=$(scgkeg_egress_duplicates "$active" "$dup_proto" 2>/dev/null || true)
            for line in $edups; do
                prio=${line%%|*}; rest=${line#*|}
                count=${rest%%|*}; rest=${rest#*|}
                effective=${rest%%|*}; rest=${rest#*|}
                recorded=${rest%%|*}; rest=${rest#*|}
                ip=${rest%%|*}; rest=${rest#*|}
                classid=${rest%%|*}
                printf 'Device duplicates: WARNING — %s filter nodes at pref %s for %s (class %s, %s kbit/s)\n' "$count" "$prio" "$ip" "$classid" "${recorded:-unknown}"
            done
        done
    else
        printf 'Verified state: unavailable\n'
    fi
    # The upload limit is shown with its probe verdict (U2): a bypassed
    # limit is never presented as if it worked. The WebUI reads this
    # exact line (ui.js statusField "Upload limit").
    scgkeg_upload_limit_line "$active"
    if [ -n "$active" ] && scgkeg_iface_exists "$active" && scgkeg_tc_ready; then
        if ingress_present "$active"; then
            printf 'Ingress qdisc: present on %s\n' "$active"
            scgkeg_set_ingress_parent "$active"
            # shellcheck disable=SC2086
            scgkeg_tc filter show dev "$active" $SCGKEG_INGRESS_PARENT 2>/dev/null | "$SCGKEG_SED" -n '1,12p'
            # A pref with more than one police node enforces the OLDEST
            # node while the status reports the newest rate: say so with
            # the count and the effective rate instead of showing the
            # listing and letting the reader guess.
            # shellcheck disable=SC2086
            for dup_proto in ip ipv6; do
                dups=$(scgkeg_ingress_duplicates "$active" "$dup_proto" 2>/dev/null || true)
                for line in $dups; do
                    prio=${line%%|*}; rest=${line#*|}
                    count=${rest%%|*}; rest=${rest#*|}
                    effective=${rest%%|*}; rest=${rest#*|}
                    recorded=${rest%%|*}; rest=${rest#*|}
                    ip=${rest%%|*}
                    if [ -n "$ip" ]; then
                        printf 'Upload duplicates: WARNING — %s police nodes at pref %s for %s; effective %s kbit/s (recorded %s kbit/s)\n' "$count" "$prio" "$ip" "${effective:-unknown}" "${recorded:-unknown}"
                    else
                        printf 'Upload duplicates: WARNING — %s police nodes at pref %s; effective %s kbit/s (recorded %s kbit/s)\n' "$count" "$prio" "${effective:-unknown}" "${recorded:-unknown}"
                    fi
                done
            done
            # Orphan (3.5): a node at the global prio with no owner record,
            # or an htb root with no owner record, blocks the next apply;
            # say so plainly instead of leaving the listing to speak.
            # shellcheck disable=SC2086
            for orphan_proto in ip ipv6; do
                orphan_count=$(scgkeg_ingress_police_count "$active" "$SCGKEG_INGRESS_GLOBAL_PRIO" "$orphan_proto" 2>/dev/null || echo 0)
                if [ -n "$orphan_count" ] && [ "$orphan_count" != "0" ]; then
                    orphan_owner=$(scgkeg_get_config "$OWNER_UP_FILE" iface 2>/dev/null || true)
                    if [ "$orphan_owner" != "$active" ]; then
                        printf 'Upload orphan: WARNING — police filter at pref %s (%s) on %s has no owner record (orphaned by a failed apply); delete it by hand: tc filter del dev %s ingress pref %s\n' "$SCGKEG_INGRESS_GLOBAL_PRIO" "$orphan_proto" "$active" "$active" "$SCGKEG_INGRESS_GLOBAL_PRIO"
                    fi
                fi
            done
            orphan_kind=$(scgkeg_root_qdisc_kind "$active" 2>/dev/null || true)
            orphan_handle=$(scgkeg_root_handle "$active" 2>/dev/null || true)
            if [ "$orphan_kind" = "htb" ] && [ "$orphan_handle" = "$SCGKEG_ROOT_HANDLE" ]; then
                orphan_owner=$(scgkeg_get_config "$OWNER_FILE" iface 2>/dev/null || true)
                if [ "$orphan_owner" != "$active" ]; then
                    printf 'Download orphan: WARNING — htb root on %s has no owner record (orphaned by a failed apply); delete it by hand: tc qdisc del dev %s root\n' "$active" "$active"
                fi
            fi
        else
            printf 'Ingress qdisc: none\n'
        fi
    fi
    if [ -f "$DEVICE_FILE" ]; then
        device_count=$("$SCGKEG_WC" -l < "$DEVICE_FILE" 2>/dev/null | "$SCGKEG_TR" -d ' ')
    else
        device_count=0
    fi
    printf 'Device policies: %s\n' "${device_count:-0}"
    if [ -f "$DEVICE_UP_FILE" ]; then
        upload_count=$("$SCGKEG_WC" -l < "$DEVICE_UP_FILE" 2>/dev/null | "$SCGKEG_TR" -d ' ')
    else
        upload_count=0
    fi
    printf 'Device upload policies: %s\n' "${upload_count:-0}"
    # Per-device download limits: the recorded rate is what the user
    # asked for; the effective rate is what HTB actually allows (the
    # recorded rate capped by the total class). A device above the
    # global used to report success while capped at the global — the
    # WARNING below names that state instead of hiding it. The WebUI
    # QoS-state card shows this status text verbatim, so the effective
    # rate is visible there with no WebUI change.
    if [ -f "$DEVICE_FILE" ] && [ -n "$active" ] && scgkeg_iface_exists "$active" && scgkeg_tc_ready; then
        while IFS='|' read -r _st_ip _st_kbps _st_class _st_if _st_ts; do
            [ -n "$_st_ip" ] || continue
            [ "$_st_if" = "$active" ] || continue
            _st_eff=$(scgkeg_effective_device_rate_kbit "$active" "$_st_kbps" 2>/dev/null || true)
            scgkeg_valid_uint "$_st_eff" || _st_eff="$_st_kbps"
            if [ "$_st_eff" -lt "$_st_kbps" ] 2>/dev/null; then
                printf 'Device %s (%s): WARNING — effective %s kbit/s (recorded %s kbit/s); the total class caps it — re-apply the limit\n' "$_st_ip" "$_st_class" "$_st_eff" "$_st_kbps"
            else
                printf 'Device %s (%s): %s kbit/s (effective %s kbit/s)\n' "$_st_ip" "$_st_class" "$_st_kbps" "$_st_eff"
            fi
        done < "$DEVICE_FILE"
    fi
    # IPv6 coverage, per device with a policy. A device is "fully limited"
    # only when every protocol it uses is shaped; anything else is reported
    # as partial, never as fully limited (Strict mode makes that the rule
    # for the doctor too). Coverage is computed live from the snapshot and
    # the kernel read-back, never from a stored claim.
    if [ -n "$active" ] && scgkeg_iface_exists "$active" && [ -f "$BIND_FILE" ]; then
        strict_note=""
        scgkeg_strict_dual_stack && strict_note=" (Strict: not fully limited)"
        # The worst verdict is taken across every device: resetting it inside
        # the loop let a device with no IPv6 address (cov_state full) wipe what
        # an earlier device reported, so the summary could say "every known
        # global IPv6 address belongs to a limited device" under a line that
        # said unsupported.
        cov_worst=""
        for cov_mac in $("$SCGKEG_AWK" -F'|' '!seen[tolower($2)]++ { print tolower($2) }' "$BIND_FILE" 2>/dev/null); do
            cov_ip=$("$SCGKEG_AWK" -F'|' -v m="$cov_mac" 'tolower($2) == m && $1 == "down" { print $4; exit } tolower($2) == m { print $4; exit }' "$BIND_FILE" 2>/dev/null)
            cov_line=$(scgkeg_ipv6_coverage "$active" "$cov_mac" 2>/dev/null || printf 'unknown|')
            cov_state=${cov_line%%|*}; cov_addrs=${cov_line#*|}
            case "$cov_state" in
                full) printf 'IPv6 coverage %s (%s): full — IPv4 and every known global IPv6 address shaped\n' "$cov_ip" "$cov_mac" ;;
                partial-ipv6) cov_worst="partial-ipv6"; printf 'IPv6 coverage %s (%s): PARTIAL — unshaped IPv6: %s%s\n' "$cov_ip" "$cov_mac" "$cov_addrs" "$strict_note" ;;
                unsupported) [ "$cov_worst" = "partial-ipv6" ] || cov_worst="unsupported"; printf 'IPv6 coverage %s (%s): unsupported — this tc/kernel rejects match ip6 filters (ipv6-unsupported); IPv4 limits still apply\n' "$cov_ip" "$cov_mac" ;;
                unknown) [ -n "$cov_worst" ] || cov_worst="unknown"; printf 'IPv6 coverage %s (%s): unknown — IPv6 capability not probed\n' "$cov_ip" "$cov_mac" ;;
            esac
        done
    fi
    # Clients with no policy at all keep the global warning: their IPv6
    # traffic is unshaped, and nothing may pretend otherwise.
    v6=$(scgkeg_ipv6_unshaped 2>/dev/null || true)
    v6_nopolicy="$v6"
    if [ -n "$v6" ] && [ -f "$BIND_FILE" ]; then
        v6_nopolicy=$(printf '%s\n' "$v6" | "$SCGKEG_AWK" -F'|' -v bind="$BIND_FILE" '
            BEGIN { while ((getline line < bind) > 0) { split(line, f, "|"); macs[tolower(f[2])] = 1 } close(bind) }
            !(tolower($1) in macs) { print }' 2>/dev/null || true)
    fi
    if [ -n "$v6_nopolicy" ]; then
        printf 'IPv6: WARNING — %s client(s) with a global IPv6 address; IPv6 traffic is not shaped (IPv4 limits only)\n' "$(printf '%s\n' "$v6_nopolicy" | "$SCGKEG_WC" -l | "$SCGKEG_TR" -d ' ')"
        printf '%s\n' "$v6_nopolicy" | "$SCGKEG_SED" -n 's/^/  unshaped IPv6: /p'
    elif [ -n "$v6" ]; then
        # The summary must not read as covered when the coverage lines above
        # say it is not: it follows the worst verdict printed there.
        case "${cov_worst:-}" in
            partial-ipv6) printf 'IPv6: every known global IPv6 address belongs to a limited device, but IPv6 coverage is PARTIAL — some addresses are unshaped (listed above)\n' ;;
            unsupported) printf 'IPv6: every known global IPv6 address belongs to a limited device, but this kernel rejects IPv6 filters, so their IPv6 traffic is not shaped (IPv4 limits only)\n' ;;
            unknown) printf 'IPv6: every known global IPv6 address belongs to a limited device; IPv6 capability was not probed, so their IPv6 coverage is unconfirmed\n' ;;
            *) printf 'IPv6: every known global IPv6 address belongs to a limited device (see coverage above)\n' ;;
        esac
    else
        printf 'IPv6: no client with a global IPv6 address seen\n'
    fi
    # Roots on other interfaces that are neither kernel defaults nor ours are
    # listed and never touched: the phone may carry another tool's shaping.
    foreign=$(
        "$SCGKEG_IP" -o link show 2>/dev/null | "$SCGKEG_AWK" -F': ' '
            { name = $2; sub(/@.*/, "", name); if (name != "" && name != "lo") print name }' |
        while read -r other; do
            [ -n "$other" ] || continue
            [ "$other" = "$active" ] && continue
            other_kind=$(scgkeg_root_qdisc_kind "$other" 2>/dev/null || true)
            [ -n "$other_kind" ] || continue
            scgkeg_is_default_qdisc "$other_kind" && continue
            printf '%s(%s) ' "$other" "$other_kind"
        done
    )
    if [ -n "$foreign" ]; then printf 'Foreign roots (not touched): %s\n' "$foreign"; fi
    # V2-K: the most recent "limit lost" event, if any. The WebUI dashboard
    # shows this status output (api.js getStatus), so the event is visible
    # there with no WebUI change.
    if [ -f "$EVENTS_FILE" ] && [ -s "$EVENTS_FILE" ]; then
        ev_total=$("$SCGKEG_WC" -l < "$EVENTS_FILE" 2>/dev/null | "$SCGKEG_TR" -d ' ')
        ev_open=$("$SCGKEG_AWK" -F'|' '$5 == "lost" { n++ } END { print n + 0 }' "$EVENTS_FILE" 2>/dev/null)
        printf 'Limit lost events: %s recorded (%s unresolved)\n' "${ev_total:-0}" "${ev_open:-0}"
        printf '  latest: %s\n' "$(latest_limit_event 2>/dev/null || true)"
    else
        printf 'Limit lost events: none recorded\n'
    fi
    if [ -f "$ERROR_FILE" ]; then printf 'Last error: '; "$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null; fi
    if [ -s "$ROLLBACK_LOG" ]; then printf 'Last rollback: '; "$SCGKEG_TAIL" -n 1 "$ROLLBACK_LOG" 2>/dev/null; fi
    return 0
)

# Every command that changes tc state or the state files takes the shared
# lock first: the supervisor, the WebUI bridge and a hand-run command can
# otherwise read-modify-write the same files at once.
# Per-device byte counters (V2-A): read the kernel counters the module
# owns and resolve them to MACs, one row per device:
#   mac|dl_class|dl_bytes|up_prio|up_bytes|up_drops
# dl_class is the HTB class (1:100..1:999, "-" when the device has no
# download class) and dl_bytes its Sent bytes; up_prio is the ingress
# police slot (10..99, "-" when there is no upload filter), up_bytes the
# bytes the police let through and up_drops the packets it dropped. One
# `tc -s` call per direction, never one per device. Resolution is
# class -> IP via qos.devices, prio -> IP via qos.devices.up, then
# IP -> MAC via device.bind with clients.snapshot as fallback, so a device
# that moved to a new address (hotspot subnet change) keeps its identity.
# Rows that cannot be resolved to a MAC are skipped and counted on stderr:
# a class the module did not record is not a device. Read-only: no state
# lock, no writes. With only BusyBox tc there are no class counters, so
# this prints a warning and no rows instead of pretending.
device_counters() (
    iface="${1:-$(iface_from_state 2>/dev/null || true)}"
    [ -n "$iface" ] || { printf 'device-counters: no hotspot interface\n' >&2; return 1; }
    scgkeg_iface_exists "$iface" || { printf 'device-counters: interface does not exist: %s\n' "$iface" >&2; return 1; }
    scgkeg_tc_resolve || { printf 'device-counters: no traffic-control binary found\n' >&2; return 1; }
    if [ "$SCGKEG_TC_HTB" != "1" ]; then
        printf 'device-counters: per-device counters need iproute2 tc with htb support\n' >&2
        return 0
    fi

    # Download: one `tc -s class show`, parsed by scgkeg_class_counters.
    dl_rows=$(scgkeg_tc -s class show dev "$iface" 2>/dev/null | scgkeg_strip_noise | scgkeg_class_counters)
    # Upload: one `tc -s filter show` on the ingress hook, parsed by
    # scgkeg_ingress_counters. The parent selector is resolved per call:
    # the hook can change (netd re-attaches clsact) between commands.
    scgkeg_set_ingress_parent "$iface" 2>/dev/null
    # shellcheck disable=SC2086 # SCGKEG_INGRESS_PARENT is one selector
    # word ("ingress") or two ("parent ffff:").
    up_rows=$(scgkeg_tc -s filter show dev "$iface" $SCGKEG_INGRESS_PARENT 2>/dev/null | scgkeg_strip_noise | scgkeg_ingress_counters)

    tmp="$SCGKEG_RUN_DIR/device-counters.$$.tmp"
    : > "$tmp" 2>/dev/null || { printf 'device-counters: cannot write %s\n' "$tmp" >&2; return 1; }
    skipped=0
    while IFS='|' read -r class bytes; do
        [ -n "$class" ] || continue
        ip=$("$SCGKEG_AWK" -F'|' -v c="$class" -v ifc="$iface" '$3 == c && $4 == ifc { print $1; exit }' "$DEVICE_FILE" 2>/dev/null)
        [ -n "$ip" ] || { skipped=$((skipped + 1)); continue; }
        mac=$("$SCGKEG_AWK" -F'|' -v ip="$ip" '$4 == ip { print tolower($2); exit }' "$BIND_FILE" 2>/dev/null)
        [ -n "$mac" ] || mac=$(bind_mac_for_ip "$ip" 2>/dev/null || true)
        [ -n "$mac" ] || { skipped=$((skipped + 1)); continue; }
        printf '%s|%s|%s|-|0|0\n' "$mac" "$class" "$bytes" >> "$tmp"
    done <<EOF
$dl_rows
EOF
    while IFS='|' read -r prio src bytes drops; do
        [ -n "$prio" ] || continue
        ip=$("$SCGKEG_AWK" -F'|' -v p="$prio" -v ifc="$iface" '$3 == p && $4 == ifc { print $1; exit }' "$DEVICE_UP_FILE" 2>/dev/null)
        # The filter's own match is the address being policed: trust it
        # over the record (a stale record must not steal another device's
        # bytes). The record is only a cross-check.
        [ -n "$ip" ] && [ "$ip" = "$src" ] || ip="$src"
        mac=$("$SCGKEG_AWK" -F'|' -v ip="$ip" '$4 == ip { print tolower($2); exit }' "$BIND_FILE" 2>/dev/null)
        [ -n "$mac" ] || mac=$(bind_mac_for_ip "$ip" 2>/dev/null || true)
        [ -n "$mac" ] || { skipped=$((skipped + 1)); continue; }
        printf '%s|-|0|%s|%s|%s\n' "$mac" "$prio" "$bytes" "$drops" >> "$tmp"
    done <<EOF
$up_rows
EOF
    [ "$skipped" -gt 0 ] && printf 'device-counters: skipped %s unresolvable counter row(s) on %s\n' "$skipped" "$iface" >&2
    "$SCGKEG_AWK" -F'|' '
        { mac = $1
          dlb[mac] += $3; upb[mac] += $5; drp[mac] += $6
          if (dlc[mac] == "" && $2 != "-") dlc[mac] = $2
          if (upp[mac] == "" && $4 != "-") upp[mac] = $4
          if (!(mac in seen)) { seen[mac] = 1; order[++n] = mac }
        }
        END {
            # Insertion sort of the MAC list: few devices, deterministic output.
            for (i = 2; i <= n; i++) { k = order[i]; j = i - 1; while (j >= 1 && order[j] > k) { order[j + 1] = order[j]; j-- } order[j + 1] = k }
            for (i = 1; i <= n; i++) { m = order[i]; printf "%s|%s|%s|%s|%s|%s\n", m, (dlc[m] == "" ? "-" : dlc[m]), dlb[m] + 0, (upp[m] == "" ? "-" : upp[m]), upb[m] + 0, drp[m] + 0 }
        }' "$tmp"
    "$SCGKEG_RM" -f "$tmp" 2>/dev/null || true
    return 0
)

case "${1:-status}" in
    apply-global|clear-global|apply-device|remove-device|apply-global-up|clear-global-up|apply-device-up|remove-device-up|cleanup|reconcile|emergency-cleanup)
        if ! scgkeg_lock_take; then
            write_error "another SCGKEG operation is holding the state lock"
            exit 1
        fi
        trap 'qos_cleanup_exit' EXIT INT TERM HUP
        ;;
esac

# Hardware tethering offload bypasses the qdisc: keep it off while limits exist
# (and give the setting back when none are left). Silent when the phone has no
# `settings` command; never fails the command that triggered it.
offload_guard() {
    [ -f "$SCGKEG_ROOT/scripts/offload.sh" ] || return 0
    scgkeg_run "$SCGKEG_ROOT/scripts/offload.sh" ensure >/dev/null 2>&1 || true
}

case "${1:-status}" in
    capabilities) capabilities ;;
    reconcile) reconcile ;;
    apply-global) undo_capture_or_warn qos.apply-global "${2:-} ${3:-}"; qos_guarded_apply apply-global "${2:-}" "${3:-}" apply_global "${2:-}" "${3:-}" && { scgkeg_timer_cancel_manual global global; offload_guard; scgkeg_audit qos.apply-global "${2:-} ${3:-}"; undo_promote; } || { _undo_rc=$?; undo_discard; exit "$_undo_rc"; } ;;
    clear-global) undo_capture_or_warn qos.clear-global ""; clear_global && { scgkeg_timer_cancel_manual global global; offload_guard; scgkeg_audit qos.clear-global ""; undo_promote; } || { _undo_rc=$?; undo_discard; exit "$_undo_rc"; } ;;
    apply-device) undo_capture_or_warn qos.apply-device "${2:-} ${3:-} ${4:-}"; qos_guarded_apply apply-device "${3:-}" "${4:-}" apply_device "${2:-}" "${3:-}" "${4:-}" && { bind_set down "${2:-}" "${3:-}"; scgkeg_timer_cancel_manual device "${2:-}"; offload_guard; scgkeg_audit qos.apply-device "${2:-} ${3:-} ${4:-}"; undo_promote; } || { _undo_rc=$?; undo_discard; exit "$_undo_rc"; } ;;
    remove-device) undo_capture_or_warn qos.remove-device "${2:-}"; remove_device "${2:-}"; rc=$?; bind_drop down "${2:-}"; [ "$rc" -eq 0 ] && { scgkeg_timer_cancel_manual device "${2:-}"; scgkeg_audit qos.remove-device "${2:-}"; undo_promote; }; [ "$rc" -eq 0 ] || undo_discard; offload_guard; exit "$rc" ;;
    apply-global-up) undo_capture_or_warn qos.apply-global-up "${2:-} ${3:-}"; qos_guarded_apply apply-global-up "${2:-}" "${3:-}" apply_global_up "${2:-}" "${3:-}" && { offload_guard; scgkeg_audit qos.apply-global-up "${2:-} ${3:-}"; undo_promote; } || { _undo_rc=$?; undo_discard; exit "$_undo_rc"; } ;;
    clear-global-up) undo_capture_or_warn qos.clear-global-up ""; clear_global_up && { offload_guard; scgkeg_audit qos.clear-global-up ""; undo_promote; } || { _undo_rc=$?; undo_discard; exit "$_undo_rc"; } ;;
    apply-device-up) undo_capture_or_warn qos.apply-device-up "${2:-} ${3:-} ${4:-}"; qos_guarded_apply apply-device-up "${3:-}" "${4:-}" apply_device_up "${2:-}" "${3:-}" "${4:-}" && { bind_set up "${2:-}" "${3:-}"; offload_guard; scgkeg_audit qos.apply-device-up "${2:-} ${3:-} ${4:-}"; undo_promote; } || { _undo_rc=$?; undo_discard; exit "$_undo_rc"; } ;;
    remove-device-up) undo_capture_or_warn qos.remove-device-up "${2:-}"; remove_device_up "${2:-}"; rc=$?; bind_drop up "${2:-}"; [ "$rc" -eq 0 ] && { scgkeg_audit qos.remove-device-up "${2:-}"; undo_promote; }; [ "$rc" -eq 0 ] || undo_discard; offload_guard; exit "$rc" ;;
    cleanup) cleanup && scgkeg_audit qos.cleanup ""; offload_guard ;;
    emergency-cleanup) emergency_cleanup && scgkeg_audit qos.emergency-cleanup "" ;;
    rollback-sweep) qos_rollback_sweep "$2" "$3" "$4" "$5" "$6" "$7" "$8" "$9" "${10}" "${11}" "${12}" "${13}" ;;
    fail-open) qos_fail_open "$2" "$3" ;;
    undo) undo_apply ;;
    undo-info) undo_info ;;
    kernel-state) qos_kernel_rules_state "${2:-}" ;;
    status) status ;;
    device-counters) device_counters "${2:-}" ;;
    *)
        printf 'Usage: %s {capabilities|apply-global RATE [IFACE]|clear-global|apply-global-up RATE [IFACE]|clear-global-up|apply-device IP RATE [IFACE]|remove-device IP|apply-device-up IP RATE [IFACE]|remove-device-up IP|reconcile|cleanup|emergency-cleanup|rollback-sweep|fail-open|status|device-counters [IFACE]|kernel-state [IFACE]|undo|undo-info}\n' "$0" >&2
        exit 2
        ;;
esac
