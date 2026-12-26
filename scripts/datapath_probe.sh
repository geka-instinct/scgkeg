#!/system/bin/sh
# SCGKEG — upload capability probe (U1, Phase 1: Universal Discovery Engine)
# Author: GEKA (@GEKA_EP)
# Channel: https://t.me/SCGKEG
#
#   datapath_probe.sh probe [PREF] [WINDOW]
#                         measure whether the installed upload police
#                         actually sees the client upload, and record the
#                         verdict in data/offload.probe
#   datapath_probe.sh auto
#                         supervisor entry: run the probe once when it is
#                         due (an upload limit exists, a client is
#                         connected, no conclusive verdict for the current
#                         policy yet). Quiet when not due; never fails.
#   datapath_probe.sh due [IFACE] [PREF]
#                         print why a measurement is due, or nothing when it
#                         is not (read-only; the decision auto_cmd acts on)
#   datapath_probe.sh show
#                         print the last recorded probe result
#
# Passive only: it compares counters over a window (default 30 s, one
# supervisor tick) while real client traffic flows. It installs nothing,
# generates no traffic (the phone's own upload leaves via the upstream
# interface and never crosses the hotspot ingress police — it would test
# the wrong path), and never blocks an apply: the supervisor runs it in
# the background.
#
#   A = delta of the installed police Sent bytes
#       (tc -s filter show dev IF ingress, at the pref of the installed
#       police — the pref is an INPUT, read from the command line, from
#       data/offload.pref (written by the pref-1 attempt, U5), or from
#       the installed default SCGKEG_INGRESS_GLOBAL_PRIO; never assumed
#       from the SoC or the Android version)
#   B = delta of the hotspot interface RX bytes (ip -s link show dev IF,
#       falling back to /sys/class/net/IF/statistics/rx_bytes)
#   C = delta of upstream egress Sent (tc -s qdisc show dev UPSTREAM,
#       optional — tells whether traffic reaches the upstream egress)
#   D = delta of the police dropped packets (sanity: grows when the
#       police is actually limiting)
#
# Direction note (RX, not TX): client upload arrives on the hotspot
# interface as RX; TX is the download direction (phone -> client), so
# comparing the police Sent to TX measures upload against download and
# reports a working limit as "bypassed" whenever a download runs. B is
# therefore the RX delta. Caveat: on devices with hardware offload
# (e.g. Qualcomm IPA) the interface RX counter may not count offloaded
# bytes, so the probe can still return inconclusive or a wrong verdict
# there; an independent reference (e.g. client-measured speed) is a
# future improvement, not part of this probe.
#
# Verdicts (architecture doc §7; the thresholds are the contract):
#   enforced    A >= 0.8 x B — the police sees ~all upload
#   bypassed    A < 0.5 x B — most upload never reaches the police
#   partial     0.5 x B <= A < 0.8 x B — report the fraction, never claim
#               enforcement
#   inconclusive B too small (idle), or a counter reset mid-window
#               (interface restarted) — discard the window, never claim a
#               verdict from an empty window
#
# Exit codes of `probe`: 0 enforced, 1 bypassed or partial, 2
# inconclusive or nothing to probe. `auto` always exits 0. `show`
# always exits 0.
#
# Placement note: the architecture doc puts this at
# scripts/discovery/datapath_probe.sh. It lives flat in scripts/ for now
# because CI checks scripts/*.sh (build.yml) and the lint globs do not
# recurse into subdirectories — a file under scripts/discovery/ would
# silently skip the syntax check and ShellCheck in CI. Move it to
# scripts/discovery/ when the workflow is updated to cover
# subdirectories. The contract (verdicts, state file, commands) is what
# is binding, not the directory.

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
    printf 'datapath_probe.sh: common.sh is missing\n' >&2
    exit 1
fi
# shellcheck disable=SC1090
. "$COMMON" || exit 1
umask 077
scgkeg_init_state || exit 1

PROBE_FILE="$SCGKEG_DATA_DIR/offload.probe"
PREF_FILE="$SCGKEG_DATA_DIR/offload.pref"
DEVICE_UP_FILE="$SCGKEG_DATA_DIR/qos.devices.up"
# Per-device caps get a state report of their own (audit 3.2), never a
# verdict: a single device's police has no denominator to be a fraction of.
DEVICE_PROBE_FILE="$SCGKEG_DATA_DIR/offload.probe.devices"
RUNNING_FILE="$SCGKEG_RUN_DIR/offload.probe.running"
# No verdict from a window that saw less than this much interface RX.
# Same constant as proof.sh's no-traffic line.
MIN_TRAFFIC_BYTES=20000
# How often the supervisor may re-probe per-device caps, and the window it
# measures. Long on purpose: each run rewrites the state file.
DEVICE_PROBE_SECONDS=600
DEVICE_PROBE_WINDOW=10
# An inconclusive result is retried at most this often by the supervisor.
AUTO_RETRY_SECONDS=300
# How long a conclusive verdict stays trusted. The signature only changes when
# the policy does; the offload path can come back without the policy moving at
# all - the IPA driver can put hotspot traffic back on the hardware path when
# the hotspot restarts - so a verdict with no age would keep reporting
# "enforced" long after it stopped being true. Six hours is a supervisor cycle
# count nobody notices and shorter than any plausible "it has been fine all
# week" belief.
PROBE_MAX_AGE=21600

