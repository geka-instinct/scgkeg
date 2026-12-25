#!/system/bin/sh
# SCGKEG — on-device diagnostic
# Author: GEKA (@GEKA_EP)
# Channel: https://t.me/SCGKEG
#
# Answers "why is it not working on this phone?" in one command. Every check
# prints OK / WARN / FAIL with the fact it observed, so a report can be pasted
# into a bug report without guessing.
#
# Exit code: 0 when no check failed, 1 when at least one check failed.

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
    printf 'FAIL common.sh is missing\n'
    exit 1
fi
# shellcheck disable=SC1090
. "$COMMON" || exit 1
scgkeg_init_state >/dev/null 2>&1 || true

# Subcommand: the upload capability probe sleeps for a window (default
# 30 s), so it never runs as part of the full doctor pass; it is on
# demand only. The exit code follows the probe verdict (0 enforced,
# 1 bypassed/partial, 2 inconclusive or nothing to probe).
case "${1:-}" in
    probe-upload)
        shift
        scgkeg_run "$ROOTDIR/scripts/datapath_probe.sh" probe "$@"
        exit $?
        ;;
esac

FAILS=0
WARNS=0
iface=""

ok()   { printf 'OK   %s: %s\n' "$1" "$2"; }
warn() { WARNS=$((WARNS + 1)); printf 'WARN %s: %s\n' "$1" "$2"; }
bad()  { FAILS=$((FAILS + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }

check_root() {
    uid=$("$SCGKEG_ID" -u 2>/dev/null)
    if [ "$uid" = "0" ]; then ok root "running as uid 0"; else bad root "uid=$uid, root is required"; fi
}

check_files() {
    missing=""
    for script in common.sh hotspot.sh qos_engine.sh device_manager.sh timers.sh proof.sh offload.sh analytics.sh database.sh doctor.sh discovery.sh connectivity.sh quotas.sh webui_job.sh datapath_probe.sh; do
            [ -f "$ROOTDIR/scripts/$script" ] || missing="$missing $script"
    done
    if [ -z "$missing" ]; then ok scripts "all worker scripts present in $ROOTDIR/scripts"; else bad scripts "missing:$missing"; fi
    if [ -f "$ROOTDIR/module.prop" ]; then
        ok module.prop "$("$SCGKEG_SED" -n 's/^version=//p' "$ROOTDIR/module.prop" 2>/dev/null)"
    else
        bad module.prop "module.prop not found in $ROOTDIR"
    fi
}

check_file_modes() {
    # Modes are content, not presence: the connector stripped the exec bit
    # from diag_export.sh (found at 644 on device 2026-12-04) and
    # check_files still passed, because it only tests presence. A wrong
    # mode is a failure naming the file and both modes; the boot repair in
    # post-fs-data.sh is what puts it right again. Files that are not
    # shipped in the module zip (build.sh, the test mocks) are checked only
    # when present, so an installed module never fails on them.
    [ "${SCGKEG_DOCTOR_CHECK_MODES:-1}" = "0" ] && return
    mode_checked=0
    mode_bad=0
    # Walk the same file sets build.sh packages at 0755 and the boot repair
    # in post-fs-data.sh ensures, instead of a hand-written list: the list
    # drifted and silently missed scripts/portal.sh, scripts/webui_status.sh,
    # scripts/versioncode.sh, tests/mocks/iptables and both portal CGIs —
    # a register CGI stripped to 644 (busybox httpd refuses to run it, so
    # registration never works) passed this check clean.
    for path in "$ROOTDIR/post-fs-data.sh" "$ROOTDIR/service.sh" \
        "$ROOTDIR/uninstall.sh" "$ROOTDIR/action.sh" "$ROOTDIR/build.sh" \
        "$ROOTDIR/bin/tc" \
        "$ROOTDIR"/scripts/*.sh "$ROOTDIR"/tests/mocks/* \
        "$ROOTDIR"/webroot-portal/cgi-bin/*; do
        [ -f "$path" ] || continue
        rel=${path#"$ROOTDIR"/}
        mode_checked=$((mode_checked + 1))
        mode=$(scgkeg_file_mode "$ROOTDIR/$rel" 2>/dev/null || true)
        if [ -z "$mode" ]; then
            # Fail closed: an unreadable mode is not a pass. A doctor that
            # cannot see the bits has not shown the file is executable.
            mode_bad=$((mode_bad + 1))
            bad file-modes "$rel: mode could not be read, expected 0755 — run post-fs-data.sh (or reboot) to repair it"
            continue
        fi
        if [ "$mode" = "755" ]; then continue; fi
        mode_bad=$((mode_bad + 1))
        bad file-modes "$rel is $mode, expected 0755 — run post-fs-data.sh (or reboot) to repair it"
    done
    [ "$mode_checked" -eq 0 ] || [ "$mode_bad" -gt 0 ] || ok file-modes "$mode_checked executable(s) at 0755"
}

check_state_modes() {
    # State is private: directories 0700, state files and the log 0600.
    # Only the files the module itself guarantees at 0600 are checked
    # (database.sh init/set, post-fs-data.sh, scgkeg_init_state); anything
    # else the module writes is covered by the umask 077 in qos_engine.sh,
    # timers.sh and offload.sh. A wrong mode here is a failure, same as for
    # the executables; the boot repair fixes it.
    [ "${SCGKEG_DOCTOR_CHECK_MODES:-1}" = "0" ] && return
    state_checked=0
    state_bad=0
    for dir in "$SCGKEG_STATE_DIR" "$SCGKEG_CONFIG_DIR" "$SCGKEG_DATA_DIR" \
        "$SCGKEG_RUN_DIR" "$SCGKEG_LOG_DIR" "$SCGKEG_STATE_DIR/backup"; do
        [ -d "$dir" ] || continue
        state_checked=$((state_checked + 1))
        mode=$(scgkeg_file_mode "$dir" 2>/dev/null || true)
        if [ -z "$mode" ]; then
            state_bad=$((state_bad + 1))
            bad state-modes "directory $dir: mode could not be read, expected 0700"
            continue
        fi
        if [ "$mode" != "700" ]; then
            state_bad=$((state_bad + 1))
            bad state-modes "directory $dir is $mode, expected 0700"
        fi
    done
    for file in "$SCGKEG_CONFIG_DIR/schema.version" "$SCGKEG_CONFIG_DIR/settings.conf" \
        "$SCGKEG_DATA_DIR/global.conf" "$SCGKEG_DATA_DIR/devices.conf" \
        "$SCGKEG_DATA_DIR/qos.devices" "$SCGKEG_DATA_DIR/device.bind" \
        "$SCGKEG_DATA_DIR/timers.conf" "$SCGKEG_DATA_DIR/global.up.conf" \
        "$SCGKEG_DATA_DIR/qos.devices.up" "$SCGKEG_RUN_DIR/module_root" \
    "$SCGKEG_RUN_DIR/service.pid" "$SCGKEG_RUN_DIR/service.heartbeat" \
        "$SCGKEG_LOG_FILE"; do
        [ -f "$file" ] || continue
        state_checked=$((state_checked + 1))
        mode=$(scgkeg_file_mode "$file" 2>/dev/null || true)
        if [ -z "$mode" ]; then
            state_bad=$((state_bad + 1))
            bad state-modes "$file: mode could not be read, expected 0600"
            continue
        fi
        if [ "$mode" != "600" ]; then
            state_bad=$((state_bad + 1))
            bad state-modes "$file is $mode, expected 0600"
        fi
    done
    [ "$state_checked" -eq 0 ] || [ "$state_bad" -gt 0 ] || ok state-modes "$state_checked state path(s) at 0700/0600"
}

check_tools() {
    if [ -x "$KSU_BUSYBOX" ]; then ok busybox "$KSU_BUSYBOX"; else warn busybox "not found at $KSU_BUSYBOX"; fi
    if scgkeg_cmd_usable "$SCGKEG_IP"; then ok ip "$SCGKEG_IP"; else bad ip "not executable: $SCGKEG_IP"; fi
    # Every other command the module calls, from the real inventory
    # (SCGKEG_DEP_INVENTORY in common.sh, audit §18) — not a hardcoded
    # subset. A device missing `tr` used to pass doctor and then misbehave;
    # a missing tool now fails the check instead. The text tools fall back
    # to KernelSU's BusyBox when the system lacks them, so a missing one
    # means even that fallback is absent.
    # shellcheck disable=SC2086 # the inventory is a space-separated list
    for dep in $SCGKEG_DEP_INVENTORY; do
        dep_cmd=$(scgkeg_dep_cmd "$dep" 2>/dev/null || true)
        if scgkeg_cmd_usable "$dep_cmd"; then
            case "$dep_cmd" in
                */shim/*) ok "dep-$dep" "KernelSU BusyBox applet (system has none)" ;;
                *) ok "dep-$dep" "$dep_cmd" ;;
            esac
        else
            bad "dep-$dep" "not found on the system or in KernelSU BusyBox"
        fi
    done
    if scgkeg_cmd_usable "$SCGKEG_IW"; then
        ok dep-iw "$SCGKEG_IW (optional: without it the hotspot is found from the gateway subnet, hostapd and neighbours)"
    else
        ok dep-iw "not present (optional: detection uses the gateway subnet, hostapd socket and neighbours)"
    fi
}

check_tc() {
    if ! scgkeg_tc_resolve; then
        bad tc "no tc binary: no /system/bin/tc, no bundled bin/tc, no busybox tc applet"
        return
    fi
    ok tc "command=$SCGKEG_TC_CMD kind=$SCGKEG_TC_KIND source=$SCGKEG_TC_SOURCE"
    if ! scgkeg_tc qdisc show >/dev/null 2>&1; then
        bad tc-run "$SCGKEG_TC_CMD cannot read qdisc state (SELinux or broken binary?)"
        return
    fi
    if [ "$SCGKEG_TC_HTB" = "1" ]; then
        ok tc-htb "htb classes and u32 filters available (per-device shaping possible)"
    else
        warn tc-htb "BusyBox tc has no htb/u32 support: the global limit works, per-device shaping does not. Put a static iproute2 tc at $ROOTDIR/bin/tc"
    fi
    # Ingress policing is verified by check_ingress() below, which installs
    # a real probe filter on the hotspot interface: tc kind alone proves
    # nothing about the hook (see the probe).
}

check_bundled_tc() {
    # The bundled binary is a fallback, not the default: the engine
    # prefers /system/bin/tc when it is iproute2. This check only reports
    # the slot's state (see bin/README.md); it never installs, downloads,
    # or executes the bundled binary, and an absent binary is not a
    # failure while the system tc works.
    bundled_status=$(scgkeg_bundled_tc_status)
    case "$bundled_status" in
        absent)
            ok bundled-tc "absent: no binary shipped in $ROOTDIR/bin (deferred); engine uses ${SCGKEG_TC_CMD:-no tc resolved}" ;;
        verified*)
            ok bundled-tc "present and verified: sha256 ${bundled_status#verified } matches $ROOTDIR/bin/tc.sha256" ;;
        mismatch*)
            bad bundled-tc "sha256 mismatch: $ROOTDIR/bin/tc does not match bin/tc.sha256 — the bundled binary is not trusted" ;;
        unverified)
            warn bundled-tc "present but no bin/tc.sha256 checksum on record: unverified binary" ;;
        unchecked)
            warn bundled-tc "present with a checksum record but no sha256sum tool here: cannot verify" ;;
    esac
}

check_ingress() {
    if [ "$SCGKEG_TC_HTB" != "1" ]; then
        warn tc-ingress "BusyBox tc has no police action: upload limits need iproute2 tc"
        return
    fi
    if [ -z "$iface" ]; then
        warn tc-ingress "ingress policing not verified: no hotspot interface detected"
        return
    fi
    scgkeg_set_ingress_parent "$iface"
    # The probe slot must be free: never touch a filter that is already there.
    # shellcheck disable=SC2086
    listing=$(scgkeg_tc filter show dev "$iface" $SCGKEG_INGRESS_PARENT 2>/dev/null | scgkeg_strip_noise)
    if printf '%s\n' "$listing" | "$SCGKEG_GREP" -Eqi "(pref|prio)[[:space:]]+$SCGKEG_INGRESS_PROBE_PRIO([[:space:]]|$)"; then
        warn tc-ingress "probe slot pref $SCGKEG_INGRESS_PROBE_PRIO is already in use on $iface; ingress policing not probed"
        return
    fi
    # shellcheck disable=SC2086
    probe_err=$(scgkeg_tc filter add dev "$iface" $SCGKEG_INGRESS_PARENT protocol ip pref "$SCGKEG_INGRESS_PROBE_PRIO" u32 match u32 0 0 2>&1) || {
        warn tc-ingress "probe filter did not install on $iface: $probe_err"
        return
    }
    # shellcheck disable=SC2086
    listing=$(scgkeg_tc filter show dev "$iface" $SCGKEG_INGRESS_PARENT 2>/dev/null | scgkeg_strip_noise)
    if ! printf '%s\n' "$listing" | "$SCGKEG_GREP" -Eqi "(pref|prio)[[:space:]]+$SCGKEG_INGRESS_PROBE_PRIO([[:space:]]|$)"; then
        warn tc-ingress "probe filter installed on $iface but does not show in the filter list"
        scgkeg_ingress_del "$iface" "$SCGKEG_INGRESS_PROBE_PRIO" 2>/dev/null || true
        return
    fi
    if ! scgkeg_ingress_del "$iface" "$SCGKEG_INGRESS_PROBE_PRIO" 2>/dev/null; then
        warn tc-ingress "probe filter installed on $iface but could not be removed; pref $SCGKEG_INGRESS_PROBE_PRIO may still be present"
        return
    fi
    # shellcheck disable=SC2086
    listing=$(scgkeg_tc filter show dev "$iface" $SCGKEG_INGRESS_PARENT 2>/dev/null | scgkeg_strip_noise)
    if printf '%s\n' "$listing" | "$SCGKEG_GREP" -Eqi "(pref|prio)[[:space:]]+$SCGKEG_INGRESS_PROBE_PRIO([[:space:]]|$)"; then
        warn tc-ingress "probe filter still listed on $iface after removal"
        return
    fi
    ok tc-ingress "probe filter installed, verified and removed on $iface (ingress policing works)"
}

check_tc_ipv6() {
    if [ -z "$iface" ]; then
        ok tc-ipv6 "not probed: no hotspot interface detected"
        return
    fi
    if scgkeg_tc_ipv6 "$iface"; then
        ok tc-ipv6 "protocol ipv6 / match ip6 filters accepted (probe installed, verified and removed on $iface)"
    else
        rc=$?
        if [ "$rc" = "1" ]; then
            warn ipv6-unsupported "tc/kernel rejects protocol ipv6 filters: ${SCGKEG_TC_IPV6_ERROR:-(no detail)} — IPv4 limits still apply; IPv6 traffic is unshaped"
        else
            ok tc-ipv6 "not probed: no htb root or ingress hook on $iface to probe on"
        fi
    fi
}

check_filter_duplicates() {
    [ -n "$iface" ] || return
    scgkeg_tc_ready || return
    # A pref with several police nodes enforces the OLDEST while the status
    # reports the newest rate (diag 20261204-094003: three pref-999 nodes,
    # 256/256/1024, kernel enforcing 256). The doctor used to report 0
    # warnings on exactly that state; the count and the effective rate
    # are what make the mismatch visible. Both protocols: a v4 and a v6
    # node may share one pref by design, so each protocol is counted on
    # its own.
    # shellcheck disable=SC2086
    for dup_proto in ip ipv6; do
        dups=$(scgkeg_ingress_duplicates "$iface" "$dup_proto" 2>/dev/null || true)
        for line in $dups; do
            prio=${line%%|*}; rest=${line#*|}
            count=${rest%%|*}; rest=${rest#*|}
            effective=${rest%%|*}; rest=${rest#*|}
            recorded=${rest%%|*}; rest=${rest#*|}
            ip=${rest%%|*}
            if [ "$prio" = "$SCGKEG_INGRESS_GLOBAL_PRIO" ]; then
                dup_owner=$(scgkeg_get_config "$SCGKEG_DATA_DIR/qos.owner.up" iface 2>/dev/null || true)
                if [ "$dup_owner" = "$iface" ]; then
                    dup_advice="re-apply the limit to leave exactly one node"
                else
                    dup_advice="the limit cannot be re-applied while no owner record exists — delete the node by hand first: tc filter del dev $iface ingress pref $SCGKEG_INGRESS_GLOBAL_PRIO"
                fi
            else
                dup_advice="re-apply the limit to leave exactly one node"
            fi
            if [ -n "$ip" ]; then
                warn upload-duplicates "pref $prio holds $count police nodes for $ip; effective ${effective:-unknown} kbit/s (recorded ${recorded:-unknown} kbit/s) — $dup_advice"
            else
                warn upload-duplicates "pref $prio holds $count police nodes; effective ${effective:-unknown} kbit/s (recorded ${recorded:-unknown} kbit/s) — $dup_advice"
            fi
        done
    done
    # shellcheck disable=SC2086
    for dup_proto in ip ipv6; do
        edups=$(scgkeg_egress_duplicates "$iface" "$dup_proto" 2>/dev/null || true)
        for line in $edups; do
            prio=${line%%|*}; rest=${line#*|}
            count=${rest%%|*}; rest=${rest#*|}
            effective=${rest%%|*}; rest=${rest#*|}
            recorded=${rest%%|*}; rest=${rest#*|}
            ip=${rest%%|*}; rest=${rest#*|}
            classid=${rest%%|*}
            warn device-duplicates "pref $prio holds $count filter nodes for $ip (class $classid, ${recorded:-unknown} kbit/s) — re-apply the limit to leave exactly one node"
        done
    done
}

# A police node at the global prio (999) with no owner record, or an htb
# root with handle 1: with no owner record, is an orphan left by a failed
# apply (3.5): the next apply is refused by the foreign-filter guard, so
# this is FAIL, not a warning. The only recovery is the manual delete
# (or a reboot); reconcile and cleanup must never delete an unowned node
# on their own, because the only evidence it is ours is gone.
check_orphan() {
    [ -n "$iface" ] || return
    scgkeg_tc_ready || return
    # shellcheck disable=SC2086
    for orphan_proto in ip ipv6; do
        orphan_count=$(scgkeg_ingress_police_count "$iface" "$SCGKEG_INGRESS_GLOBAL_PRIO" "$orphan_proto" 2>/dev/null || echo 0)
        if [ -n "$orphan_count" ] && [ "$orphan_count" != "0" ]; then
            orphan_owner=$(scgkeg_get_config "$SCGKEG_DATA_DIR/qos.owner.up" iface 2>/dev/null || true)
            if [ "$orphan_owner" != "$iface" ]; then
                if [ "$orphan_proto" = "ipv6" ]; then
                    orphan_del="tc filter del dev $iface ingress protocol ipv6 pref $SCGKEG_INGRESS_GLOBAL_PRIO"
                else
                    orphan_del="tc filter del dev $iface ingress pref $SCGKEG_INGRESS_GLOBAL_PRIO"
                fi
                bad upload-orphan "police filter at pref $SCGKEG_INGRESS_GLOBAL_PRIO ($orphan_proto) on $iface has no owner record (orphaned by a failed apply); re-apply is refused until it is removed — delete it by hand: $orphan_del"
            fi
        fi
    done
    orphan_kind=$(scgkeg_root_qdisc_kind "$iface" 2>/dev/null || true)
    orphan_handle=$(scgkeg_root_handle "$iface" 2>/dev/null || true)
    if [ "$orphan_kind" = "htb" ] && [ "$orphan_handle" = "$SCGKEG_ROOT_HANDLE" ]; then
        orphan_owner=$(scgkeg_get_config "$SCGKEG_DATA_DIR/qos.owner" iface 2>/dev/null || true)
        if [ "$orphan_owner" != "$iface" ]; then
            bad download-orphan "htb root on $iface has no owner record (orphaned by a failed apply); re-apply is refused until it is removed — delete it by hand: tc qdisc del dev $iface root"
        fi
    fi
}

check_interface() {
    iface=$(scgkeg_run "$ROOTDIR/scripts/hotspot.sh" detect 2>/dev/null)
    upstream=$(scgkeg_run "$ROOTDIR/scripts/hotspot.sh" status 2>/dev/null | "$SCGKEG_SED" -n 's/^Upstream (default route): //p' | "$SCGKEG_SED" -n '1p')
    [ "$upstream" = "<none>" ] && upstream=""
    if [ -n "$iface" ]; then
        ok hotspot-interface "$iface (upstream: ${upstream:-none})"
    else
        warn hotspot-interface "no hotspot interface detected right now (turn the hotspot on and re-run)"
    fi
}

check_qdisc() {
    [ -n "$iface" ] || return
    kind=$(scgkeg_root_qdisc_kind "$iface" 2>/dev/null)
    handle=$(scgkeg_root_handle "$iface" 2>/dev/null)
    ok root-qdisc "${kind:-unknown} ${handle:-}"
    if [ -f "$SCGKEG_DATA_DIR/qos.owner" ]; then
        recorded=$(scgkeg_get_config "$SCGKEG_DATA_DIR/qos.owner" kind 2>/dev/null)
        recorded_iface=$(scgkeg_get_config "$SCGKEG_DATA_DIR/qos.owner" iface 2>/dev/null)
        if [ "$recorded_iface" = "$iface" ] && [ "$recorded" = "$kind" ]; then
            ok ownership "root qdisc on $iface is SCGKEG-owned ($recorded)"
        else
            warn ownership "record says $recorded_iface/$recorded but the device shows $iface/$kind"
        fi
    else
        ok ownership "no saved ownership record (nothing installed yet)"
    fi
}

check_fq_codel() {
    [ -n "$iface" ] || return
    [ "$(scgkeg_root_qdisc_kind "$iface" 2>/dev/null || true)" = "htb" ] || return
    # The engine records what the last leaf install found; a kernel
    # without fq_codel is a warning, not a failure — the classes still
    # shape, they just queue without an AQM.
    recorded=""
    [ -f "$SCGKEG_DATA_DIR/qos.fq_codel" ] && recorded=$(scgkeg_get_config "$SCGKEG_DATA_DIR/qos.fq_codel" supported 2>/dev/null || true)
    leaves=$(scgkeg_fq_codel_leaf_count "$iface" 2>/dev/null || true)
    if [ "$recorded" = "0" ]; then
        warn fq-codel "fq_codel is not supported by this kernel: HTB classes work without a leaf qdisc, but queues can grow under load (latency)"
        return
    fi
    if [ "${leaves:-0}" -gt 0 ]; then
        ok fq-codel "$leaves fq_codel leaf(s) under HTB classes"
        return
    fi
    if [ "$recorded" = "1" ]; then
        warn fq-codel "fq_codel is supported but no leaf qdisc is installed; the next reconcile restores it"
        return
    fi
    ok fq-codel "availability not probed yet (no leaf install attempted)"
}

check_policy() {
    if [ ! -f "$SCGKEG_DATA_DIR/global.conf" ]; then
        ok policy "no saved policy"
        return
    fi
    rate=$(scgkeg_get_config "$SCGKEG_DATA_DIR/global.conf" LIMIT_KPS 2>/dev/null)
    saved_iface=$(scgkeg_get_config "$SCGKEG_DATA_DIR/global.conf" IFACE 2>/dev/null)
    if [ -n "$rate" ]; then ok policy "saved ${rate}kbit/s on $saved_iface"; else ok policy "no saved policy"; fi
    [ -n "$iface" ] || return
    if [ -n "$saved_iface" ] && [ "$saved_iface" != "$iface" ]; then
        warn policy "saved policy targets $saved_iface but the hotspot is on $iface; the service moves it on the next cycle"
    fi

    # The record and the live filter table must agree: the device list used to
    # say one thing while tc held another.
    devices_file="$SCGKEG_DATA_DIR/qos.devices"
    [ -f "$devices_file" ] || return
    recorded=$("$SCGKEG_AWK" 'NF { n++ } END { print n + 0 }' "$devices_file" 2>/dev/null)
    [ "${recorded:-0}" -gt 0 ] || return
    # A filter on an address no connected device uses limits nobody.
    clients_file="$SCGKEG_DATA_DIR/clients.snapshot"
    if [ -f "$clients_file" ]; then
        stale=""
        while IFS='|' read -r dip rest; do
            [ -n "$dip" ] || continue
            "$SCGKEG_AWK" -F'|' -v ip="$dip" '$1 == ip { f = 1 } END { exit !f }' "$clients_file" 2>/dev/null || stale="$stale $dip"
        done < "$devices_file"
        if [ -n "$stale" ]; then
            warn device-address "limit on an address no client uses:$stale (the limit moves to its device once it is bound to a MAC)"
        else
            ok device-address "every limited address belongs to a connected client"
        fi
    fi
    if scgkeg_tc_ready && [ "$(scgkeg_root_qdisc_kind "$iface" 2>/dev/null || true)" = "htb" ]; then
        # Only the IPv4 filters are counted here: each IPv6 sibling also
        # carries a flowid, but it is recorded in qos.devices.v6, not in
        # qos.devices, so counting it would report a drift that is not one.
        # The protocol is tracked per filter block, so the count works
        # whether the kernel prints `flowid` on the filter header line or
        # on a continuation line.
        live=$(scgkeg_tc filter show dev "$iface" parent "$SCGKEG_ROOT_HANDLE" 2>/dev/null | \
            scgkeg_strip_noise | "$SCGKEG_AWK" '/filter/ && /protocol ip / { p = "ip" } /filter/ && /protocol ipv6/ { p = "ipv6" } /flowid/ && p == "ip" { n++ } END { print n + 0 }')
        [ -n "$live" ] || live=0
        if [ "$live" -eq "$recorded" ]; then
            ok devices "recorded and live: $recorded"
        else
            warn devices "$recorded recorded, $live live on $iface; the next cycle repairs it"
        fi
        # A device limit above a too-small total is silently capped by
        # HTB at the parent's ceil: the recorded rate alone overstates
        # what the device can sustain. Compare the effective rate
        # (recorded, capped by the total class) against the record.
        while IFS='|' read -r _cd_ip _cd_kbps _cd_class _cd_if _cd_ts; do
            [ -n "$_cd_ip" ] || continue
            [ "$_cd_if" = "$iface" ] || continue
            _cd_eff=$(scgkeg_effective_device_rate_kbit "$iface" "$_cd_kbps" 2>/dev/null || true)
            scgkeg_valid_uint "$_cd_eff" || continue
            if [ "$_cd_eff" -lt "$_cd_kbps" ] 2>/dev/null; then
                warn device-ceiling "device $_cd_ip is capped at ${_cd_eff} kbit/s (recorded ${_cd_kbps} kbit/s) by the total class — re-apply the limit"
            fi
        done < "$devices_file"
    else
        warn devices "$recorded recorded, no SCGKEG htb root on $iface yet"
    fi
}

check_service() {
    # A missing supervisor is a warning, never a failure: no PID file, no
    # heartbeat and no lock is ambiguous: the supervisor may never have
    # started, or it may have died cleanly (its EXIT trap removes all
    # three), and a fresh install has no supervisor before first boot.
    svc_pid=$(scgkeg_service_pid 2>/dev/null || true)
    if [ -n "$svc_pid" ]; then
        svc_threshold=$(scgkeg_service_stale_threshold 2>/dev/null || true)
        [ -n "$svc_threshold" ] || svc_threshold=180
        if [ -f "$SCGKEG_RUN_DIR/service.heartbeat" ]; then
            svc_age=$(scgkeg_service_heartbeat_age 2>/dev/null || true)
            if [ -n "$svc_age" ]; then
                if [ "$svc_age" -le "$svc_threshold" ] 2>/dev/null; then
                    ok service "running (pid $svc_pid, heartbeat ${svc_age}s ago)"
                    else
                    bad service "pid $svc_pid alive but heartbeat stale (${svc_age}s old)"
                fi
            elif [ -z "$(scgkeg_now 2>/dev/null || true)" ]; then
                warn service "cannot read clock; liveness unknown"
            else
                warn service "running but heartbeat unreadable (pid $svc_pid)"
            fi
        else
            warn service "running but no heartbeat yet (pid $svc_pid)"
        fi
    return
    fi
    if [ -f "$SCGKEG_RUN_DIR/service.pid" ]; then
        svc_dead_pid=$("${SCGKEG_CAT:-cat}" "$SCGKEG_RUN_DIR/service.pid" 2>/dev/null | "${SCGKEG_SED:-sed}" -n '1p')
        case "$svc_dead_pid" in
            ''|*[!0-9]*) bad service "stale pid file (unreadable pid)" ;;
            *)
                if "${SCGKEG_KILL:-kill}" -0 "$svc_dead_pid" 2>/dev/null; then
                    bad service "pid $svc_dead_pid is not the supervisor (stale pid file)"
                    else
                    bad service "pid $svc_dead_pid is dead (stale pid file)"
                fi
            ;;
        esac
    return
    fi
    if [ -f "$SCGKEG_RUN_DIR/service.heartbeat" ]; then
        svc_threshold=$(scgkeg_service_stale_threshold 2>/dev/null || true)
        [ -n "$svc_threshold" ] || svc_threshold=180
        svc_age=$(scgkeg_service_heartbeat_age 2>/dev/null || true)
        if [ -n "$svc_age" ] && [ "$svc_age" -le "$svc_threshold" ] 2>/dev/null; then
            warn service "heartbeat is fresh but no pid file; cannot verify which process is the supervisor"
            return
        fi
        if [ -z "$svc_age" ] && [ -z "$(scgkeg_now 2>/dev/null || true)" ]; then
            warn service "cannot read clock; liveness unknown"
            return
        fi
    fi
    if [ -d "$SCGKEG_LOCK_DIR" ]; then
        svc_threshold=$(scgkeg_service_stale_threshold 2>/dev/null || true)
        [ -n "$svc_threshold" ] || svc_threshold=180
        svc_minutes=$((svc_threshold / 60))
        [ "$svc_minutes" -lt 2 ] && svc_minutes=2
        svc_log_recent=0
        if [ -f "$SCGKEG_LOG_FILE" ] && command -v find >/dev/null 2>&1; then
            if find "$SCGKEG_LOG_FILE" -maxdepth 0 -mmin "-$svc_minutes" >/dev/null 2>&1; then
                svc_log_recent=1
            fi
        fi
        if [ "$svc_log_recent" = "1" ]; then
            warn service "may be running (pre-heartbeat build)"
            else
            warn service "lock present but no supervisor pid file; state unclear"
        fi
        return
    fi
    warn service "not running (no pid file, no lock)"
}

check_state() {
    if [ -w "$SCGKEG_DATA_DIR" ]; then ok state-dir "$SCGKEG_STATE_DIR is writable"; else bad state-dir "$SCGKEG_STATE_DIR is not writable"; fi
    if [ -f "$SCGKEG_DATA_DIR/qos.error" ]; then
        warn last-error "$("$SCGKEG_CAT" "$SCGKEG_DATA_DIR/qos.error" 2>/dev/null)"
    else
        ok last-error "no recorded QoS error"
    fi
    devices=0
    [ -f "$SCGKEG_DATA_DIR/devices.conf" ] && devices=$("$SCGKEG_WC" -l < "$SCGKEG_DATA_DIR/devices.conf" 2>/dev/null | "$SCGKEG_TR" -d ' ')
    ok devices "${devices:-0} record(s)"
    size=$("$SCGKEG_WC" -c < "$SCGKEG_LOG_FILE" 2>/dev/null | "$SCGKEG_TR" -d ' ')
    ok log "service log ${size:-0} bytes"
    # Today's errors stay visible even after qos.error was cleared by a later success.
    today=$(scgkeg_epoch_ymd "$(scgkeg_now)" 2>/dev/null || true)
    if [ -n "$today" ] && [ -f "$SCGKEG_LOG_FILE" ]; then
        errs=$("$SCGKEG_GREP" -c "^\[$today [0-9:]*\] ERROR" "$SCGKEG_LOG_FILE" 2>/dev/null)
        if [ "${errs:-0}" -gt 0 ]; then
            warn log-errors "$errs error line(s) in today's log (UTC date); last: $("$SCGKEG_GREP" "^\[$today [0-9:]*\] ERROR" "$SCGKEG_LOG_FILE" 2>/dev/null | tail -n 1 | cut -c1-160)"
        else
            ok log-errors "none today"
        fi
    fi
    if [ -s "$SCGKEG_DATA_DIR/global.up.conf" ] || [ -s "$SCGKEG_DATA_DIR/qos.devices.up" ]; then
        up_iface=$(scgkeg_get_config "$SCGKEG_DATA_DIR/qos.owner.up" iface 2>/dev/null || true)
        [ -n "$up_iface" ] && ok upload "an upload limit is recorded on $up_iface" || warn upload "an upload limit is recorded but no upload owner is saved"
    fi
}

check_ipv6() {
    # Coverage, not presence: for each device with a policy, every known
    # global IPv6 address must have a verified filter at the policy rate.
    # Three states, kept distinct: `ipv6-unsupported` (the capability
    # probe failed — reported by check_tc_ipv6 above, not repeated here),
    # `ipv6-unshaped` (an address exists with no filter), and `ipv6-shaped`
    # (every known address covered). Under Strict Dual-Stack Enforcement
    # an uncovered address on a limited device is a FAILURE, not a
    # warning: the module must never claim a device is fully limited when
    # one protocol is unshaped.
    strict=0
    scgkeg_strict_dual_stack && strict=1
    cov_seen=0
    if [ -n "$iface" ] && [ -f "$SCGKEG_DATA_DIR/device.bind" ]; then
        tmp="$SCGKEG_RUN_DIR/doctor-ipv6.$$"
        : > "$tmp" 2>/dev/null || tmp=/dev/null
        for cov_mac in $("$SCGKEG_AWK" -F'|' '!seen[tolower($2)]++ { print tolower($2) }' "$SCGKEG_DATA_DIR/device.bind" 2>/dev/null); do
            cov_line=$(scgkeg_ipv6_coverage "$iface" "$cov_mac" 2>/dev/null || printf 'unknown|')
            printf '%s|%s\n' "$cov_mac" "$cov_line" >> "$tmp" 2>/dev/null || true
        done
        covered=0; partial=0; unsupported=0; unknown=0
        while IFS='|' read -r cov_mac cov_state cov_addrs; do
            [ -n "$cov_mac" ] || continue
            case "$cov_state" in
                full) covered=$((covered + 1)) ;;
                partial-ipv6)
                    partial=$((partial + 1))
                    if [ "$strict" = "1" ]; then
                        bad ipv6-unshaped "device $cov_mac is only partially limited: no IPv6 filter for $cov_addrs (Strict Dual-Stack Enforcement: a device is never reported as fully limited while one protocol is unshaped)"
                    else
                        warn ipv6-unshaped "device $cov_mac is only partially limited: no IPv6 filter for $cov_addrs"
                    fi
                    ;;
                unsupported)
                    # The address exists and the kernel will not shape it: a
                    # true line, never the "no client with a global IPv6
                    # address seen" OK that used to print here.
                    unsupported=$((unsupported + 1))
                    if [ "$strict" = "1" ]; then
                        bad ipv6-unsupported "device $cov_mac has a global IPv6 address this kernel cannot shape: tc rejects match ip6 filters (ipv6-unsupported), so its IPv6 traffic is unshaped (Strict Dual-Stack Enforcement: a device is never reported as fully limited while one protocol is unshaped)"
                    else
                        warn ipv6-unsupported "device $cov_mac has a global IPv6 address this kernel cannot shape: tc rejects match ip6 filters (ipv6-unsupported), so its IPv6 traffic is unshaped"
                    fi
                    ;;
                unknown)
                    unknown=$((unknown + 1))
                    warn ipv6-unknown "device $cov_mac has a global IPv6 address and its IPv6 coverage could not be determined (the IPv6 probe did not answer), so its IPv6 traffic may be unshaped"
                    ;;
            esac
        done < "$tmp"
        [ "$tmp" != "/dev/null" ] && "$SCGKEG_RM" -f "$tmp" 2>/dev/null
        if [ "$partial" -eq 0 ] && [ "$unsupported" -eq 0 ] && [ "$unknown" -eq 0 ] && [ "$covered" -gt 0 ]; then
            ok ipv6-shaped "every known global IPv6 address of a limited device is shaped (download shares one class with IPv4; upload is policed per protocol)"
        fi
        cov_seen=$((covered + partial + unsupported + unknown))
    fi
    # Clients with no policy at all: their IPv6 traffic is unshaped, and
    # the warning must name them. (A client whose policy covers its IPv6
    # addresses is not listed here — it was counted above.)
    v6=$(scgkeg_ipv6_unshaped 2>/dev/null || true)
    if [ -n "$v6" ] && [ -f "$SCGKEG_DATA_DIR/device.bind" ]; then
        v6=$(printf '%s\n' "$v6" | "$SCGKEG_AWK" -F'|' -v bind="$SCGKEG_DATA_DIR/device.bind" '
            BEGIN { while ((getline line < bind) > 0) { split(line, f, "|"); macs[tolower(f[2])] = 1 } close(bind) }
            !(tolower($1) in macs) { print }' 2>/dev/null || true)
    fi
    if [ -n "$v6" ]; then
        warn ipv6-unshaped "IPv6 traffic is not shaped (limits are IPv4-only): $(printf '%s\n' "$v6" | "$SCGKEG_AWK" -F'|' '{ print $2 }' | "$SCGKEG_TR" '\n' ' ')"
    elif [ "$cov_seen" -gt 0 ]; then
        # Devices with a policy were counted above and the coverage lines say
        # what is true. "No client with a global IPv6 address seen" is only
        # true when there is no v6 client at all, which is a different
        # condition from "there are clients and every address is shaped".
        :
    else
        # A kernel that rejects IPv6 filters cannot shape IPv6 whatever the
        # client list says, and the capability check above already said so:
        # "no client with a global IPv6 address seen" here was a false OK in
        # the same report that warned IPv6 traffic is unshaped.
        cov_rc=0
        if [ -n "$iface" ]; then
            scgkeg_tc_ipv6 "$iface" 2>/dev/null || cov_rc=$?
        else
            cov_rc=2
        fi
        case "$cov_rc" in
            0) ok ipv6 "no client with a global IPv6 address seen (limits are IPv4-only)" ;;
            1) warn ipv6-unsupported "IPv6 traffic is not shaped: this kernel rejects IPv6 filters, so any global IPv6 address a client holds is unshaped (limits are IPv4-only)" ;;
            # rc=2 is a probe that did not answer. Treating that as "nothing
            # to see" printed an OK about clients under the doctor's own
            # unknown-coverage warning.
            *) warn ipv6-unknown "IPv6 coverage was not probed${iface:+ on $iface}: the kernel's answer is unknown, so no client's IPv6 state is confirmed (limits are IPv4-only)" ;;
        esac
    fi
}

check_quotas() {
    conf="$SCGKEG_DATA_DIR/quotas.conf"
    state="$SCGKEG_DATA_DIR/quotas.state"
    [ -f "$conf" ] || { ok quotas "no quotas configured"; return; }
    # UTC, like quotas.sh: the check asks whether today's usage row exists,
    # and "today" there is the UTC day the row is filed under.
    today=$("$SCGKEG_DATE" -u '+%Y-%m-%d' 2>/dev/null || true)
    # shellcheck disable=SC2034 # fields are positional; down/cycle are validated by shape
    while IFS='|' read -r mac period down up action throttle cycle; do
        [ -n "$mac" ] || continue
        if ! scgkeg_valid_mac "$mac"; then
            warn quota-config "malformed quota row for ${mac:-<empty>}"
            continue
        fi
        case "$period" in daily|weekly|monthly) : ;; *) warn quota-config "quota for $mac has unknown period ${period:-<empty>}"; continue ;; esac
        if [ -n "$up" ] && [ "$up" != "0" ]; then
            ok quota-upload "upload allowance for $mac counts policed traffic only (lower bound, no action until the upload offload fix)"
        fi
        # The device's current address, if it is connected.
        ip=""
        if [ -f "$SCGKEG_DATA_DIR/clients.snapshot" ]; then
            ip=$("$SCGKEG_AWK" -F'|' -v m="$mac" 'tolower($2) == m && ($5 == "" || $5 == "ipv4") && $3 == "REACHABLE" { print $1; exit }' "$SCGKEG_DATA_DIR/clients.snapshot" 2>/dev/null)
        fi
        [ -n "$ip" ] || continue
        # Configured but no counters: no class, no upload filter, and no
        # usage row for today. A device that is away has none of these
        # either, so this only fires for a connected device.
        has_class=0; has_filter=0; has_row=0
        if [ -f "$SCGKEG_DATA_DIR/qos.devices" ]; then
            "$SCGKEG_AWK" -F'|' -v ip="$ip" '$1 == ip { f = 1 } END { exit !f }' "$SCGKEG_DATA_DIR/qos.devices" 2>/dev/null && has_class=1
        fi
        if [ -f "$SCGKEG_DATA_DIR/qos.devices.up" ]; then
            "$SCGKEG_AWK" -F'|' -v ip="$ip" '$1 == ip { f = 1 } END { exit !f }' "$SCGKEG_DATA_DIR/qos.devices.up" 2>/dev/null && has_filter=1
        fi
        if [ -f "$SCGKEG_DATA_DIR/analytics.devices" ] && [ -n "$today" ]; then
            "$SCGKEG_AWK" -F'|' -v d="$today" -v m="$mac" '$1 == d && $2 == m { f = 1 } END { exit !f }' "$SCGKEG_DATA_DIR/analytics.devices" 2>/dev/null && has_row=1
        fi
        if [ "$has_class" = "0" ] && [ "$has_filter" = "0" ] && [ "$has_row" = "0" ]; then
            warn quota-no-counters "quota for $mac ($ip) is configured but the device has no counting class/filter and no usage recorded — the quota cannot count"
            continue
        fi
        # An active action whose live class does not carry the action rate.
        # A running timer that is more restrictive owns the rate this
        # cycle, so it is not a mismatch.
        if [ -f "$state" ]; then
            active=$("$SCGKEG_AWK" -F'|' -v m="$mac" '$1 == m { print $2; exit }' "$state" 2>/dev/null)
            if [ "$active" = "1" ]; then
                action_rate=""
                case "$action" in throttle) action_rate=$throttle ;; soft-block) action_rate=1 ;; esac
                live=""; classid=""; iface=""
                if [ -f "$SCGKEG_DATA_DIR/qos.devices" ]; then
                    rec=$("$SCGKEG_AWK" -F'|' -v ip="$ip" '$1 == ip { print $3 "|" $4; exit }' "$SCGKEG_DATA_DIR/qos.devices" 2>/dev/null)
                    classid=${rec%%|*}; iface=${rec##*|}
                fi
                if [ -n "$classid" ] && [ -n "$iface" ]; then
                    live=$("$SCGKEG_TC" class show dev "$iface" 2>/dev/null | "$SCGKEG_AWK" -v c="$classid" '$3 == c { for (i = 1; i <= NF; i++) if ($i == "rate") { sub(/Kbit$/, "", $(i + 1)); print $(i + 1); exit } }')
                fi
                timer_running=0
                if [ -f "$SCGKEG_DATA_DIR/timers.conf" ]; then
                    now=$(scgkeg_now)
                    "$SCGKEG_AWK" -F'|' -v k="$ip" -v now="$now" '$1 == "device" && $2 == k && $3 + 0 > now + 0 { f = 1 } END { exit !f }' "$SCGKEG_DATA_DIR/timers.conf" 2>/dev/null && timer_running=1
                fi
                if [ "$timer_running" = "0" ] && [ -n "$action_rate" ] && [ "$live" != "$action_rate" ]; then
                    warn quota-action-not-live "quota action for $mac ($ip) is recorded active at ${action_rate}kbit/s but the live class carries ${live:-none} — the next quota tick re-asserts it"
                fi
            fi
        fi
    done < "$conf"
}

check_offload() {
    if [ -f "$ROOTDIR/scripts/offload.sh" ]; then
        if scgkeg_run "$ROOTDIR/scripts/offload.sh" restart-needed >/dev/null 2>&1; then
            warn offload-restart "IPA offload was enabled in the kernel log after tether_offload_disabled was set to 1 — restart hotspot and run proof.sh; the Measure verdict is the only confirmation"
        else
            ok offload-confirmed "no — software cannot confirm; run proof.sh (the Measure verdict is the only confirmation)"
        fi
    fi
}

check_probe() {
    # Per-device caps only (audit 3.2): the device probe writes its own state
    # file and never offload.probe, so this branch has to come first or the
    # states are never shown (defect a). Only a missing node is a fault.
    if [ ! -s "$SCGKEG_DATA_DIR/global.up.conf" ] && [ -s "$SCGKEG_DATA_DIR/qos.devices.up" ]; then
        if [ ! -s "$SCGKEG_DATA_DIR/offload.probe.devices" ]; then
            ok upload-probe "per-device caps only — not measured yet; run a speed test on the device, then re-probe"
            return
        fi
        while IFS='|' read -r _dv_addr _dv_prio _dv_kbps _dv_b _dv_p _dv_d _dv_state _dv_ts; do
            [ -n "$_dv_addr" ] || continue
            case "$_dv_state" in
                limiting) ok upload-probe-device "${_dv_addr} — ${_dv_kbps} kbit/s — limiting (${_dv_d} of ${_dv_p} seen packets dropped)" ;;
                not-limiting) ok upload-probe-device "${_dv_addr} — ${_dv_kbps} kbit/s — traffic flowing, no drops in the last window" ;;
                idle) ok upload-probe-device "${_dv_addr} — ${_dv_kbps} kbit/s — no traffic in the last window, nothing to judge yet" ;;
                missing) warn upload-probe-device "${_dv_addr} — ${_dv_kbps} kbit/s recorded but no police node at pref ${_dv_prio}; re-apply the device limit" ;;
                *) ok upload-probe-device "${_dv_addr} — counters unreadable or reset mid-window, nothing judged" ;;
            esac
        done < "$SCGKEG_DATA_DIR/offload.probe.devices"
        return
    fi
    if [ ! -f "$SCGKEG_DATA_DIR/offload.probe" ]; then
        ok upload-probe "no probe result yet — run: doctor.sh probe-upload (or: sh scripts/datapath_probe.sh probe)"
        return
    fi
    verdict=$(scgkeg_get_config "$SCGKEG_DATA_DIR/offload.probe" verdict 2>/dev/null)
    fraction=$(scgkeg_get_config "$SCGKEG_DATA_DIR/offload.probe" fraction_percent 2>/dev/null)
    pref=$(scgkeg_get_config "$SCGKEG_DATA_DIR/offload.probe" pref 2>/dev/null)
    kbps=$(scgkeg_get_config "$SCGKEG_DATA_DIR/offload.probe" configured_kbps 2>/dev/null)
    police=$(scgkeg_get_config "$SCGKEG_DATA_DIR/offload.probe" police_bytes 2>/dev/null)
    tx=$(scgkeg_get_config "$SCGKEG_DATA_DIR/offload.probe" iface_rx_bytes 2>/dev/null)
    reason=$(scgkeg_get_config "$SCGKEG_DATA_DIR/offload.probe" reason 2>/dev/null)
    dropped=$(scgkeg_get_config "$SCGKEG_DATA_DIR/offload.probe" police_dropped 2>/dev/null)
    pkts=$(scgkeg_get_config "$SCGKEG_DATA_DIR/offload.probe" police_pkts 2>/dev/null)
    # With no upload limit installed the last verdict is history, not
    # the current state — say so instead of presenting it as current.
    if [ ! -s "$SCGKEG_DATA_DIR/global.up.conf" ] && [ ! -s "$SCGKEG_DATA_DIR/qos.devices.up" ]; then
        ok upload-probe "no upload limit installed — last probe verdict was ${verdict:-<none>} (historical)"
        return
    fi
    # A verdict for another policy (rate/iface/pref changed since the
    # probe ran) is stale: the supervisor re-probes, but until it does
    # the doctor must not present the old verdict as current. The
    # interface is the detected hotspot interface (check_interface ran
    # first), falling back to the upload owner record — the same order
    # the probe itself resolves it, so a per-device-only policy (which
    # writes no owner record) still matches.
    probe_iface="$iface"
    if [ -z "$probe_iface" ]; then
        probe_iface=$(scgkeg_get_config "$SCGKEG_DATA_DIR/qos.owner.up" iface 2>/dev/null || true)
    fi
    probe_sig=$(scgkeg_get_config "$SCGKEG_DATA_DIR/offload.probe" signature 2>/dev/null || true)
    if [ -n "$probe_sig" ] && [ "$probe_sig" != "$(scgkeg_probe_signature "$probe_iface")" ]; then
        warn upload-probe "stale probe result (the policy changed since the probe ran) — re-probe pending; the last verdict (${verdict:-<none>}) is not for the current policy"
        return
    fi
    case "$kbps" in
        ''|none) kbps_text="no global limit (per-device only)" ;;
        *) kbps_text="configured ${kbps} kbit/s" ;;
    esac
    case "$verdict" in
        enforced)
            if [ -n "$reason" ]; then _reason_text=" (${reason})"; else _reason_text=""; fi
            if [ -n "$dropped" ] && [ "$dropped" -gt 0 ] 2>/dev/null; then
                _let_through=$(scgkeg_let_through "${police:-0}" "$dropped" "${pkts:-0}")
                ok upload-probe "enforced${_reason_text} — ${kbps_text}; offered ${police:-?} B, let-through ≈ ${_let_through:-?} B (${dropped} packets dropped, pref ${pref:-?})"
            else
                ok upload-probe "enforced${_reason_text} — ${kbps_text}; the police sees ${fraction:-?}% of the upload (pref ${pref:-?})"
            fi
            ;;
        bypassed|partial) warn upload-probe "$verdict — ${kbps_text} — NOT enforced: the police saw only ${fraction:-?}% of the upload (police +${police:-?} B of interface +${tx:-?} B, pref ${pref:-?}); the police stays installed and caps only the non-offloaded residue" ;;
        inconclusive) ok upload-probe "inconclusive — ${reason:-not enough traffic to judge}; run a client speed test, then re-probe" ;;
        *) warn upload-probe "unrecognised probe verdict: ${verdict:-<empty>}" ;;
    esac
}

check_env() {
    # The recorded environment (C-C1): measure once when there is no
    # record yet, then report the recorded facts — never bare uname or
    # getprop (audit 3.2). The interface is known by now, so the record
    # also carries that interface's MTU when it is first measured.
    if [ ! -f "$SCGKEG_ENVIRONMENT_FILE" ]; then
        scgkeg_run "$ROOTDIR/scripts/discovery.sh" detect "$iface" >/dev/null 2>&1 || true
    fi
    ok kernel "$(env_value kernel_release) (GKI: $(env_value kernel_gki))"
    ok android "$(env_value android_release) / sdk $(env_value sdk)"
    ok soc "$(env_value soc) (sources: $(env_value soc_sources); agree: $(env_value soc_agree))"
    ok wifi-driver "$(env_value wifi_driver) / $(env_value wifi_chipset) (sources: $(env_value wifi_driver_sources))"
    ok root-manager "$(env_value root_manager) $(env_value root_manager_version)"
    ok tc "$(env_value tc_path) $(env_value tc_version_raw) (kind: $(env_value tc_kind))"
    ok pagesize "$(env_value pagesize)"
    if command -v getenforce >/dev/null 2>&1; then ok selinux "$(getenforce 2>/dev/null)"; fi
    kernel_ver=$("$SCGKEG_UNAME" -r 2>/dev/null || true)
    ok kernel "${kernel_ver:-<unknown>}"
    if command -v getenforce >/dev/null 2>&1; then ok selinux "$(getenforce 2>/dev/null)"; fi
    release=$("$SCGKEG_GETPROP" ro.build.version.release 2>/dev/null || true)
    sdk=$("$SCGKEG_GETPROP" ro.build.version.sdk 2>/dev/null || true)
    ok android "${release:-<unknown>} / sdk ${sdk:-<unknown>}"
}

# The connectivity test (V2-N4) is the rollback's second trigger. A phone
# whose ping cannot run degrades to kernel-verification-only rollback,
# which must be visible, not silent — so this is a FAIL, not a warning.
check_connectivity() {
    if probe_out=$(scgkeg_run "$ROOTDIR/scripts/connectivity.sh" probe 2>&1); then
        ok connectivity-test "$probe_out"
    else
        bad connectivity-test "$probe_out — applies still work, but only kernel-verification rollback can fire; fix ping before relying on connectivity-triggered rollback"
    fi
}

# A past rollback is information, not a fault: the module working as
# designed. It is a warning so it stays visible without failing the run.
check_rollback() {
    rollback_log="$SCGKEG_DATA_DIR/qos.rollback.log"
    if [ -s "$rollback_log" ]; then
        last=$("$SCGKEG_TAIL" -n 1 "$rollback_log" 2>/dev/null | "$SCGKEG_CUT" -c1-200)
        # The last field is 1 (full), partial, or 0 (failed). A partial
        # restore is not a failure and it is not a full restore: it gets
        # its own line, in words, naming what could not be put back.
        last_state=$("$SCGKEG_TAIL" -n 1 "$rollback_log" 2>/dev/null | "$SCGKEG_AWK" -F'|' 'END { print $NF }')
        last_iface=$("$SCGKEG_TAIL" -n 1 "$rollback_log" 2>/dev/null | "$SCGKEG_AWK" -F'|' '{ print $3 }')
        last_reason=$("$SCGKEG_TAIL" -n 1 "$rollback_log" 2>/dev/null | "$SCGKEG_AWK" -F'|' '{ print $6 }')
        # Field 6 can carry two lists: the IPv6 coverage gaps and the policy
        # rows the rollback could not verify. Splitting one on top of the
        # other swallowed the partial list, so each is taken out on its own.
        partial_list=$(printf '%s' "$last_reason" | "$SCGKEG_AWK" '{ n = index($0, "; partial: "); if (!n) exit; s = substr($0, n + 11); m = index(s, "; unverified: "); if (m) s = substr(s, 1, m - 1); print s }')
        unverified_list=$(printf '%s' "$last_reason" | "$SCGKEG_AWK" '{ n = index($0, "; unverified: "); if (n) print substr($0, n + 14) }')
        rb_partial_lines=0
        if [ "$last_state" = "partial" ]; then
            # Entries are separated by ", "; the comma inside "(upload,v6)"
            # belongs to the entry, so a plain tr would split it in half.
            for rb_entry in $(printf '%s\n' "$partial_list" | "$SCGKEG_AWK" -F', ' '{ for (i = 1; i <= NF; i++) print $i }'); do
                [ -n "$rb_entry" ] || continue
                rb_partial_lines=$((rb_partial_lines + 1))
                [ "$rb_partial_lines" -le 3 ] || continue
                # mksh requires the literal parentheses escaped here.
                rb_ip=${rb_entry%%\(*}
                rb_why=${rb_entry#*\(}; rb_why=${rb_why%\)}
                case "$rb_why" in
                    upload,iface-missing:*)
                        rb_if=${rb_why#upload,iface-missing:}
                        if [ "$rb_ip" = "global" ]; then
                            warn rollback-partial "the last rollback could not verify the global upload limit: it was recorded on $rb_if, which no longer exists. The upload limit is unconfirmed until the hotspot comes back"
                        else
                            warn rollback-partial "the last rollback could not verify the upload limit recorded for $rb_ip: it was recorded on $rb_if, which no longer exists. That device's upload limit is unconfirmed until it connects again"
                        fi
                        ;;
                    download,v6)
                        if [ "$rb_ip" = "global" ]; then
                            warn rollback-partial "the last rollback kept the IPv4 limits but could not reinstall the global IPv6 download filter (this kernel rejected an IPv6 filter). The IPv4 limit is active; IPv6 download is not limited"
                        else
                            warn rollback-partial "the last rollback kept the IPv4 limits but could not reinstall the IPv6 download filter for $rb_ip (this kernel rejected an IPv6 filter). The IPv4 limit is active; IPv6 download from that device is not limited"
                        fi
                        ;;
                    upload,v6)
                        if [ "$rb_ip" = "global" ]; then
                            warn rollback-partial "the last rollback kept the IPv4 limits but could not reinstall the global IPv6 upload filter (this kernel rejected an IPv6 filter). The IPv4 limit is active; IPv6 upload is not limited"
                        else
                            warn rollback-partial "the last rollback kept the IPv4 limits but could not reinstall the IPv6 upload filter for $rb_ip (this kernel rejected an IPv6 filter). The IPv4 limit is active; IPv6 upload from that device is not limited"
                        fi
                        ;;
                    *)
                        warn rollback-partial "the last rollback restored the IPv4 rules but could not restore everything: $rb_entry"
                        ;;
                esac
            done
            [ "$rb_partial_lines" -gt 0 ] || warn rollback-partial "the last rollback restored the IPv4 rules but reported partial coverage: ${last:-unreadable}"
        elif [ "$last_state" = "kept" ]; then
            # The kernel kept the rules it holds, so a limit is in place even
            # though the previous policy could not be restored.
            warn rollback-kept "the last rollback could not restore the previous policy on ${last_iface:-the interface}; the kernel kept the rules it holds and nothing was removed (the kernel-rules line above says which directions are in place)"
        elif [ "$last_state" = "none-in-place" ]; then
            warn rollback-none-in-place "the last rollback left no limit in place on ${last_iface:-the interface}: nothing was restored and nothing was removed, and the next tick re-applies the previous policy"
        elif [ "$last_state" = "unconfirmed" ]; then
            warn rollback-unconfirmed "the last rollback could not restore the previous policy on ${last_iface:-the interface} and could not read the kernel's own rules either; nothing was removed and the limit is unconfirmed"
        elif [ "$last_state" = "removed" ]; then
            warn rollback-removed "the last rollback removed the limit on ${last_iface:-the interface} to keep the connection working; the previous policy is still recorded and the next tick retries the restore"
        fi
        # A policy row the rollback could not verify is named whatever the
        # outcome: the kernel's own rules decided what stayed.
        if [ -n "$unverified_list" ]; then
            if [ "$last_state" = "removed" ]; then
                warn rollback-unverified "the last rollback removed the limit on ${last_iface:-the interface} because the connection was failing; these policy rows could not be verified: $(printf '%s' "$unverified_list" | "$SCGKEG_SED" 's/,/, /g')"
            else
                warn rollback-unverified "the last rollback could not verify these policy rows: $(printf '%s' "$unverified_list" | "$SCGKEG_SED" 's/,/, /g'); the kernel's own rules decided what stayed and no file caused a removal"
            fi
        fi
        warn rollback-log "last rollback: ${last:-unreadable}"
    else
        ok rollback-log "no rollback recorded"
    fi
}

# What the kernel holds right now, in one word, from the same reader the
# rollback uses (qos_engine.sh kernel-state). There is exactly one
# implementation of that verdict in the repo: if this and the rollback
# could disagree, the line would be worse than no line.
check_kernel_rules() {
    kr_iface=$(scgkeg_get_config "$SCGKEG_DATA_DIR/qos.owner" iface 2>/dev/null || true)
    kr_out=$("$SCGKEG_SH" "$ROOTDIR/scripts/qos_engine.sh" kernel-state "$kr_iface" 2>/dev/null || true)
    kr_state=${kr_out%% *}
    kr_up=$(printf '%s' "$kr_out" | "$SCGKEG_SED" -n 's/.*upload=\([a-z-]*\).*/\1/p')
    kr_down=$(printf '%s' "$kr_out" | "$SCGKEG_SED" -n 's/.*download=\([a-z-]*\).*/\1/p')
    kr_phrase() {
        case "$1" in
            in-place) printf 'in place' ;;
            not-in-place) printf 'not in place' ;;
            unknown) printf 'unconfirmed (the kernel could not be read)' ;;
            broken) printf 'present at a rate the kernel cannot honour' ;;
            *) printf 'unknown' ;;
        esac
    }
    case "$kr_state" in
        kept) ok kernel-rules "the kernel holds this module's rules: upload limit is $(kr_phrase "$kr_up"), download limit is $(kr_phrase "$kr_down")" ;;
        none) warn kernel-rules "the kernel holds no rule of this module: upload limit is not in place, download limit is not in place" ;;
        broken) bad kernel-rules "the kernel holds rules this module owns that it cannot honour: upload limit is $(kr_phrase "$kr_up"), download limit is $(kr_phrase "$kr_down"); leaving them would break the connection" ;;
        unknown) warn kernel-rules "at least one rate could not be read: upload limit is $(kr_phrase "$kr_up"), download limit is $(kr_phrase "$kr_down"); nothing will be removed over an unreadable value" ;;
        *) warn kernel-rules "the kernel's rules could not be read: ${kr_out:-no answer}" ;;
    esac
}

