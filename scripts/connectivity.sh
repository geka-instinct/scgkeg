#!/system/bin/sh
# SCGKEG — connectivity test (V2-N4)
# Author: GEKA (@GEKA_EP)
# Channel: https://t.me/SCGKEG
#
# Commands:
#   test [GATEWAY] [CLIENT-IP]   print verdict|detail for the two local
#                                reachability checks (see below)
#   probe                        ping 127.0.0.1 once: is the test itself
#                                usable on this phone (used by doctor.sh)
#
# What the test is: two LOCAL reachability checks, nothing more.
#
#   T1 — the upstream gateway answers ping: the phone's own uplink path is
#        alive. Catches a policy that kills the phone's own TX (the
#        Direction-B failure mode: a root qdisc on wlan0 stopping all TX).
#   T2 — one connected client (REACHABLE in data/clients.snapshot) answers
#        ping: the hotspot path still forwards after the new policy.
#
# What it is not: proof that a client has internet. A client can ping the
# phone while the upstream is down, and can fail to ping while its internet
# works (asleep, ICMP filtered). The test proves local reachability only;
# shaping effectiveness stays with proof.sh, which measures rates.
#
# Verdicts (first field of the output line):
#   pass         every check that could run passed
#   fail         a check failed (after one retry): a target that answered
#                before the apply stopped answering, or vice versa — the
#                caller (qos_engine.sh) decides what a fail means by
#                comparing the baseline with the post-apply result
#   inconclusive the test could not tell: no usable ping, no target at all,
#                a check that could not run (no REACHABLE client, no
#                gateway), a ping usage error, or a ping that hung past its
#                ceiling. Inconclusive NEVER triggers a rollback.
#
# Bounds: per target `ping -c 2 -W 1`, one retry after a 1 s pause on
# failure, and a watchdog ceiling (SCGKEG_CONNECTIVITY_CEILING, default
# 5 s) that kills a hung ping and reports inconclusive. The test runs
# inside the engine's state lock, so it must never hang: a hung apply
# holds the lock and blocks the supervisor.
#
# The targets come from the caller as arguments: the gateway from
# hotspot.sh upstream_gateway(), the client from data/clients.snapshot.
# This script never discovers them itself.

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
    printf 'connectivity.sh: common.sh is missing\n' >&2
    exit 1
fi
# shellcheck disable=SC1090
. "$COMMON" || exit 1

umask 077
scgkeg_init_state || exit 1

# Resolved like every other tool in common.sh: an explicit SCGKEG_PING wins,
# then the system ping, then KernelSU's BusyBox applet.
SCGKEG_PING="${SCGKEG_PING:-$(find_cmd ping /system/bin/ping)}"
# Hard ceiling (seconds) for one ping invocation; a hung ping is killed and
# reported inconclusive, never fail. Tests may lower it; the engine never
# raises it above the lock budget. Must be a whole number of seconds: the
# watchdog polls every 0.2 s, five ticks per second.
case "${SCGKEG_CONNECTIVITY_CEILING:-5}" in
    ''|*[!0-9]*) SCGKEG_CONNECTIVITY_CEILING=5 ;;
    *) SCGKEG_CONNECTIVITY_CEILING="${SCGKEG_CONNECTIVITY_CEILING:-5}" ;;
esac
# Pause (seconds) between the first failed attempt and the retry.
SCGKEG_CONNECTIVITY_RETRY_PAUSE="${SCGKEG_CONNECTIVITY_RETRY_PAUSE:-1}"

# One ping, bounded: 0 = target answered, 1 = target did not answer,
# 2 = the test itself could not run (no ping, usage error, hung binary).
ping_one() (
    ping_target="$1"
    [ -n "$ping_target" ] || return 2
    scgkeg_cmd_usable "$SCGKEG_PING" || return 2
    ping_out="$SCGKEG_RUN_DIR/ping.$$.out"
    "$SCGKEG_PING" -c 2 -W 1 "$ping_target" >"$ping_out" 2>&1 &
    ping_pid=$!
    # Wait for the ping under our own ceiling. The poll is every 0.2 s so a
    # fast exit is noticed promptly (a 1 s poll would add up to a second
    # of dead time to every check); the ceiling is still enforced in
    # whole seconds, five ticks per second.
    ping_waited=0
    ping_limit=$((SCGKEG_CONNECTIVITY_CEILING * 5))
    while "$SCGKEG_KILL" -0 "$ping_pid" 2>/dev/null; do
        if [ "$ping_waited" -ge "$ping_limit" ]; then
            "$SCGKEG_KILL" "$ping_pid" 2>/dev/null || true
            wait "$ping_pid" 2>/dev/null || true
            "$SCGKEG_RM" -f "$ping_out" 2>/dev/null || true
            return 2
        fi
        scgkeg_sleep 0.2
        ping_waited=$((ping_waited + 1))
    done
    wait "$ping_pid"
    ping_rc=$?
    if [ "$ping_rc" -eq 0 ]; then
        "$SCGKEG_RM" -f "$ping_out" 2>/dev/null || true
        return 0
    fi
    # toybox / BusyBox / vendor ping spell a rejected flag differently, but
    # they all print it: a usage error means the test cannot run on this
    # phone, not that the target is down.
    if [ -f "$ping_out" ] && "$SCGKEG_GREP" -qiE 'usage|invalid option|unknown option|not recognized|bad option' "$ping_out" 2>/dev/null; then
        "$SCGKEG_RM" -f "$ping_out" 2>/dev/null || true
        return 2
    fi
    "$SCGKEG_RM" -f "$ping_out" 2>/dev/null || true
    return 1
)

