#!/system/bin/sh
# SCGKEG — what this device can actually enforce, in one list.
#
# The engine's `capabilities` output is machine-readable and complete, but it
# answers questions ("is tc_htb 1?") rather than the one a user asks: which of
# the module's features work on this phone, and why not when they do not.
#
# One line per feature, fixed fields:
#
#   feature|state|detail
#
# state is one of:
#   supported    the tools and facts this feature needs are present
#   limited      it is present with a caveat the detail names
#   unsupported  it cannot work here, and the detail says what is missing
#   unknown      the check could not decide, and the detail says why
#
# None of these words says that a limit is in force. Having the tools is not
# the same as a limit holding on real traffic, and this report does not claim
# the second: the only measurement the module has is the upload probe
# (datapath_probe.sh), which compares the installed police's byte counter with
# the hotspot interface's RX over a window while a client uploads. Its
# recorded verdict is the only thing that moves the upload side off `unknown`.
# With no recorded measurement the upload side is `unknown`, never `supported`
# and never `limited`, because the tools being there is exactly the inference
# this report refuses to make.
#
# Nothing here changes anything, and nothing here guesses: every state comes
# from a fact the engine reports or a measurement already recorded, and an
# unreadable fact is `unknown` rather than `supported`. Usage:
#
#   coverage.sh            one line per feature
#   coverage.sh summary    counts per state
#
# Exit 0 when the report could be produced. A missing engine is exit 1: a
# coverage list that cannot read the engine is not a coverage list.

set -u

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" 2>/dev/null && pwd)
[ -n "$SCRIPT_DIR" ] || SCRIPT_DIR=/data/adb/modules/scgkeg/scripts
SCGKEG_ROOT=${SCGKEG_ROOT:-$(dirname "$SCRIPT_DIR")}
export SCGKEG_ROOT
. "$SCRIPT_DIR/common.sh"

cap() {
    # One capability value, empty when the engine did not report it.
    printf '%s\n' "$CAPS" | "$SCGKEG_SED" -n "s/^$1=//p" | "$SCGKEG_HEAD" -n 1
}

# The engine prints the report and used to exit 1 on a healthy device whose
# ipv6 probe could not run; the report is what matters here, so the status is
# not allowed to throw it away. An empty report is still an error.
CAPS=$("$SCGKEG_SH" "$SCRIPT_DIR/qos_engine.sh" capabilities 2>/dev/null) || true
[ -n "$CAPS" ] || { printf 'coverage.sh: the engine did not report its capabilities\n' >&2; exit 1; }

tc_ok=$(cap tc_available)
htb=$(cap tc_htb)
ip_ok=$(cap ip_available)
v6=$(cap tc_ipv6)
v6_err=$(cap tc_ipv6_error)
fq=$(cap tc_fq_codel)

# The upload probe's recorded result. Read as data, never re-derived here: a
# verdict is a measurement, and this report has no way to take one.
PROBE_FILE="$SCGKEG_DATA_DIR/offload.probe"
probe_field() {
    [ -s "$PROBE_FILE" ] || return 0
    "$SCGKEG_SED" -n "s/^$1=//p" "$PROBE_FILE" 2>/dev/null | "$SCGKEG_HEAD" -n 1
}
probe_verdict=$(probe_field verdict)
probe_fraction=$(probe_field fraction_percent)
probe_reason=$(probe_field reason)
probe_window=$(probe_field window)
probe_signature=$(probe_field signature)
probe_iface=$(probe_field iface)

# A measurement belongs to the policy that was in force when it ran. The probe
# records a signature of that policy, and common.sh carries the same guard for
# the upload status line, so the report asks the same question rather than
# trusting a number that a later change made meaningless.
now_signature=""
if [ -n "$probe_iface" ]; then
    now_signature=$(scgkeg_probe_signature "$probe_iface" 2>/dev/null || true)
fi
probe_stale=0
probe_nosig=0
if [ -n "$probe_verdict" ] && [ -z "$probe_signature" ]; then
    # A record without a signature cannot be tied to any policy, so it is not
    # a measurement this report can stand behind.
    probe_nosig=1
fi
if [ -n "$probe_signature" ] && [ -n "$now_signature" ] && [ "$probe_signature" != "$now_signature" ]; then
    probe_stale=1
fi
probe_measured=""
if [ -n "$probe_fraction" ]; then
    probe_measured="${probe_fraction}%"
fi
if [ -n "$probe_window" ]; then
    probe_measured="${probe_measured:+$probe_measured }over ${probe_window}s"
fi

# The download side needs tc, the htb qdisc and ip (for addresses and filters).
# That makes the feature supported; whether a limit holds on real traffic is a
# measurement this report does not make, and the detail says so rather than
# leaving the word "supported" to imply more than it means.
if [ "$tc_ok" = "1" ] && [ "$htb" = "1" ] && [ "$ip_ok" = "1" ]; then
    printf 'global-down|supported|tc with htb and ip are present; whether a limit holds on real traffic is not measured here\n'
    printf 'device-down|supported|tc with htb and ip are present; whether a limit holds on real traffic is not measured here\n'