# A snapshot older than the newest policy file means an apply happened
# without snapshotting (old code ran, or the snapshot was never taken):
# the next rollback would restore a stale policy. The grace window is
# generous on purpose — one apply can span a few seconds, and the
# snapshot is written at its start while the policy file is written at
# its end — so only a real gap warns.
check_snapshot() {
    snap="$SCGKEG_DATA_DIR/qos.snapshot"
    [ -f "$snap" ] || { ok snapshot "no pre-apply snapshot on disk"; return; }
    epoch=$(scgkeg_get_config "$snap" epoch 2>/dev/null || true)
    newest=0
    for snap_file in global.conf global.up.conf; do
        snap_ts=$(scgkeg_get_config "$SCGKEG_DATA_DIR/$snap_file" TS 2>/dev/null || true)
        case "$snap_ts" in
            ''|*[!0-9]*) ;;
            *) [ "$snap_ts" -gt "$newest" ] 2>/dev/null && newest="$snap_ts" ;;
        esac
    done
    if [ -n "$epoch" ] && [ "$newest" -gt "$((epoch + 300))" ] 2>/dev/null; then
        warn snapshot "stale: a policy file is newer (TS $newest) than the snapshot (epoch $epoch); an apply ran without snapshotting"
    else
        ok snapshot "present, epoch ${epoch:-unknown}"
    fi
}

