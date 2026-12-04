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
OWNER_FILE="$SCGKEG_DATA_DIR/qos.owner"
ERROR_FILE="$SCGKEG_DATA_DIR/qos.error"
# Pre-apply snapshot (V2-N4): the policy in force immediately before the
# apply that is running, so a failed apply can be rolled back to it.
SNAPSHOT_FILE="$SCGKEG_DATA_DIR/qos.snapshot"
# One structured line per rollback / emergency cleanup (D4), last 50 kept.
ROLLBACK_LOG="$SCGKEG_DATA_DIR/qos.rollback.log"
ROLLBACK_LOG_MAX=50
OWNER_UP_FILE="$SCGKEG_DATA_DIR/qos.owner.up"
POLICY_UP_FILE="$SCGKEG_DATA_DIR/global.up.conf"
DEVICE_UP_FILE="$SCGKEG_DATA_DIR/qos.devices.up"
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
            "global.up.conf:$POLICY_UP_FILE" "qos.devices.up:$DEVICE_UP_FILE" \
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
    log_reason=$(printf '%s' "$log_reason" | tr '|\n' '  ' | "$SCGKEG_SED" 's/  */ /g')
    log_line="$(scgkeg_now)|$log_trigger|$log_iface|$log_requested|$log_previous|$log_reason|$log_baseline|$log_after|$log_ok"
    printf '%s\n' "$log_line" >> "$ROLLBACK_LOG" 2>/dev/null || return 1
    log_temp="${ROLLBACK_LOG}.new.$$"
    "$SCGKEG_TAIL" -n "$ROLLBACK_LOG_MAX" "$ROLLBACK_LOG" > "$log_temp" 2>/dev/null && \
        "$SCGKEG_MV" -f "$log_temp" "$ROLLBACK_LOG" 2>/dev/null
    return 0
)