else
    why="tc is missing"
    [ "$tc_ok" = "1" ] || why="tc is missing"
    [ "$tc_ok" = "1" ] && [ "$htb" != "1" ] && why="this tc has no htb qdisc"
    [ "$tc_ok" = "1" ] && [ "$htb" = "1" ] && [ "$ip_ok" != "1" ] && why="ip is missing"
    printf 'global-down|unsupported|%s\n' "$why"
    printf 'device-down|unsupported|%s\n' "$why"
fi

# The upload side polices on ingress of the hotspot interface, and whether the
# police actually sees the client's upload can only be answered by the probe.
if [ "$tc_ok" != "1" ] || [ "$htb" != "1" ]; then
    printf 'global-up|unsupported|no ingress police can be installed here: %s\n' \
        "$([ "$tc_ok" = "1" ] && printf 'this tc has no htb qdisc' || printf 'tc is missing')"
    printf 'device-up|unsupported|no ingress police can be installed here: %s\n' \
        "$([ "$tc_ok" = "1" ] && printf 'this tc has no htb qdisc' || printf 'tc is missing')"
else
    if [ "$probe_nosig" = "1" ]; then
        printf 'global-up|unknown|the recorded result carries no policy signature, so it cannot be known whether that measurement still applies; re-run the upload probe while a client uploads\n'
        printf 'device-up|unknown|the recorded result carries no policy signature, so it cannot be known whether that measurement still applies; re-run the upload probe while a client uploads\n'
    elif [ "$probe_stale" = "1" ]; then
        printf 'global-up|unknown|the recorded measurement is stale: the policy changed since the probe ran, so re-run the upload probe while a client uploads\n'
        printf 'device-up|unknown|the recorded measurement is stale: the policy changed since the probe ran, so re-run the upload probe while a client uploads\n'
    else
    case "$probe_verdict" in
        enforced)
            printf 'global-up|supported|the upload probe measured the police seeing the client upload%s\n' "${probe_measured:+ ($probe_measured)}"
            printf 'device-up|supported|the upload probe measured the police seeing the client upload%s\n' "${probe_measured:+ ($probe_measured)}"
            ;;
        partial)
            printf 'global-up|limited|the upload probe measured only part of the client upload reaching the police%s\n' "${probe_measured:+ ($probe_measured)}"
            printf 'device-up|limited|the upload probe measured only part of the client upload reaching the police%s\n' "${probe_measured:+ ($probe_measured)}"
            ;;
        bypassed)
            printf 'global-up|unsupported|the upload probe measured the client upload bypassing the police%s\n' "${probe_measured:+ ($probe_measured)}"
            printf 'device-up|unsupported|the upload probe measured the client upload bypassing the police%s\n' "${probe_measured:+ ($probe_measured)}"
            ;;
        inconclusive)
            printf 'global-up|unknown|the upload probe ran and could not decide%s\n' "${probe_reason:+: $probe_reason}"
            printf 'device-up|unknown|the upload probe ran and could not decide%s\n' "${probe_reason:+: $probe_reason}"
            ;;
        *)
            printf 'global-up|unknown|no traffic measurement recorded yet: run the upload probe while a client uploads\n'
            printf 'device-up|unknown|no traffic measurement recorded yet: run the upload probe while a client uploads\n'
            ;;
    esac
    fi
fi

case "$v6" in
    1) printf 'ipv6-limits|supported|this tc accepts ip6 filters\n' ;;
    0) printf 'ipv6-limits|unsupported|%s\n' "${v6_err:-this tc rejects ip6 filters}" ;;
    *) printf 'ipv6-limits|unknown|the probe could not run (no htb root and no ingress hook yet)\n' ;;
esac

case "$fq" in
    available|yes|1) printf 'aqm-fq-codel|supported|fq_codel is available\n' ;;
    unknown|'') printf 'aqm-fq-codel|unknown|this tc does not report fq_codel\n' ;;
    *) printf 'aqm-fq-codel|limited|%s\n' "$fq" ;;
esac

# The portal can redirect a client when iptables is there. Whether the login
# page actually appears to that client is a device fact the module cannot
# measure from inside, and the proof ledger lists it as unproven, so the line
# carries that caveat instead of reading as a working portal.
if "$SCGKEG_IPTABLES" -t nat -L >/dev/null 2>&1; then
    printf 'portal|limited|iptables is present, so a client can be redirected; whether the login page appears to a client is unproven and needs a device\n'
else
    printf 'portal|unsupported|iptables is missing, so nothing can be redirected\n'
fi

if [ "${1:-list}" = "summary" ]; then
    printf '\n'
    for _state in supported limited unsupported unknown; do
        _n=$("$SCGKEG_SH" "$0" 2>/dev/null | "$SCGKEG_AWK" -F'|' -v s="$_state" '$2 == s { n++ } END { print n + 0 }')
        printf '%s: %s\n' "$_state" "$_n"
    done
fi