# The portal is the one part of the module that can be "installed and fine"
# while every device that joins is blocked, so the doctor reports what the
# gate actually is: the state it recorded, whether its server is still up,
# and whether a one-client trial it armed can still admit anyone.
check_portal() {
    if [ "$(scgkeg_get_config "$SCGKEG_CONFIG_DIR/settings.conf" portal 2>/dev/null)" != "1" ]; then
        ok portal-off "off in settings.conf: nothing is intercepted and the hotspot is unchanged"
        return 0
    fi
    pv_line=$("$SCGKEG_SH" "$ROOTDIR/scripts/portal.sh" status 2>/dev/null || true)
    pv_pad=" $pv_line"
    pv_word() {
        printf '%s\n' "$pv_pad" | "$SCGKEG_SED" -n "s/.* $1=\([^ ]*\).*/\1/p"
    }
    pv_state=$(pv_word state)
    pv_err=$("$SCGKEG_CAT" "$SCGKEG_DATA_DIR/portal.error" 2>/dev/null || true)
    case "$pv_state" in
        armed | degraded | preview) ;;
        *)
            # A portal that has never armed is normal; one that refused to arm
            # is not, and the step it refused at is the whole diagnosis.
            if [ -n "$pv_err" ]; then
                warn portal "not armed (state=${pv_state:-unknown}); the last arming attempt failed at $pv_err"
            else
                ok portal "not armed (state=${pv_state:-unknown})"
            fi
            return 0
            ;;
    esac
    pv_srv=$(pv_word server)
    pv_probe=$(pv_word probe)
    pv_clients=$(pv_word clients)
    if [ "$pv_srv" = dead ]; then
        bad portal "state is $pv_state but the local portal server is not running: no device can complete the portal"
        return 0
    fi
    # A trial is the one arming that admits a single device. A trial whose
    # rule is gone, or that was armed against a MAC that is no longer the
    # receipt, fails silently from the client's side, so it is checked here.
    pv_trial=$("$SCGKEG_SH" "$ROOTDIR/scripts/portal.sh" trial-report 2>/dev/null || true)
    pv_tfield() {
        printf '%s\n' "$pv_trial" | "$SCGKEG_SED" -n "s/^$1=//p"
    }
    # Guard on the trial record, not on "armed": armed now means the live rules
    # were found, so guarding on it made the missing-rule warning unreachable.
    if [ -n "$(pv_tfield trial_mac)" ] && [ "$(pv_tfield trial_mac)" != none ]; then
        if [ "$(pv_tfield trial_rule)" = absent ]; then
            bad portal "a one-client trial is armed but its rule is not in the kernel: the device it was armed for cannot be admitted (state $pv_state)"
            return 0
        fi
        if [ "$(pv_tfield trial_mac_matches_receipt)" = no ]; then
            warn portal "a one-client trial is armed against a MAC that is not the current receipt: the device opening the portal now will not be admitted (state $pv_state)"
            return 0
        fi
    fi
    if [ "$pv_probe" = failing ]; then
        warn portal "state is $pv_state and the server is running, but its local probe is failing: the gate may be blocking devices"
        return 0
    fi
    if [ "$pv_state" = preview ]; then
        # The shipped build arms into preview, so this is the line that says a
        # switched-on portal is not enforcing anything yet.
        ok portal "preview only: the page is served on $(pv_word gateway) and nothing is intercepted, so no device is blocked by this build; $pv_clients client(s) on record"
        return 0
    fi
    ok portal "state is $pv_state, the server is running, the probe is ${pv_probe:-unknown}, $pv_clients client(s) on record"
}

# One recorded environment value (C-C1), or empty when there is no record.
env_value() { scgkeg_get_config "$SCGKEG_ENVIRONMENT_FILE" "$1" 2>/dev/null; }

printf 'SCGKEG doctor — module %s\n' "$ROOTDIR"
printf 'State: %s\n\n' "$SCGKEG_STATE_DIR"
check_root
check_files
check_file_modes
check_state_modes
check_tools
check_tc
check_bundled_tc
check_interface
check_ingress
check_tc_ipv6
check_filter_duplicates
check_orphan
check_qdisc
check_fq_codel
check_policy
check_quotas
check_offload
check_probe
check_ipv6
check_service
check_state
check_connectivity
check_kernel_rules
check_rollback
check_snapshot
check_portal
check_env

printf '\nResult: %s failure(s), %s warning(s)\n' "$FAILS" "$WARNS"
[ "$FAILS" -eq 0 ] || exit 1
exit 0
