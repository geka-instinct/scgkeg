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
#   available    the feature works here
#   limited      it works with a caveat the detail names
#   unavailable  it cannot work here, and the detail says what is missing
#   unknown      the check could not decide, and the detail says why
#
# Nothing here changes anything, and nothing here guesses: every state comes
# from a fact the engine already reports, and an unreadable fact is `unknown`
# rather than `available`. Usage:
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
ingress=$(cap tc_ingress)
v6=$(cap tc_ipv6)
v6_err=$(cap tc_ipv6_error)
fq=$(cap tc_fq_codel)

# The download side needs tc, the htb qdisc and ip (for addresses and filters).
if [ "$tc_ok" = "1" ] && [ "$htb" = "1" ] && [ "$ip_ok" = "1" ]; then
    printf 'global-down|available|tc with htb and ip are present\n'
    printf 'device-down|available|tc with htb and ip are present\n'
else
    why="tc is missing"
    [ "$tc_ok" = "1" ] || why="tc is missing"
    [ "$tc_ok" = "1" ] && [ "$htb" != "1" ] && why="this tc has no htb qdisc"
    [ "$tc_ok" = "1" ] && [ "$htb" = "1" ] && [ "$ip_ok" != "1" ] && why="ip is missing"
    printf 'global-down|unavailable|%s\n' "$why"
    printf 'device-down|unavailable|%s\n' "$why"
fi

# The upload side polices on ingress of the hotspot interface.
if [ "$tc_ok" = "1" ] && [ "$ingress" = "1" ]; then
    printf 'global-up|available|ingress policing on the hotspot interface\n'
    printf 'device-up|available|ingress policing on the hotspot interface\n'
else
    printf 'global-up|unavailable|ingress policing is not available on this tc\n'
    printf 'device-up|unavailable|ingress policing is not available on this tc\n'
fi

case "$v6" in
    1) printf 'ipv6-limits|available|this tc accepts ip6 filters\n' ;;
    0) printf 'ipv6-limits|unavailable|%s\n' "${v6_err:-this tc rejects ip6 filters}" ;;
    *) printf 'ipv6-limits|unknown|the probe could not run (no htb root and no ingress hook yet)\n' ;;
esac

case "$fq" in
    available|yes|1) printf 'aqm-fq-codel|available|fq_codel is available\n' ;;
    unknown|'') printf 'aqm-fq-codel|unknown|this tc does not report fq_codel\n' ;;
    *) printf 'aqm-fq-codel|limited|%s\n' "$fq" ;;
esac

# The portal needs iptables; without it the interception cannot be armed at all.
if "$SCGKEG_IPTABLES" -t nat -L >/dev/null 2>&1; then
    printf 'portal|available|iptables is present\n'
else
    printf 'portal|unavailable|iptables is missing, so nothing can be redirected\n'
fi

if [ "${1:-list}" = "summary" ]; then
    printf '\n'
    for _state in available limited unavailable unknown; do
        _n=$("$SCGKEG_SH" "$0" 2>/dev/null | "$SCGKEG_AWK" -F'|' -v s="$_state" '$2 == s { n++ } END { print n + 0 }')
        printf '%s: %s\n' "$_state" "$_n"
    done
fi
