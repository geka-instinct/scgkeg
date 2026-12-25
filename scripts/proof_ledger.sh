#!/system/bin/sh
# SCGKEG — proof ledger
# Author: GEKA (@GEKA_EP)
# Channel: https://t.me/SCGKEG
#
#   proof_ledger.sh generate [--run] [--results FILE] [--device] [--out FILE]
#   proof_ledger.sh check [--out FILE]
#
# `check` compares the committed ledger with what the tree declares and exits
# non-zero, naming the claims, when they disagree. `--results FILE` takes the
# per-suite result lines from a file ("test_name|N passed, M failed") instead
# of running the suites, so a ledger can be regenerated from a CI run that
# already executed them.
#
# Every test file declares what it proves, one line per claim:
#
#   # PROOF: portal-trial-expiry-removal — an expired trial removes every
#   # PROOF: chain it installed, not just the nat jump
#
# This script collects those declarations into docs/PROOF-LEDGER.md so a
# feature cannot be called implemented without a line of test that says so.
# A claim is "covered" when a test declares it, "unverified" when the suite
# was not run in this invocation, and "device: unknown" unless a device
# record is supplied: passing on a phone in a drawer proves nothing.
#
# What it cannot do is prove device behaviour. The last section of the
# ledger lists what CI cannot establish, so a green run is never read as
# device proof.

case "$0" in
    */*) MODDIR=${0%/*} ;;
    *) MODDIR=. ;;
esac
case "$MODDIR" in
    */*) ROOTDIR=${MODDIR%/*} ;;
    *) ROOTDIR=. ;;
esac
[ -n "$ROOTDIR" ] || ROOTDIR=.
SCGKEG_ROOT="$ROOTDIR"
export SCGKEG_ROOT
COMMON="$ROOTDIR/scripts/common.sh"
TESTS_DIR="$ROOTDIR/tests"
OUT="$ROOTDIR/docs/PROOF-LEDGER.md"
[ -f "$COMMON" ] || { printf 'proof_ledger.sh: common.sh is missing\n' >&2; exit 1; }
# shellcheck disable=SC1090
. "$COMMON" || exit 1
scgkeg_init_state >/dev/null 2>&1 || true

RUN_TESTS=0
DEVICE_RECORD=""
RESULTS_FILE=""
SUBCOMMAND=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        generate|check) SUBCOMMAND="$1"; shift ;;
        --run) RUN_TESTS=1; shift ;;
        --device) DEVICE_RECORD="${2:-}"; shift 2 ;;
        --results) RESULTS_FILE="${2:-}"; shift 2 ;;
        --out) OUT="${2:-}"; shift 2 ;;
        --tests-dir) TESTS_DIR="${2:-}"; shift 2 ;;
        *) printf 'proof_ledger.sh: unknown argument %s\n' "$1" >&2; exit 2 ;;
    esac
done
[ -n "$SUBCOMMAND" ] || SUBCOMMAND=generate

[ -d "$TESTS_DIR" ] || { printf 'proof_ledger.sh: no tests directory\n' >&2; exit 1; }

# One row per declaration. A test file with no declaration is reported as
# undeclared rather than skipped: silence is the thing this ledger exists to
# end.
collect_rows() {
rows=""
undeclared=""
for t in "$TESTS_DIR"/test_*.sh; do
    [ -f "$t" ] || continue
    name=${t##*/}
    name=${name%.sh}
    claims=$("$SCGKEG_GREP" -h '^# PROOF:' "$t" 2>/dev/null | "$SCGKEG_SED" -n 's/^# PROOF:[[:space:]]*//p')
    if [ -z "$claims" ]; then
        undeclared="$undeclared$name
"
        continue
    fi
    while IFS= read -r claim; do
        [ -n "$claim" ] || continue
        id=${claim%% *}
        text=${claim#* }
        [ "$text" = "$claim" ] && text=""
        # the declaration is "id - text": drop the separator from the text
        # the declaration is "id <separator> text": drop the separator whole,
        # by matching the character rather than removing one byte of it
        text=$(printf '%s\n' "$text" | "$SCGKEG_SED" -e 's/^-*[[:space:]]*//' -e 's/^—[[:space:]]*//')
        rows="$rows$id|$name|$text
"
    done <<EOF
$claims
EOF
done
}
collect_rows