probe_cleanup_marker() {
    "$SCGKEG_RM" -f "$RUNNING_FILE" 2>/dev/null || true
}

# True when another probe process is running right now (the marker file
# holds a live pid); prints that pid. A stale marker is removed and
# counts as not running.
probe_running() {
    [ -f "$RUNNING_FILE" ] || return 1
    _pr_holder=$(scgkeg_trim "$("$SCGKEG_CAT" "$RUNNING_FILE" 2>/dev/null)")
    if [ -n "$_pr_holder" ] && scgkeg_valid_uint "$_pr_holder" && "$SCGKEG_KILL" -0 "$_pr_holder" 2>/dev/null; then
        printf '%s\n' "$_pr_holder"
        return 0
    fi
    "$SCGKEG_RM" -f "$RUNNING_FILE" 2>/dev/null || true
    return 1
}

probe_soc() {
    _soc_cmd="${SCGKEG_GETPROP:-getprop}"
    _soc_value=$("$_soc_cmd" ro.soc.model 2>/dev/null | "$SCGKEG_SED" -n '1p')
    [ -n "$_soc_value" ] || _soc_value=$("$_soc_cmd" ro.board.platform 2>/dev/null | "$SCGKEG_SED" -n '1p')
    _soc_value=$(scgkeg_trim "$_soc_value")
    [ -n "$_soc_value" ] && printf '%s\n' "$_soc_value" || printf 'unknown\n'
}

# The pref of the installed global upload police, in order: the command
# line, data/offload.pref (written by the pref-1 attempt, U5), the
# installed default. An invalid value falls through to the next source
# instead of failing the probe.
probe_pref() {
    _pp_arg="${1:-}"
    if scgkeg_valid_uint "$_pp_arg" && [ "$_pp_arg" -ge 1 ] 2>/dev/null && [ "$_pp_arg" -le 65535 ] 2>/dev/null; then
        printf '%s\n' "$_pp_arg"
        return 0
    fi
    if [ -f "$PREF_FILE" ]; then
        _pp_file=$(scgkeg_get_config "$PREF_FILE" PREF 2>/dev/null || true)
        if scgkeg_valid_uint "$_pp_file" && [ "$_pp_file" -ge 1 ] 2>/dev/null && [ "$_pp_file" -le 65535 ] 2>/dev/null; then
            printf '%s\n' "$_pp_file"
            return 0
        fi
    fi
    printf '%s\n' "$SCGKEG_INGRESS_GLOBAL_PRIO"
}

probe_iface() {
    _pi_iface=$(scgkeg_run "$ROOTDIR/scripts/hotspot.sh" detect 2>/dev/null | "$SCGKEG_SED" -n '1p')
    if scgkeg_iface_exists "$_pi_iface"; then printf '%s\n' "$_pi_iface"; return 0; fi
    if [ -f "$SCGKEG_DATA_DIR/qos.owner.up" ]; then
        _pi_iface=$(scgkeg_get_config "$SCGKEG_DATA_DIR/qos.owner.up" iface 2>/dev/null || true)
        if scgkeg_iface_exists "$_pi_iface"; then printf '%s\n' "$_pi_iface"; return 0; fi
    fi
    if [ -f "$SCGKEG_RUN_DIR/active_iface" ]; then
        _pi_iface=$(scgkeg_trim "$("$SCGKEG_CAT" "$SCGKEG_RUN_DIR/active_iface" 2>/dev/null)")
        if scgkeg_iface_exists "$_pi_iface"; then printf '%s\n' "$_pi_iface"; return 0; fi
    fi
    return 1
}

probe_upstream() {
    _pu_value=$(scgkeg_run "$ROOTDIR/scripts/hotspot.sh" status 2>/dev/null | "$SCGKEG_SED" -n 's/^Upstream (default route): //p' | "$SCGKEG_SED" -n '1p')
    case "$_pu_value" in ''|'<none>') return 1 ;; esac
    scgkeg_iface_exists "$_pu_value" || return 1
    printf '%s\n' "$_pu_value"
}

upload_limit_exists() {
    [ -f "$SCGKEG_DATA_DIR/global.up.conf" ] && return 0
    [ -s "$SCGKEG_DATA_DIR/qos.devices.up" ] && return 0
    return 1
}

probe_configured_kbps() {
    _ck_value=$(scgkeg_get_config "$SCGKEG_DATA_DIR/global.up.conf" LIMIT_KPS 2>/dev/null || true)
    scgkeg_valid_uint "$_ck_value" && printf '%s\n' "$_ck_value" || printf 'none\n'
}

# What the probe result belongs to: interface, police pref, configured
# global upload rate, number of per-device upload records. The supervisor
# re-probes when this changes; a verdict for another signature is stale.
# One implementation only (audit 3.4): this delegates to
# scgkeg_probe_signature in common.sh, which is also what the supervisor
# and the honesty rendering compute, so the recorded and the compared
# strings cannot drift. $2 is the pref the probe measured; without it the
# installed pref (offload.pref, then the default) is used.
probe_signature() {
    scgkeg_probe_signature "${1:-}" "${2:-}"
}