# True when the live kernel state matches the snapshot's policy: the
# global rate (or no owned root when the snapshot has no global policy),
# every recorded device class/filter, the upload police filter (or no
# recorded upload filter when the snapshot has none). This is the same
# check the rollback uses to verify its restore — and the wrapper uses it
# first to tell "the apply failed before changing anything" (no rollback
# needed) from "the apply left a half-installed tree" (roll back).
qos_live_matches_snapshot() (
    check_iface="${1:-}"
    if qos_snapshot_has global.conf; then
        snap_rate=$(qos_snapshot_section global.conf 2>/dev/null | "$SCGKEG_SED" -n 's/^LIMIT_KPS=//p')
        snap_iface=$(qos_snapshot_section global.conf 2>/dev/null | "$SCGKEG_SED" -n 's/^IFACE=//p')
        [ -n "$snap_rate" ] && [ -n "$snap_iface" ] || return 1
        global_state_ok "$snap_iface" "$snap_rate" || return 1
        if qos_snapshot_has qos.devices; then
            snap_devices=$(qos_snapshot_section qos.devices 2>/dev/null || true)
            # shellcheck disable=SC2086
            for dev_row in $snap_devices; do
                dev_ip=${dev_row%%|*}; dev_rest=${dev_row#*|}
                dev_kbps=${dev_rest%%|*}; dev_rest=${dev_rest#*|}
                dev_class=${dev_rest%%|*}; dev_rest=${dev_rest#*|}
                dev_if=${dev_rest%%|*}
                [ -n "$dev_ip" ] || continue
                device_state_ok "$dev_if" "$dev_ip" "$dev_class" "$dev_kbps" || return 1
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
        ingress_global_single "$snap_up_iface" "$snap_up_rate" || return 1
        if qos_snapshot_has qos.devices.up; then
            snap_up_devices=$(qos_snapshot_section qos.devices.up 2>/dev/null || true)
            # shellcheck disable=SC2086
            for up_row in $snap_up_devices; do
                up_ip=${up_row%%|*}; up_rest=${up_row#*|}
                up_kbps=${up_rest%%|*}; up_rest=${up_rest#*|}
                up_prio=${up_rest%%|*}; up_rest=${up_rest#*|}
                up_if=${up_rest%%|*}
                [ -n "$up_ip" ] || continue
                ingress_device_single "$up_if" "$up_prio" "$up_ip" "$up_kbps" || return 1
            done
        fi
    else
        # No catch-all upload policy in the snapshot: every recorded
        # device upload filter must be gone, and no police node may sit
        # at the catch-all prio on the interface the apply ran on (the
        # failed apply could have installed one without saving ownership
        # yet; the apply's foreign-filter guard means a node there is
        # ours, not another tool's).
        snap_up_owner=$(qos_snapshot_section qos.owner.up 2>/dev/null | "$SCGKEG_SED" -n 's/^iface=//p')
        snap_up_ifaces=$(qos_snapshot_section qos.devices.up 2>/dev/null | "$SCGKEG_AWK" -F'|' '!seen[$4]++ && $4 != "" { print $4 }' 2>/dev/null || true)
        # shellcheck disable=SC2086
        for up_iface in $snap_up_ifaces $snap_up_owner; do
            [ -n "$up_iface" ] || continue
            scgkeg_iface_exists "$up_iface" || continue
            ingress_present "$up_iface" 2>/dev/null || continue
            ingress_recorded_filters_gone "$up_iface" "$snap_up_owner" || return 1
        done
        if [ -n "$check_iface" ] && scgkeg_iface_exists "$check_iface" && ingress_present "$check_iface" 2>/dev/null; then
            [ "$(scgkeg_ingress_police_count "$check_iface" "$SCGKEG_INGRESS_GLOBAL_PRIO" 2>/dev/null)" = "0" ] || return 1
        fi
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
            rk_devices=$(qos_snapshot_section qos.devices 2>/dev/null || true)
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
        rk_devices=$(qos_snapshot_section qos.devices 2>/dev/null || true)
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
    rk_up_devices=$(qos_snapshot_section qos.devices.up 2>/dev/null || true)
    # shellcheck disable=SC2086
    for rk_row in $rk_up_devices; do
        rk_ip=${rk_row%%|*}; rk_rest=${rk_row#*|}
        rk_kbps=${rk_rest%%|*}; rk_rest=${rk_rest#*|}
        rk_prio=${rk_rest%%|*}; rk_rest=${rk_rest#*|}
        rk_dif=${rk_rest%%|*}
        [ -n "$rk_ip" ] || continue
        ingress_device_single "$rk_dif" "$rk_prio" "$rk_ip" "$rk_kbps" 2>/dev/null || \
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
                sw_listing=$(scgkeg_ingress_listing "$sw_iface" 2>/dev/null || true)
                case "$sw_listing" in
                    *"src $sw_key"*)
                        scgkeg_ingress_del "$sw_iface" "$sw_up_prio" 2>/dev/null || true
                        scgkeg_log "rollback: removed the apply's upload filter for $sw_key from $sw_iface"
                        ;;
                esac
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
            sw_listing=$(scgkeg_ingress_listing "$sw_iface" 2>/dev/null || true)
            case "$sw_listing" in
                *"src $sw_key"*)
                    scgkeg_ingress_del "$sw_iface" "$sw_up_prio" 2>/dev/null || true
                    scgkeg_log "rollback: removed the apply's unrecorded upload filter for $sw_key from $sw_iface"
                    ;;
            esac
        fi
    fi
    return 0
)

# Fail open to no-limit (D6, PROVISIONAL — see the header comment): the
# restore of the previous policy failed verification, so remove the owned
# kernel rules and say so loudly. The policy files keep describing the
# previous policy, so the next supervisor tick retries the restore.
# Returns 0 when the owned rules are verified gone, 1 otherwise.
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
    if [ "$fo_ok" = "1" ]; then
        scgkeg_error "rollback failed; owned rules cleared (fail open to no-limit): $fo_reason — the previous policy is still recorded, the next supervisor tick retries restoring it"
    else
        scgkeg_error "rollback failed AND owned rules could not be fully cleared: $fo_reason — the previous policy is still recorded; run qos_engine.sh emergency-cleanup or inspect tc state by hand"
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
    qos_snapshot_restore_file global.up.conf "$POLICY_UP_FILE" || true
    qos_snapshot_restore_file qos.devices.up "$DEVICE_UP_FILE" || true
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
    if qos_live_matches_snapshot "$rb_iface" 2>/dev/null; then
        rb_restore_ok=1
        rb_error="rolled back to the previous policy: $rb_reason"
    else
        rb_restore_ok=0
        qos_fail_open "$rb_iface" "$rb_reason" || true
        rb_error="rollback failed; owned rules cleared (fail open to no-limit): $rb_reason"
    fi
    offload_guard || true
    write_error "$rb_error"
    scgkeg_log "rollback: trigger=$rb_trigger iface=$rb_iface requested=${rb_requested}kbit previous=${rb_previous}kbit baseline=$rb_baseline after=$rb_after restore_ok=$rb_restore_ok reason=$rb_reason"
    qos_rollback_log "$rb_trigger" "$rb_iface" "$rb_requested" "$rb_previous" "$rb_reason" "$rb_baseline" "$rb_after" "$rb_restore_ok" || true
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
            ga_pre_up=$(scgkeg_ingress_police_count "$ga_iface" "$ga_prio" 2>/dev/null || true)
            [ -n "$ga_pre_up" ] || ga_pre_up=0
            ;;
        apply-global-up)
            ga_prio="$SCGKEG_INGRESS_GLOBAL_PRIO"
            ga_pre_up=$(scgkeg_ingress_police_count "$ga_iface" "$ga_prio" 2>/dev/null || true)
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
            ga_post_up=$(scgkeg_ingress_police_count "$ga_iface" "$ga_prio" 2>/dev/null || true)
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

capabilities() (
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
)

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
            scgkeg_class_rate_ok "$gs_iface" "1:$SCGKEG_TOTAL_CLASS" "$gs_kbps" || return 1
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
            return 1
        fi
    fi

    # Total cap. Every class hangs off 1:1, so the per-device limits share one
    # ceiling: two devices at 200 kbit under a 256 kbit total cannot add up to
    # 400. Without this the global class was a sibling and the sum was unbounded.
    scgkeg_tc class replace dev "$iface" parent "$SCGKEG_ROOT_HANDLE" \
        classid "1:$SCGKEG_TOTAL_CLASS" htb rate "${kbps}kbit" ceil "${kbps}kbit" \
        quantum "$SCGKEG_HTB_QUANTUM_BYTES" \
        2>"$ERROR_FILE" || {
        write_error "failed to install the total htb class on $iface: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
        return 1
    }
    scgkeg_tc class replace dev "$iface" parent "1:$SCGKEG_TOTAL_CLASS" \
        classid "1:$SCGKEG_GLOBAL_CLASS" htb rate "${kbps}kbit" ceil "${kbps}kbit" \
        quantum "$SCGKEG_HTB_QUANTUM_BYTES" \
        2>"$ERROR_FILE" || {
        write_error "failed to install global htb class on $iface: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
        return 1
    }
    if ! scgkeg_class_rate_ok "$iface" "1:$SCGKEG_TOTAL_CLASS" "$kbps"; then
        write_error "verification failed: total class 1:$SCGKEG_TOTAL_CLASS on $iface is not ${kbps}kbit"
        return 1
    fi
    if ! scgkeg_class_rate_ok "$iface" "1:$SCGKEG_GLOBAL_CLASS" "$kbps"; then
        write_error "verification failed: default class 1:$SCGKEG_GLOBAL_CLASS on $iface is not ${kbps}kbit"
        return 1
    fi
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
    [ -f "$OWNER_FILE" ] || { "$SCGKEG_RM" -f "$POLICY_FILE" 2>/dev/null; return 0; }
    iface=$(owner_iface 2>/dev/null || true)
    # Per-device limits still need the htb tree: drop only the global cap by
    # going back to the unlimited ceiling, and keep the device classes.
    if [ -s "$DEVICE_FILE" ] && [ -n "$iface" ] && is_owned_root "$iface" && \
        [ "$(scgkeg_root_qdisc_kind "$iface" 2>/dev/null || true)" = "htb" ]; then
        if apply_global "$SCGKEG_UNLIMITED_KBPS" "$iface" >/dev/null 2>&1; then
            scgkeg_log "global limit removed on $iface; per-device limits kept"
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
    "$SCGKEG_RM" -f "$OWNER_FILE" "$POLICY_FILE" "$DEVICE_FILE" "$ERROR_FILE" 2>/dev/null || true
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
ingress_global_matches() (
    iface="$1"
    kbps="$2"
    scgkeg_set_ingress_parent "$iface"
    # shellcheck disable=SC2086
    listing=$(scgkeg_tc filter show dev "$iface" $SCGKEG_INGRESS_PARENT 2>/dev/null | scgkeg_strip_noise)
    [ -n "$listing" ] || return 1
    printf '%s\n' "$listing" | "$SCGKEG_GREP" -Eqi "(pref|prio)[[:space:]]+$SCGKEG_INGRESS_GLOBAL_PRIO([[:space:]]|$)" || return 1
    printf '%s\n' "$listing" | "$SCGKEG_AWK" -v want="$kbps" '
        BEGIN { ok = 1 }
        {
            for (i = 1; i < NF; i++) {
                if ($i == "rate") {
                    text = tolower($(i + 1))
                    value = text
                    sub(/[^0-9.].*$/, "", value)
                    mult = 1
                    if (text ~ /mbit|mbps/) mult = 1000
                    if (text ~ /gbit|gbps/) mult = 1000000
                    if (value != "" && (value * mult) + 0.5 >= want - 1 && (value * mult) - 0.5 <= want + 1) { ok = 0 }
                }
            }
        }
        END { exit ok }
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

install_device_up_filter() (
    iface="$1"; prio="$2"; address="$3"; kbps="$4"; burst="$5"
    scgkeg_set_ingress_parent "$iface"
    # shellcheck disable=SC2086
    scgkeg_tc filter add dev "$iface" $SCGKEG_INGRESS_PARENT protocol ip \
        prio "$prio" u32 match ip src "$address"/32 \
        police rate "${kbps}kbit" burst "$burst" drop 2>"$ERROR_FILE"
)

# True when the catch-all pref holds exactly one police node and it
# carries the requested rate. The old check (any node matches) passed
# with three stacked nodes while the kernel enforced the oldest.
ingress_global_single() (
    iface="$1"; kbps="$2"
    [ "$(scgkeg_ingress_police_count "$iface" "$SCGKEG_INGRESS_GLOBAL_PRIO" 2>/dev/null)" = "1" ] || return 1
    ingress_global_matches "$iface" "$kbps"
)

# True when the device pref holds exactly one police node, it matches the
# device address, and it carries the requested rate.
ingress_device_single() (
    iface="$1"; prio="$2"; address="$3"; kbps="$4"
    [ "$(scgkeg_ingress_police_count "$iface" "$prio" 2>/dev/null)" = "1" ] || return 1
    rate=$(scgkeg_ingress_first_rate_kbit "$iface" "$prio" 2>/dev/null || true)
    [ -n "$rate" ] && [ "$rate" = "$kbps" ] || return 1
    scgkeg_set_ingress_parent "$iface"
    # shellcheck disable=SC2086
    scgkeg_tc filter show dev "$iface" $SCGKEG_INGRESS_PARENT 2>/dev/null | \
        "$SCGKEG_GREP" -q "src $address"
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
            write_error "verification failed: upload police filter on $iface is not a single ${kbps}kbit node at pref $SCGKEG_INGRESS_GLOBAL_PRIO"
            return 1
        fi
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
    "$SCGKEG_RM" -f "$OWNER_UP_FILE" "$POLICY_UP_FILE" "$DEVICE_UP_FILE" 2>/dev/null || true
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

    clear_error
    scgkeg_log "device upload policy applied: ip=$address rate=${kbps}kps iface=$iface prio=$prio"
    printf 'Applied upload limit: %skbit/s for %s on %s (police prio %s)\n' "$kbps" "$address" "$iface" "$prio"
    return 0
)

remove_device_up() (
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
                scgkeg_ingress_del "$dif" "$dprio" 2>/dev/null || true
            fi
            scgkeg_log "device upload policy removed: ip=$address prio=$dprio iface=$dif"
        else
            printf '%s|%s|%s|%s|%s\n' "$dip" "$dkbps" "$dprio" "$dif" "$dts" >> "$temp"
        fi
    done < "$DEVICE_UP_FILE"
    "$SCGKEG_MV" -f "$temp" "$DEVICE_UP_FILE" 2>/dev/null || return 1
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

    # The class hangs off the total class, not off the root, so the global rate
    # stays a real ceiling for the sum of all devices.
    scgkeg_tc class replace dev "$iface" parent "1:$SCGKEG_TOTAL_CLASS" classid "$classid" \
        htb rate "${kbps}kbit" ceil "${kbps}kbit" quantum "$SCGKEG_HTB_QUANTUM_BYTES" 2>"$ERROR_FILE" || {
        write_error "failed to install device class $classid for $address: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
        return 1
    }
    # IPv6 is deliberately not filtered here: the tc mock cannot cover a
    # protocol ipv6 / match ip6 dst filter (it prints every filter as
    # protocol ip), so an IPv6 filter would ship untested and could break
    # the IPv4 path it shares. Detection and warning live in doctor.sh and
    # in status(); full IPv6 shaping is still open (CHANGELOG).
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
    done < "$DEVICE_FILE"
    return 0
)

remove_device() (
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
    # The last device limit of a per-device-only tree: take the tree down too,
    # so nothing is left installed that no longer limits anything.
    if [ ! -s "$DEVICE_FILE" ] && \
        [ "$(scgkeg_get_config "$POLICY_FILE" MODE 2>/dev/null || true)" = "devices-only" ]; then
        clear_global >/dev/null 2>&1 || true
    fi
    return "$found"
)

cleanup() (
    if [ -f "$DEVICE_FILE" ]; then
        while IFS='|' read -r dip dkbps dclass dif dts; do
            [ -n "$dif" ] || continue
            if scgkeg_iface_exists "$dif"; then
                scgkeg_tc filter del dev "$dif" parent "$SCGKEG_ROOT_HANDLE" prio "${dclass#1:}" u32 2>/dev/null || true
                scgkeg_tc class del dev "$dif" classid "$dclass" 2>/dev/null || true
            fi
        done < "$DEVICE_FILE"
    fi
    "$SCGKEG_RM" -f "$DEVICE_FILE" 2>/dev/null || true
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
        "$SCGKEG_RM" -f "$OWNER_UP_FILE" "$POLICY_UP_FILE" "$DEVICE_UP_FILE" 2>/dev/null || true
    else
        clear_global_up
    fi
    "$SCGKEG_RM" -f "$DEVICE_FILE" "$ERROR_FILE" "$BIND_FILE" "$SCGKEG_DATA_DIR/timers.conf" 2>/dev/null || true
    return 0
)

# One device policy is live when its class carries the saved rate and its
# filter still sends that address to that class.
device_state_ok() (
    ds_iface="$1"
    ds_address="$2"
    ds_class="$3"
    ds_kbps="$4"
    scgkeg_class_rate_ok "$ds_iface" "$ds_class" "$ds_kbps" || return 1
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
            else
                before=$(scgkeg_root_qdisc_kind "$active" 2>/dev/null || true)
                if apply_global "$rate" "$active" >/dev/null 2>&1; then
                    after=$(scgkeg_root_qdisc_kind "$active" 2>/dev/null || true)
                    [ "$before" = "$after" ] || \
                        scgkeg_log "qos repaired: iface=$active root ${before:-none} -> $after rate=${rate}kps"
                else
                    scgkeg_log "WARNING: qos repair failed on $active: $("$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null)"
                fi
            fi
        fi
    fi

    # Move device limits whose device changed address before they are verified.
    rebind_devices "$active"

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
            device_state_ok "$active" "$dip" "$dclass" "$dkbps" && continue
            scgkeg_tc class replace dev "$active" parent "1:$SCGKEG_TOTAL_CLASS" classid "$dclass" \
                htb rate "${dkbps}kbit" ceil "${dkbps}kbit" quantum "$SCGKEG_HTB_QUANTUM_BYTES" 2>/dev/null || continue
            # Delete-then-add: a bare `filter replace` stacks a new node
            # per repair cycle instead of replacing the lost one.
            scgkeg_tc filter del dev "$active" parent "$SCGKEG_ROOT_HANDLE" prio "${dclass#1:}" u32 2>/dev/null || true
            scgkeg_tc filter add dev "$active" parent "$SCGKEG_ROOT_HANDLE" protocol ip \
                prio "${dclass#1:}" u32 match ip dst "$dip"/32 flowid "$dclass" 2>/dev/null || true
            if device_state_ok "$active" "$dip" "$dclass" "$dkbps"; then
                scgkeg_log "device policy restored: ip=$dip class=$dclass rate=${dkbps}kps iface=$active"
            fi
        done < "$DEVICE_FILE"
    fi

    # Upload (ingress) policy: independent of the download limit, because a
    # user may only want to cap what connected devices send.
    up_rate=$(scgkeg_get_config "$POLICY_UP_FILE" LIMIT_KPS 2>/dev/null || true)
    up_iface=$(scgkeg_get_config "$POLICY_UP_FILE" IFACE 2>/dev/null || true)
    if [ -n "$up_rate" ] && [ "$up_iface" = "$active" ]; then
        if ! ingress_global_matches "$active" "$up_rate"; then
            apply_global_up "$up_rate" "$active" >/dev/null 2>&1 || true
        fi
    fi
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
        edups=$(scgkeg_egress_duplicates "$active" 2>/dev/null || true)
        # shellcheck disable=SC2086
        for line in $edups; do
            prio=${line%%|*}; rest=${line#*|}
            count=${rest%%|*}; rest=${rest#*|}
            effective=${rest%%|*}; rest=${rest#*|}
            recorded=${rest%%|*}; rest=${rest#*|}
            ip=${rest%%|*}; rest=${rest#*|}
            classid=${rest%%|*}
            printf 'Device duplicates: WARNING — %s filter nodes at pref %s for %s (class %s, %s kbit/s)\n' "$count" "$prio" "$ip" "$classid" "${recorded:-unknown}"
        done
    else
        printf 'Verified state: unavailable\n'
    fi
    printf 'Upload limit: %s\n' "$(scgkeg_get_config "$POLICY_UP_FILE" LIMIT_KPS 2>/dev/null || printf '<none>')"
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
            dups=$(scgkeg_ingress_duplicates "$active" 2>/dev/null || true)
            # shellcheck disable=SC2086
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
    # IPv6 is not shaped: every limit matches IPv4 only. Say so when a
    # client with a global IPv6 address is connected, instead of letting
    # the limit look complete.
    v6=$(scgkeg_ipv6_unshaped 2>/dev/null || true)
    if [ -n "$v6" ]; then
        printf 'IPv6: WARNING — %s client(s) with a global IPv6 address; IPv6 traffic is not shaped (IPv4 limits only)\n' "$(printf '%s\n' "$v6" | "$SCGKEG_WC" -l | tr -d ' ')"
        printf '%s\n' "$v6" | "$SCGKEG_SED" -n 's/^/  unshaped IPv6: /p'
    else
        printf 'IPv6: no client with a global IPv6 address seen (limits are IPv4-only)\n'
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
    if [ -f "$ERROR_FILE" ]; then printf 'Last error: '; "$SCGKEG_CAT" "$ERROR_FILE" 2>/dev/null; fi
    if [ -s "$ROLLBACK_LOG" ]; then printf 'Last rollback: '; "$SCGKEG_TAIL" -n 1 "$ROLLBACK_LOG" 2>/dev/null; fi
    return 0
)

# Every command that changes tc state or the state files takes the shared
# lock first: the supervisor, the WebUI bridge and a hand-run command can
# otherwise read-modify-write the same files at once.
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
    apply-global) qos_guarded_apply apply-global "${2:-}" "${3:-}" apply_global "${2:-}" "${3:-}" && { scgkeg_timer_cancel_manual global global; offload_guard; } ;;
    clear-global) clear_global && { scgkeg_timer_cancel_manual global global; offload_guard; } ;;
    apply-device) qos_guarded_apply apply-device "${3:-}" "${4:-}" apply_device "${2:-}" "${3:-}" "${4:-}" && { bind_set down "${2:-}" "${3:-}"; scgkeg_timer_cancel_manual device "${2:-}"; offload_guard; } ;;
    remove-device) remove_device "${2:-}"; rc=$?; bind_drop down "${2:-}"; [ "$rc" -eq 0 ] && scgkeg_timer_cancel_manual device "${2:-}"; offload_guard; exit "$rc" ;;
    apply-global-up) qos_guarded_apply apply-global-up "${2:-}" "${3:-}" apply_global_up "${2:-}" "${3:-}" && offload_guard ;;
    clear-global-up) clear_global_up && offload_guard ;;
    apply-device-up) qos_guarded_apply apply-device-up "${3:-}" "${4:-}" apply_device_up "${2:-}" "${3:-}" "${4:-}" && { bind_set up "${2:-}" "${3:-}"; offload_guard; } ;;
    remove-device-up) remove_device_up "${2:-}"; rc=$?; bind_drop up "${2:-}"; offload_guard; exit "$rc" ;;
    cleanup) cleanup; offload_guard ;;
    emergency-cleanup) emergency_cleanup ;;
    status) status ;;
    *)
        printf 'Usage: %s {capabilities|apply-global RATE [IFACE]|clear-global|apply-global-up RATE [IFACE]|clear-global-up|apply-device IP RATE [IFACE]|remove-device IP|apply-device-up IP RATE [IFACE]|remove-device-up IP|reconcile|cleanup|emergency-cleanup|status}\n' "$0" >&2
        exit 2
        ;;
esac