result_for() {
    # $1 test name -> "N passed, M failed" from a real run, or unverified
    if [ -n "$RESULTS_FILE" ] && [ -f "$RESULTS_FILE" ]; then
        _rf_hit=$("$SCGKEG_GREP" -F "$1|" "$RESULTS_FILE" 2>/dev/null | "$SCGKEG_SED" -n '1s/^[^|]*|//p')
        if [ -n "$_rf_hit" ]; then printf '%s\n' "$_rf_hit"; return 0; fi
        printf 'unverified\n'; return 0
    fi
    [ "$RUN_TESTS" = 1 ] || { printf 'unverified\n'; return 0; }
    # Each suite runs at most once per invocation: one suite usually proves
    # several claims, and re-running it for every row made --run long enough
    # to be killed before it finished.
    if [ -n "${PROOF_LEDGER_RESULT_CACHE:-}" ] && [ -f "$PROOF_LEDGER_RESULT_CACHE" ]; then
        _rf_hit=$("$SCGKEG_GREP" -F "$1|" "$PROOF_LEDGER_RESULT_CACHE" 2>/dev/null | "$SCGKEG_SED" -n '1s/^[^|]*|//p')
        if [ -n "$_rf_hit" ]; then printf '%s\n' "$_rf_hit"; return 0; fi
    fi
    # SCGKEG_SH points at the phone's shell; on a workstation it may not exist,
    # and a suite that silently does not run would be reported as unverified
    # for the wrong reason.
    _rf_sh=${SCGKEG_SH:-/bin/sh}
    [ -x "$_rf_sh" ] || _rf_sh=/bin/sh
    _rf_out=$("$_rf_sh" "$TESTS_DIR/$1.sh" 2>&1 | "$SCGKEG_GREP" -E '^[0-9]+ passed, [0-9]+ failed$' | "$SCGKEG_SED" -n '$p')
    [ -n "$_rf_out" ] || _rf_out='no result line'
    if [ -n "${PROOF_LEDGER_RESULT_CACHE:-}" ]; then
        printf '%s|%s\n' "$1" "$_rf_out" >> "$PROOF_LEDGER_RESULT_CACHE"
    fi
    printf '%s\n' "$_rf_out"
}

device_state() {
    if [ -n "$DEVICE_RECORD" ] && [ -f "$DEVICE_RECORD" ]; then
        "$SCGKEG_SED" -n '1p' "$DEVICE_RECORD"
    else
        printf 'unknown (no device record supplied)'
    fi
}

if [ "$SUBCOMMAND" = check ]; then
    # Drift guard. The ledger is only worth reading if it lists exactly what
    # the tree declares; a committed copy that lags the tests is the same
    # failure the ledger exists to end, one level up.
    [ -f "$OUT" ] || { printf 'proof_ledger.sh: %s does not exist\n' "$OUT" >&2; exit 1; }
    _ck_declared="${TMPDIR:-/tmp}/proof_ledger.declared.$$"
    _ck_listed="${TMPDIR:-/tmp}/proof_ledger.listed.$$"
    printf '%s' "$rows" | "$SCGKEG_SED" -n 's/^\([^|]*\)|\([^|]*\)|.*/\1|\2/p' > "$_ck_declared"
    "$SCGKEG_SED" -n 's/^| `\([^`]*\)` | `\([^`]*\)` |.*/\1|\2/p' "$OUT" > "$_ck_listed"
    _ck_missing=$("$SCGKEG_GREP" -vxF -f "$_ck_listed" "$_ck_declared" 2>/dev/null || true)
    _ck_stale=$("$SCGKEG_GREP" -vxF -f "$_ck_declared" "$_ck_listed" 2>/dev/null || true)
    _ck_rc=0
    if [ -n "$_ck_missing" ]; then
        _ck_rc=1
        printf 'proof_ledger.sh: %s is missing declared claims:\n' "$OUT" >&2
        printf '%s\n' "$_ck_missing" | while IFS= read -r _ck_m; do
            [ -n "$_ck_m" ] && printf '  %s\n' "$_ck_m" >&2
        done
    fi
    if [ -n "$_ck_stale" ]; then
        _ck_rc=1
        printf 'proof_ledger.sh: %s lists claims nothing declares any more:\n' "$OUT" >&2
        printf '%s\n' "$_ck_stale" | while IFS= read -r _ck_s; do
            [ -n "$_ck_s" ] && printf '  %s\n' "$_ck_s" >&2
        done
    fi
    if [ "$_ck_rc" = 0 ]; then
        _ck_count=$("$SCGKEG_GREP" -c '' "$_ck_declared" 2>/dev/null || true)
        case "$_ck_count" in ''|*[!0-9]*) _ck_count=0 ;; esac
        printf 'proof ledger in sync with the tests (%s claim(s))\n' "$_ck_count"
    else
        printf 'regenerate with: scripts/proof_ledger.sh generate\n' >&2
    fi
    "$SCGKEG_RM" -f "$_ck_declared" "$_ck_listed" 2>/dev/null || true
    exit "$_ck_rc"