# "bytes pkts dropped" summed over EVERY police node of one protocol at
# PREF on IFACE (a v4 and a v6 node share the pref by design, and
# duplicates happen when the delete-then-add invariant breaks).
#   police_sample IFACE PREF [PROTO] — PROTO is `ip` (default), `ipv6`,
#   or `any` (both protocols summed). The probe passes `any` when an IPv6
#   node exists at the pref (caveat decision, solution 1: the IPv6
#   traffic is policed by that node, so its Sent belongs in A), else
#   `ip`. Prints nothing and returns 1 when no matching police node at
# that pref carries counters. Reads both tc layouts: real tc prints the
# Sent line under the filter record, the test mock prints it right after
# the filter line.
police_sample() {
    _ps_iface="$1"; _ps_pref="$2"; _ps_proto="${3:-ip}"
    scgkeg_set_ingress_parent "$_ps_iface" 2>/dev/null
    # shellcheck disable=SC2086
    _ps_listing=$(scgkeg_tc -s filter show dev "$_ps_iface" $SCGKEG_INGRESS_PARENT 2>/dev/null | scgkeg_strip_noise)
    [ -n "$_ps_listing" ] || return 1
    printf '%s\n' "$_ps_listing" | "$SCGKEG_AWK" -v want="$_ps_pref" -v want_proto="$_ps_proto" '
        /^filter / { cur = ""; proto = ""; for (i = 1; i <= NF; i++) { if ($i == "pref" || $i == "prio") cur = $(i + 1); if ($i == "protocol") proto = $(i + 1) } }
        $1 == "Sent" && cur == want && (want_proto == "any" || proto == want_proto) {
            d = 0
            for (i = 1; i <= NF; i++) if ($i ~ /dropped/) { dd = $(i + 1); gsub(/[^0-9]/, "", dd); d = dd + 0 }
            bytes += $2; pkts += $4; dropped += d; found = 1 }
        END { if (found) print bytes + 0, pkts + 0, dropped + 0; else exit 1 }'
}

# Number of IPv4 police nodes at PREF on IFACE. The IPv6 catch-all
# (PR #13) sits at the same pref as a separate node by design, so an
# unscoped count reads 2 on a dual-stack interface; the probe measures
# the IPv4 police, so only its nodes are counted here. More than one
# IPv4 node means the delete-then-add invariant broke; police_sample sums every matching node's counters, so the probe keeps working.
police_node_count() {
    _pn_iface="$1"; _pn_pref="$2"
    scgkeg_ingress_police_count "$_pn_iface" "$_pn_pref" ip 2>/dev/null || true
}