# One target, one retry on failure. Prints the verdict word (pass / fail /
# inconclusive) and returns 0 / 1 / 2 to match.
connectivity_check() (
    check_target="$1"
    ping_one "$check_target"
    check_rc=$?
    if [ "$check_rc" -eq 0 ]; then printf 'pass\n'; return 0; fi
    if [ "$check_rc" -eq 2 ]; then printf 'inconclusive\n'; return 2; fi
    # A single dropped packet must not fail a policy: retry once.
    scgkeg_sleep "$SCGKEG_CONNECTIVITY_RETRY_PAUSE"
    ping_one "$check_target"
    check_rc=$?
    if [ "$check_rc" -eq 0 ]; then printf 'pass\n'; return 0; fi
    if [ "$check_rc" -eq 2 ]; then printf 'inconclusive\n'; return 2; fi
    printf 'fail\n'
    return 1
)

# The differential test's two halves. Prints verdict|detail, always exit 0
# (the verdict is the result; a failing target is not a script error).
# Combination rule: any fail wins; otherwise any check that could not run
# (skipped for lack of a target, or inconclusive) makes the whole test
# inconclusive; pass only when every applicable check passed.
connectivity_test() (
    test_gw="${1:-}"
    test_client="${2:-}"
    if ! scgkeg_cmd_usable "$SCGKEG_PING"; then
        printf 'inconclusive|no-ping: no usable ping binary (%s)\n' "${SCGKEG_PING:-none}"
        return 0
    fi
    gw_verdict=skip
    client_verdict=skip
    if [ -n "$test_gw" ]; then
        gw_verdict=$(connectivity_check "$test_gw" 2>/dev/null || true)
        [ -n "$gw_verdict" ] || gw_verdict=inconclusive
    fi
    if [ -n "$test_client" ]; then
        client_verdict=$(connectivity_check "$test_client" 2>/dev/null || true)
        [ -n "$client_verdict" ] || client_verdict=inconclusive
    fi
    if [ "$gw_verdict" = "fail" ] || [ "$client_verdict" = "fail" ]; then
        printf 'fail|gateway=%s client=%s\n' "$gw_verdict" "$client_verdict"
        return 0
    fi
    if [ "$gw_verdict" = "skip" ] && [ "$client_verdict" = "skip" ]; then
        printf 'inconclusive|no-targets: no upstream gateway and no reachable client to test\n'
        return 0
    fi
    if [ "$gw_verdict" != "pass" ] || [ "$client_verdict" != "pass" ]; then
        printf 'inconclusive|gateway=%s client=%s (a check could not run, so the test cannot tell)\n' "$gw_verdict" "$client_verdict"
        return 0
    fi
    printf 'pass|gateway=%s client=%s\n' "$gw_verdict" "$client_verdict"
    return 0
)

# Is the test itself usable on this phone? Loopback always answers when the
# binary and the flags work, so a failure here means the test degrades to
# kernel-verification-only rollback — which doctor.sh reports as FAIL so
# the degradation is visible, not silent.
connectivity_probe() (
    if ! scgkeg_cmd_usable "$SCGKEG_PING"; then
        printf 'fail|no usable ping binary (%s)\n' "${SCGKEG_PING:-none}"
        return 1
    fi
    ping_one 127.0.0.1
    probe_rc=$?
    if [ "$probe_rc" -eq 0 ]; then
        printf 'ok|ping answers on 127.0.0.1 with -c 2 -W 1\n'
        return 0
    fi
    if [ "$probe_rc" -eq 2 ]; then
        printf 'fail|ping exists but the test invocation does not work (usage error or timeout)\n'
        return 1
    fi
    printf 'fail|ping to 127.0.0.1 failed (loopback should always answer)\n'
    return 1
)

case "${1:-test}" in
    test) connectivity_test "${2:-}" "${3:-}" ;;
    probe) connectivity_probe ;;
    *)
        printf 'Usage: %s {test [GATEWAY] [CLIENT-IP]|probe}\n' "$0" >&2
        exit 2
        ;;
esac