fi

PROOF_LEDGER_RESULT_CACHE="${TMPDIR:-/tmp}/proof_ledger.results.$$"
export PROOF_LEDGER_RESULT_CACHE

{
    printf '# Proof ledger\n\n'
    printf 'Generated by `scripts/proof_ledger.sh generate`. Do not edit by hand.\n\n'
    printf 'A feature is only listed as covered when a test file declares it with a\n'
    printf '`# PROOF:` line.\n\n'
    printf 'What this ledger checks: that every claim declared in the tree is listed\n'
    printf 'here, and that nothing is listed without a claim. `scripts/proof_ledger.sh\n'
    printf 'check` compares those two sets and fails when they differ, and the test\n'
    printf 'suite runs it, so a committed copy that drifts from the tests fails CI.\n\n'
    printf 'What it does not check: the Result column. Those numbers are a snapshot\n'
    printf 'from the last invocation that supplied results (`--run` or `--results`),\n'
    printf 'and check does not verify them. A wrong number there is not caught here,\n'
    printf 'and a row that reads passing may have stopped passing since this file was\n'
    printf 'generated.\n\n'
    printf 'What nothing here can check: device behaviour. The last section names\n'
    printf 'those paths, and a green row is never device proof.\n\n'
    printf 'Device: %s\n\n' "$(device_state)"
    printf '| Claim | Test | What it proves | Result |\n'
    printf '|---|---|---|---|\n'
    printf '%s' "$rows" | while IFS='|' read -r id test text; do
        [ -n "$id" ] || continue
        printf '| `%s` | `%s` | %s | %s |\n' "$id" "$test" "$text" "$(result_for "$test")"
    done
    printf '\n## What this ledger cannot prove\n\n'
    printf 'These are asserted by nothing here and need a real device:\n\n'
    printf -- '- that a limit actually holds on the hotspot interface (upload especially,\n  where tethering offload can bypass the police)\n'
    printf -- '- IPv6 shaping throughput\n'
    printf -- '- that the captive portal page appears to a client opening an arbitrary address\n'
    printf -- '- that a trial is removed on a device after its window, without a supervisor\n'
    printf -- '- accounting accuracy against known traffic\n'
    printf '\n## Undeclared tests\n\n'
    if [ -n "$undeclared" ]; then
        printf '%s' "$undeclared" | while IFS= read -r u; do
            [ -n "$u" ] && printf -- '- `%s` declares no claim\n' "$u"
        done
    else
        printf 'None: every test file declares at least one claim.\n'
    fi
} > "$OUT" 2>/dev/null || { printf 'proof_ledger.sh: cannot write %s\n' "$OUT" >&2; exit 1; }

"$SCGKEG_RM" -f "$PROOF_LEDGER_RESULT_CACHE" 2>/dev/null || true
printf 'proof ledger written to %s (%s claim(s))\n' "$OUT" "$(printf '%s' "$rows" | "$SCGKEG_GREP" -c '|' 2>/dev/null || printf 0)"