# RX bytes of IFACE: `ip -s link`, falling back to the sysfs counter
# when ip -s yields nothing. RX is the upload direction on the hotspot
# interface (client -> phone); TX would be the download direction.
iface_rx_sample() {
    _rx_iface="$1"
    _rx_value=$("$SCGKEG_IP" -s link show dev "$_rx_iface" 2>/dev/null | "$SCGKEG_AWK" '
        $1 == "RX:" { getline; print $1; exit }')
    if ! scgkeg_valid_uint "$_rx_value"; then
        _rx_value=$("$SCGKEG_CAT" "${SCGKEG_SYS_CLASS_NET:-/sys/class/net}/$_rx_iface/statistics/rx_bytes" 2>/dev/null)
    fi
    scgkeg_valid_uint "$_rx_value" || return 1
    printf '%s\n' "$_rx_value"
}

# Total Sent bytes of every qdisc on UPSTREAM. Prints nothing and returns
# 1 when no Sent line is seen at all (no upstream, or tc gave no
# counters); C is optional, so the caller treats that as unavailable,
# never as a failure.
upstream_sample() {
    _up_iface="$1"
    _up_total=$(scgkeg_tc -s qdisc show dev "$_up_iface" 2>/dev/null | scgkeg_strip_noise | "$SCGKEG_AWK" '
        $1 == "Sent" { s += $2; found = 1 }
        END { if (found) print s + 0; else exit 1 }')
    [ -n "$_up_total" ] || return 1
    printf '%s\n' "$_up_total"
}

# One atomic write of the whole result. The content is a single argument
# (scgkeg_atomic_write joins its arguments with spaces, so the newlines
# have to travel inside one argument).
probe_write_state() {
    # $1 verdict, $2 reason, $3 iface, $4 upstream, $5 pref, $6 window,
    # $7 police_bytes, $8 iface_rx_bytes, $9 upstream_bytes,
    # ${10} police_dropped, ${11} police_nodes, ${12} fraction_percent,
    # ${13} soc, ${14} configured_kbps, ${15} ipv6_caveat, ${16} signature,
    # ${17} police_pkts
    _ws_content="verdict=$1
reason=$2
iface=$3
upstream=$4
pref=$5
window=$6
police_bytes=$7
iface_rx_bytes=$8
upstream_bytes=$9
police_dropped=${10}
police_nodes=${11}
fraction_percent=${12}
soc=${13}
configured_kbps=${14}
ipv6_caveat=${15}
signature=${16}
police_pkts=${17}
ts=$(scgkeg_now)"
    scgkeg_atomic_write "$PROBE_FILE" "$_ws_content"
}

# Record an inconclusive verdict. The _pc_* context globals are set by
# probe_cmd before sampling; _pc_a/_pc_b/_pc_c/_pc_d/_pc_fraction hold
# the deltas when they were computed (idle), and stay empty when the
# window never produced numbers (no police, unreadable counters).
probe_inconclusive() {
    probe_write_state inconclusive "$1" "$_pc_iface" "$_pc_upstream" "$_pc_pref" "$_pc_window" \
        "$_pc_a" "$_pc_b" "$_pc_c" "$_pc_d" "$_pc_nodes" "$_pc_fraction" \
        "$_pc_soc" "$_pc_kbps" "$_pc_ipv6" "$_pc_signature"
    scgkeg_log "upload probe: inconclusive — $1"
    printf 'Upload probe: inconclusive — %s\n' "$1"
    printf 'No verdict from this window. Generate client traffic (a speed test on a client), then re-probe.\n'
    return 2
}

# Per-device mode: caps exist per device and there is no global limit, so the
# global pref has nothing to measure (audit 3.2).
devices_mode() {
    [ ! -s "$SCGKEG_DATA_DIR/global.up.conf" ] && [ -s "$DEVICE_UP_FILE" ]
}

# Per-device upload caps (audit 3.2). A per-device police cannot be turned
# into a fraction: interface RX is every client's upload, and the device's
# own Sent compared to itself is 100% by construction. What is readable is
# the node, its configured rate, whether traffic moved through it and
# whether it dropped. So this writes a state report, never an enforcement
# verdict, and a cap that cannot be judged is never written up as a fault.
#
# Result file, one line per device:
#   addr|prio|kbps|bytes|pkts|dropped|state|ts
# state is one of: limiting, not-limiting, idle, missing, reset.
probe_devices_cmd() {
    _pd_window="${1:-30}"
    case "$_pd_window" in ''|*[!0-9]*) _pd_window=30 ;; esac
    [ "$_pd_window" -ge 1 ] 2>/dev/null || _pd_window=1
    [ "$_pd_window" -le 600 ] 2>/dev/null || _pd_window=600
    [ -s "$DEVICE_UP_FILE" ] || {
        printf 'Per-device upload probe: no per-device upload limits recorded\n'
        return 2
    }
    if _pd_holder=$(probe_running 2>/dev/null); then
        printf 'Upload probe: another probe is already running (pid %s)\n' "$_pd_holder"
        return 2
    fi
    printf '%s\n' "$$" > "$RUNNING_FILE" 2>/dev/null || true
    trap probe_cleanup_marker EXIT INT TERM HUP

    _pd_first="$DEVICE_PROBE_FILE.before"
    : > "$_pd_first" 2>/dev/null || true
    _pd_count=0
    while IFS='|' read -r _pd_addr _pd_kbps _pd_prio _pd_dif _pd_ts; do
        [ -n "$_pd_addr" ] || continue
        if [ -z "$_pd_dif" ]; then
            _pd_dif=$(probe_iface 2>/dev/null) || _pd_dif=""
        fi
        [ -n "$_pd_dif" ] || continue
        _pd_s=$(police_sample "$_pd_dif" "$_pd_prio" ip 2>/dev/null) || _pd_s=""
        printf '%s|%s|%s|%s|%s\n' "$_pd_addr" "$_pd_kbps" "$_pd_prio" "$_pd_dif" "${_pd_s:-missing}" >> "$_pd_first"
        _pd_count=$((_pd_count + 1))
    done < "$DEVICE_UP_FILE"
    if [ "$_pd_count" -eq 0 ]; then
        printf 'Per-device upload probe: no usable per-device upload records\n'
        return 2
    fi

    scgkeg_sleep "$_pd_window"

    _pd_tmp="$DEVICE_PROBE_FILE.tmp"
    : > "$_pd_tmp" 2>/dev/null || true
    _pd_measured=0
    _pd_missing=0
    while IFS='|' read -r _pd_addr _pd_kbps _pd_prio _pd_dif _pd_s1; do
        _pd_s2=$(police_sample "$_pd_dif" "$_pd_prio" ip 2>/dev/null) || _pd_s2=""
        _pd_state=""
        _pd_db=0; _pd_dp=0; _pd_dd=0
        case "$_pd_s1" in
            missing|'')
                # No node at the recorded pref: the module's own record says it
                # should be there, so this one is a real fault, not a gap.
                _pd_state="missing"
                _pd_missing=$((_pd_missing + 1))
                ;;
            *)
                case "$_pd_s2" in
                    missing|'')
                        _pd_state="missing"
                        _pd_missing=$((_pd_missing + 1))
                        ;;
                    *)
                        _pd_b1=${_pd_s1%% *}; _pd_r1=${_pd_s1#* }
                        _pd_p1=${_pd_r1%% *}; _pd_d1=${_pd_r1#* }
                        _pd_b2=${_pd_s2%% *}; _pd_r2=${_pd_s2#* }
                        _pd_p2=${_pd_r2%% *}; _pd_d2=${_pd_r2#* }
                        if scgkeg_valid_uint "$_pd_b1" && scgkeg_valid_uint "$_pd_b2" && \
                           scgkeg_valid_uint "$_pd_p1" && scgkeg_valid_uint "$_pd_p2" && \
                           scgkeg_valid_uint "$_pd_d1" && scgkeg_valid_uint "$_pd_d2"; then
                            _pd_db=$((_pd_b2 - _pd_b1))
                            _pd_dp=$((_pd_p2 - _pd_p1))
                            _pd_dd=$((_pd_d2 - _pd_d1))
                            if [ "$_pd_db" -lt 0 ] || [ "$_pd_dp" -lt 0 ] || [ "$_pd_dd" -lt 0 ]; then
                                _pd_state="reset"
                                _pd_db=0; _pd_dp=0; _pd_dd=0
                            elif [ "$_pd_db" -eq 0 ] && [ "$_pd_dp" -eq 0 ]; then
                                _pd_state="idle"
                            elif [ "$_pd_dd" -ge 10 ] && [ $((_pd_dd * 20)) -ge "$_pd_dp" ] 2>/dev/null; then
                                # Same rule as the global verdict: a drop or two
                                # is not active limiting (audit 3.2, defect d).
                                _pd_state="limiting"
                            else
                                _pd_state="not-limiting"
                            fi
                            _pd_measured=$((_pd_measured + 1))
                        else
                            _pd_state="unreadable"
                        fi
                        ;;
                esac
                ;;
        esac
        printf '%s|%s|%s|%s|%s|%s|%s|%s\n' \
            "$_pd_addr" "$_pd_prio" "$_pd_kbps" "$_pd_db" "$_pd_dp" "$_pd_dd" "$_pd_state" "$(scgkeg_now)" \
            >> "$_pd_tmp"
    done < "$_pd_first"
    rm -f "$_pd_first" 2>/dev/null || true
    scgkeg_atomic_write "$DEVICE_PROBE_FILE" "$(cat "$_pd_tmp" 2>/dev/null)"
    rm -f "$_pd_tmp" 2>/dev/null || true

    printf 'Per-device upload probe (%ss window)\n' "$_pd_window"
    while IFS='|' read -r _pd_addr _pd_prio _pd_kbps _pd_db _pd_dp _pd_dd _pd_state _pd_ts; do
        case "$_pd_state" in
            missing)
                printf '  %s: no police node at pref %s — the recorded cap is not installed\n' "$_pd_addr" "$_pd_prio"
                ;;
            reset)
                printf '  %s: counters reset mid-window, nothing judged\n' "$_pd_addr"
                ;;
            idle)
                printf '  %s: %s kbit/s, no traffic through its police in %ss — nothing to judge yet\n' \
                    "$_pd_addr" "$_pd_kbps" "$_pd_window"
                ;;
            limiting)
                printf '  %s: %s kbit/s, limiting — %s B seen, %s packets dropped\n' \
                    "$_pd_addr" "$_pd_kbps" "$_pd_db" "$_pd_dd"
                ;;
            not-limiting)
                printf '  %s: %s kbit/s, traffic flowing and no drops — under its cap in this window\n' \
                    "$_pd_addr" "$_pd_kbps"
                ;;
            *)
                printf '  %s: counters unreadable, nothing judged\n' "$_pd_addr"
                ;;
        esac
    done < "$DEVICE_PROBE_FILE"
    printf 'A per-device cap has no share-of-interface figure: interface RX is every client, so this is a state report, not an enforcement verdict.\n'
    [ "$_pd_measured" -gt 0 ] && return 0
    return 2
}

probe_cmd() {
    _pc_pref_arg="${1:-}"
    _pc_window_arg="${2:-}"
    _pc_window="${SCGKEG_PROBE_WINDOW:-30}"
    [ -n "$_pc_window_arg" ] && _pc_window="$_pc_window_arg"
    case "$_pc_window" in ''|*[!0-9]*) _pc_window=30 ;; esac
    [ "$_pc_window" -ge 1 ] 2>/dev/null || _pc_window=1
    [ "$_pc_window" -le 600 ] 2>/dev/null || _pc_window=600
    _pc_a=""; _pc_b=""; _pc_c=""; _pc_d=""; _pc_nodes=""; _pc_fraction=""

    # Per-device caps only (no global limit): there is nothing at the global
    # pref to measure, and the global reading cannot be borrowed for one
    # device. Report each device's own node as a state, not a verdict.
    if devices_mode; then
        probe_devices_cmd "$_pc_window"
        return $?
    fi
    if ! upload_limit_exists; then
        printf 'Upload probe: no upload limit installed, nothing to probe\n'
        printf 'Apply an upload limit first, generate client traffic, then re-probe.\n'
        return 2
    fi
    _pc_iface=$(probe_iface 2>/dev/null) || {
        printf 'Upload probe: no hotspot interface detected, nothing to measure\n'
        return 2
    }
    _pc_pref=$(probe_pref "$_pc_pref_arg")
    _pc_upstream=$(probe_upstream 2>/dev/null || true)
    _pc_soc=$(probe_soc)
    _pc_kbps=$(probe_configured_kbps)
    _pc_signature=$(probe_signature "$_pc_iface" "$_pc_pref")
    # The caveat fires only when IPv6 clients exist AND no IPv6 police node covers them at this pref: a client with an IPv6 address is not by itself proof that IPv6 is unshaped — when the IPv6 node is installed, the IPv6 traffic is policed (by that node) and the bypassed reading stands on its own evidence. An unreadable node count fails safe: the caveat fires, withholding bypassed.
    # The same node count decides what police_sample measures: when an
    # IPv6 node exists at the pref, A aggregates the IPv4 and IPv6 police
    # Sent together (caveat decision, solution 1); otherwise A is IPv4
    # only. An unreadable count samples IPv4 only, the prior behaviour.
    _pc_ipv6_nodes=$(scgkeg_ingress_police_count "$_pc_iface" "$_pc_pref" ipv6 2>/dev/null || true)
    case "${_pc_ipv6_nodes:-0}" in
        ''|*[!0-9]*|0) _pc_proto=ip ;;
        *) _pc_proto=any ;;
    esac
    _pc_ipv6=0
    if [ -n "$(scgkeg_ipv6_unshaped 2>/dev/null || true)" ]; then
        case "${_pc_ipv6_nodes:-0}" in
            0) _pc_ipv6=1 ;;
            *[!0-9]*) _pc_ipv6=1 ;;
        esac
    fi

    # The running marker stops two probes (supervisor + hand-run) from
    # measuring the same window and overwriting each other's result.
    if _pc_holder=$(probe_running 2>/dev/null); then
        printf 'Upload probe: another probe is already running (pid %s)\n' "$_pc_holder"
        return 2
    fi
    printf '%s\n' "$$" > "$RUNNING_FILE" 2>/dev/null || true
    trap probe_cleanup_marker EXIT INT TERM HUP

    _pc_a1_text=$(police_sample "$_pc_iface" "$_pc_pref" "$_pc_proto" 2>/dev/null) || _pc_a1_text=""
    if [ -z "$_pc_a1_text" ]; then
        probe_inconclusive "no upload police at pref $_pc_pref on $_pc_iface"
        return 2
    fi
    _pc_a1_bytes=${_pc_a1_text%% *}; _pc_a1_rest=${_pc_a1_text#* }
    _pc_a1_pkts=${_pc_a1_rest%% *}; _pc_a1_dropped=${_pc_a1_rest#* }
    if ! scgkeg_valid_uint "$_pc_a1_bytes" || ! scgkeg_valid_uint "$_pc_a1_pkts" || ! scgkeg_valid_uint "$_pc_a1_dropped"; then
        probe_inconclusive "cannot read police counters at pref $_pc_pref on $_pc_iface"
        return 2
    fi
    _pc_b1=$(iface_rx_sample "$_pc_iface" 2>/dev/null) || _pc_b1=""
    if ! scgkeg_valid_uint "$_pc_b1"; then
        probe_inconclusive "cannot read interface counters for $_pc_iface"
        return 2
    fi
    _pc_c1=""
    _pc_c_ok=0
    if [ -n "$_pc_upstream" ]; then
        _pc_c1=$(upstream_sample "$_pc_upstream" 2>/dev/null) || _pc_c1=""
        if scgkeg_valid_uint "$_pc_c1"; then _pc_c_ok=1; fi
    fi
    _pc_nodes=$(police_node_count "$_pc_iface" "$_pc_pref" 2>/dev/null || true)
    [ -n "$_pc_nodes" ] || _pc_nodes=0

    scgkeg_sleep "$_pc_window"

    _pc_a2_text=$(police_sample "$_pc_iface" "$_pc_pref" "$_pc_proto" 2>/dev/null) || _pc_a2_text=""
    if [ -z "$_pc_a2_text" ]; then
        probe_inconclusive "upload police at pref $_pc_pref disappeared mid-window"
        return 2
    fi
    _pc_a2_bytes=${_pc_a2_text%% *}; _pc_a2_rest=${_pc_a2_text#* }
    _pc_a2_pkts=${_pc_a2_rest%% *}; _pc_a2_dropped=${_pc_a2_rest#* }
    if ! scgkeg_valid_uint "$_pc_a2_bytes" || ! scgkeg_valid_uint "$_pc_a2_pkts" || ! scgkeg_valid_uint "$_pc_a2_dropped"; then
        probe_inconclusive "cannot read police counters at pref $_pc_pref on $_pc_iface"
        return 2
    fi
    _pc_b2=$(iface_rx_sample "$_pc_iface" 2>/dev/null) || _pc_b2=""
    if ! scgkeg_valid_uint "$_pc_b2"; then
        probe_inconclusive "interface counters for $_pc_iface unreadable mid-window"
        return 2
    fi
    _pc_c2=""
    if [ "$_pc_c_ok" = "1" ]; then
        _pc_c2=$(upstream_sample "$_pc_upstream" 2>/dev/null) || _pc_c2=""
        scgkeg_valid_uint "$_pc_c2" || _pc_c_ok=0
    fi

    _pc_a=$((_pc_a2_bytes - _pc_a1_bytes))
    _pc_p=$((_pc_a2_pkts - _pc_a1_pkts))
    _pc_b=$((_pc_b2 - _pc_b1))
    _pc_d=$((_pc_a2_dropped - _pc_a1_dropped))
    if [ "$_pc_c_ok" = "1" ]; then _pc_c=$((_pc_c2 - _pc_c1)); else _pc_c=""; fi

    # A counter that went backwards means the interface restarted (or the
    # police was re-installed) mid-window: the window is discarded, never
    # judged. A negative drop delta is the same event seen from the
    # police side.
    if [ "$_pc_a" -lt 0 ] || [ "$_pc_p" -lt 0 ] || [ "$_pc_b" -lt 0 ] || [ "$_pc_d" -lt 0 ] || { [ -n "$_pc_c" ] && [ "$_pc_c" -lt 0 ]; }; then
        _pc_a=""; _pc_p=""; _pc_b=""; _pc_c=""; _pc_d=""; _pc_fraction=""
        probe_inconclusive "counters reset mid-window (interface restarted?)"
        return 2
    fi
    if [ "$_pc_b" -lt "$MIN_TRAFFIC_BYTES" ]; then
        if [ "$_pc_b" -gt 0 ]; then _pc_fraction=$((_pc_a * 100 / _pc_b)); else _pc_fraction=""; fi
        probe_inconclusive "idle: only $_pc_b bytes of interface RX in ${_pc_window}s"
        return 2
    fi
    _pc_fraction=$((_pc_a * 100 / _pc_b))
    # Branch S (confirmed on-device 2026-12-07): Sent counts the bytes the
    # police saw, so A/B is the seen fraction. Split enforced by whether the
    # police is actively limiting, and withhold bypassed when IPv6 clients
    # exist but no IPv6 police node covers them (B then mixes IPv6 traffic no
    # police node sees).
    _pc_limiting=0
    # Branch S: Sent pkts already counts every seen packet (passed + dropped), so the handled count IS _pc_p — adding _pc_d again would double-count the dropped packets and under-detect limiting.
    _pc_handled=$_pc_p
    if [ "$_pc_d" -ge 10 ] && [ $((_pc_d * 20)) -ge "$_pc_handled" ] 2>/dev/null; then
        _pc_limiting=1
    fi
    _pc_reason=""
    if [ $((_pc_a * 5)) -ge $((_pc_b * 4)) ]; then
        _pc_verdict=enforced
        if [ "$_pc_limiting" = "1" ]; then _pc_reason="rate-limited"; else _pc_reason="not-exceeded"; fi
    elif [ $((_pc_a * 2)) -lt "$_pc_b" ]; then
        if [ "$_pc_ipv6" = "1" ]; then
            _pc_verdict=partial
        else
            _pc_verdict=bypassed
        fi
    else
        _pc_verdict=partial
    fi

    probe_write_state "$_pc_verdict" "$_pc_reason" "$_pc_iface" "$_pc_upstream" "$_pc_pref" "$_pc_window" \
        "$_pc_a" "$_pc_b" "$_pc_c" "$_pc_d" "$_pc_nodes" "$_pc_fraction" \
        "$_pc_soc" "$_pc_kbps" "$_pc_ipv6" "$_pc_signature" "$_pc_p"
    scgkeg_log "upload probe: $_pc_verdict (police +${_pc_a}B of interface +${_pc_b}B = ${_pc_fraction}%, pref $_pc_pref, ${_pc_window}s)"
    printf 'Upload probe: %s\n' "$_pc_verdict"
    printf 'Hotspot interface: %s (police pref %s, %ss window)\n' "$_pc_iface" "$_pc_pref" "$_pc_window"
    printf 'Police Sent: +%s bytes (%s dropped packets)\n' "$_pc_a" "$_pc_d"
    printf 'Interface RX: +%s bytes\n' "$_pc_b"
    if [ -n "$_pc_c" ]; then
        printf 'Upstream egress Sent: +%s bytes\n' "$_pc_c"
    else
        printf 'Upstream egress: unavailable (no upstream interface or no counters)\n'
    fi
    printf 'Police saw %s%% of the upload\n' "$_pc_fraction"
    printf 'Configured upload: %s kbit/s; SoC: %s\n' "$_pc_kbps" "$_pc_soc"
    if [ "$_pc_ipv6" = "1" ]; then
        printf 'Note: a client has a global IPv6 address but no IPv6 police node is installed; the police matches IPv4 only, so the fraction above is a lower bound for total upload.\n'
    fi
    case "$_pc_verdict" in
        enforced)
            printf 'The upload police sees ~all client upload: the limit is enforced on this device.\n'
            return 0
            ;;
        bypassed)
            printf 'Most upload never reaches the police: the limit is NOT enforced (bypassed). The police stays installed; it still caps the non-offloaded residue.\n'
            return 1
            ;;
        partial)
            printf 'The police sees only %s%% of the upload: the limit is NOT enforced (partial). The police stays installed; it still caps the traffic that reaches it.\n' "$_pc_fraction"
            return 1
            ;;
    esac
    return 2
}

# Why a probe is due for the current policy, or nothing when it is not.
#
# This is separate from auto_cmd so the decision can be tested without tc: the
# decision is what ages a verdict, and an untested age check is exactly how a
# conclusive verdict ends up standing for ever.
probe_due_reason() {
    _pd_iface=${1:-}
    _pd_pref=${2:-}
    [ -f "$PROBE_FILE" ] || { printf 'no measurement is recorded\n'; return 0; }
    _pd_sig=$(scgkeg_get_config "$PROBE_FILE" signature 2>/dev/null || true)
    _pd_verdict=$(scgkeg_get_config "$PROBE_FILE" verdict 2>/dev/null || true)
    _pd_ts=$(scgkeg_get_config "$PROBE_FILE" ts 2>/dev/null || true)
    _pd_now=$(scgkeg_now)
    _pd_want=$(probe_signature "$_pd_iface" "$_pd_pref")
    if [ "$_pd_sig" != "$_pd_want" ]; then
        printf 'the policy changed since the last measurement\n'
        return 0
    fi
    case "$_pd_verdict" in
        enforced|bypassed|partial)
            if ! scgkeg_valid_uint "$_pd_ts" || ! scgkeg_valid_uint "$_pd_now"; then
                printf 'the last measurement has no readable time\n'
                return 0
            fi
            _pd_age=$((_pd_now - _pd_ts))
            if [ "$_pd_age" -ge "$PROBE_MAX_AGE" ] 2>/dev/null; then
                printf 'the last measurement is %s s old\n' "$_pd_age"
                return 0
            fi
            ;;
        inconclusive)
            if ! scgkeg_valid_uint "$_pd_ts" || ! scgkeg_valid_uint "$_pd_now" || \
                [ $((_pd_now - _pd_ts)) -ge "$AUTO_RETRY_SECONDS" ] 2>/dev/null; then
                printf 'the last measurement was inconclusive\n'
                return 0
            fi
            ;;
        *)
            printf 'no verdict is recorded\n'
            return 0
            ;;
    esac
    return 0
}

auto_cmd() {
    # Quiet when not due: the supervisor runs every cycle, so a line per
    # cycle would spam service.log. A probe that does run logs its own
    # verdict line (and prints its report to the supervisor log).
    probe_running >/dev/null 2>&1 && return 0
    upload_limit_exists || return 0
    _au_iface=$(probe_iface 2>/dev/null) || return 0
    # Client traffic can only have flowed while a client is connected.
    _au_clients=0
    if [ -f "$SCGKEG_DATA_DIR/clients.snapshot" ]; then
        _au_clients=$("$SCGKEG_WC" -l < "$SCGKEG_DATA_DIR/clients.snapshot" 2>/dev/null | "$SCGKEG_TR" -d ' ')
    fi
    [ "${_au_clients:-0}" -gt 0 ] 2>/dev/null || return 0
    # Per-device mode has no global verdict to consult, so it gets its own
    # freshness record and its own interval: without this the supervisor would
    # probe (and flash-write the state file) on every tick (audit 3.2, defect b).
    if devices_mode; then
        _au_last=$(tail -n 1 "$DEVICE_PROBE_FILE" 2>/dev/null | "$SCGKEG_AWK" -F'|' '{ print $8 }')
        _au_now=$(scgkeg_now)
        if scgkeg_valid_uint "$_au_last" && scgkeg_valid_uint "$_au_now" && \
            [ $((_au_now - _au_last)) -lt "$DEVICE_PROBE_SECONDS" ] 2>/dev/null; then
            return 0
        fi
        probe_devices_cmd "$DEVICE_PROBE_WINDOW" >/dev/null 2>&1 || true
        return 0
    fi
    _au_pref=$(probe_pref "")
    _au_reason=$(probe_due_reason "$_au_iface" "$_au_pref")
    [ -n "$_au_reason" ] || return 0
    probe_cmd "" ""
    return 0
}

show_cmd() {
    # Per-device mode keeps its state in its own file, so show must read that
    # one; reading only offload.probe said "no result yet" after a good probe
    # (audit 3.2, defect c).
    if devices_mode; then
        if [ ! -s "$DEVICE_PROBE_FILE" ]; then
            printf 'Per-device upload probe: no result yet — run: sh %s probe\n' "$0"
            printf 'Generate client traffic first (a speed test on the device), or wait for the supervisor to probe.\n'
            return 0
        fi
        printf 'Per-device upload probe result (addr|prio|kbps|bytes|pkts|dropped|state|ts):\n'
        "$SCGKEG_CAT" "$DEVICE_PROBE_FILE" 2>/dev/null
        return 0
    fi
    if [ ! -f "$PROBE_FILE" ]; then
        printf 'Upload probe: no result yet — run: sh %s probe\n' "$0"
        printf 'Generate client traffic first (a speed test on a client), or wait for the supervisor to probe after a limit is applied.\n'
        return 0
    fi
    printf 'Upload probe result:\n'
    "$SCGKEG_CAT" "$PROBE_FILE" 2>/dev/null
    return 0
}

case "${1:-probe}" in
    probe) shift; probe_cmd "$@"; exit $? ;;
    auto) auto_cmd; exit 0 ;;
    # Why a measurement is due, or nothing when it is not. Read-only, and the
    # same decision auto_cmd acts on, so what an operator sees here is what the
    # supervisor will do on its next cycle.
    due) shift; probe_due_reason "${1:-}" "${2:-}"; exit 0 ;;
    show) show_cmd; exit $? ;;
    *) printf 'Usage: %s {probe [PREF] [WINDOW]|auto|due [IFACE] [PREF]|show}\n' "$0" >&2; exit 2 ;;
esac
