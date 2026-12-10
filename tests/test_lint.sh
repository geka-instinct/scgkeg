#!/bin/sh
# Portability and hygiene checks: the review of the previous version found
# bash-only syntax, non-portable date parsing and unescaped HTML injection.
# These assertions keep that class of defect from coming back.
set -u
. "$(dirname "$0")/lib.sh"
write_fixtures

bad=0
for f in "$PROJECT_ROOT"/*.sh "$PROJECT_ROOT"/scripts/*.sh "$PROJECT_ROOT"/tests/*.sh; do
    if ! "$TEST_SH" -n "$f" 2>/dev/null; then
        bad=$((bad + 1))
        fail "syntax error in ${f#$PROJECT_ROOT/}"
    fi
done
[ "$bad" -eq 0 ] && pass "every shell file parses with $TEST_SH"

if grep -R -n '<<<' "$PROJECT_ROOT"/*.sh "$PROJECT_ROOT"/scripts >/dev/null 2>&1; then
    fail "here-string (<<<) found in a POSIX script"
else
    pass "no here-strings in the POSIX scripts"
fi

if grep -R -n 'date -d\|date --date\|DATE"* -d' "$PROJECT_ROOT"/scripts "$PROJECT_ROOT"/*.sh >/dev/null 2>&1; then
    fail "GNU-style date parsing found in a script that runs on Android"
else
    pass "no GNU-only date parsing"
fi

# C-C12: log timestamps must be UTC. A log call without -u would reintroduce
# the midnight disagreement between logs (local) and day boundaries (UTC).
if grep -R -n -e "SCGKEG_DATE\" '+%Y-%m-%d %H:%M:%S'" -e "date '+%Y-%m-%d %H:%M:%S'" \
        "$PROJECT_ROOT/scripts" "$PROJECT_ROOT"/*.sh >/dev/null 2>&1; then
    fail "local-time log format found (log timestamps must use date -u)"
else
    pass "all log timestamps use UTC"
fi

# The same rule for every calendar-field date call (day, hour, minute,
# second, offset): nothing may read the local clock. `+%s` (an epoch) is
# timezone-free and allowed; comment lines are ignored.
local_date=$(grep -R -n -E "(SCGKEG_DATE\"?|BOOT_DATE|date)[[:space:]]+'\+%[YymdHMSjzZ]" \
        "$PROJECT_ROOT/scripts" "$PROJECT_ROOT"/*.sh 2>/dev/null \
    | grep -v -- ' -u ' | grep -v -E '^[^:]*:[0-9]+:[[:space:]]*#' || true)
# `-u` and the format glued into ONE quoted argument is not a UTC flag.
glued=$(grep -R -n -E "(SCGKEG_DATE\"?|BOOT_DATE|date)[[:space:]]+'-u[[:space:]]*\+%" \
        "$PROJECT_ROOT/scripts" "$PROJECT_ROOT"/*.sh 2>/dev/null \
    | grep -v -E '^[^:]*:[0-9]+:[[:space:]]*#' || true)
[ -z "$glued" ] || local_date="${local_date}${glued}"
if [ -n "$local_date" ]; then
    fail "a date call reads the local clock (use date -u): $(printf '%s' "$local_date" | head -n 3)"
else
    pass "no date call reads the local clock"
fi

if grep -R -n 'innerHTML *= *`[^`]*\${' "$PROJECT_ROOT"/webroot/js >/dev/null 2>&1; then
    fail "innerHTML receives interpolated data (HTML injection risk)"
else
    pass "no interpolated innerHTML in the WebUI"
fi

# The WebUI must let the user force a reload and must say when the data on
# screen was fetched.
grep -q 'id="refreshAll"' "$PROJECT_ROOT/webroot/index.html" \
    && pass "the WebUI has a refresh button" \
    || fail "index.html has no refresh button"
grep -q 'id="lastUpdated"' "$PROJECT_ROOT/webroot/index.html" \
    && pass "the WebUI shows a last-updated stamp" \
    || fail "index.html has no last-updated element"
grep -q 'refreshAll' "$PROJECT_ROOT/webroot/js/ui.js" \
    && pass "the refresh button is wired" \
    || fail "ui.js does not bind the refresh button"
grep -q 'stampUpdated' "$PROJECT_ROOT/webroot/js/ui.js" \
    && pass "refreshes stamp the time" \
    || fail "ui.js never stamps the refresh time"

# build.sh runs on the developer machine, not on the phone, so it keeps a
# plain /bin/sh shebang. Everything that ships inside the module must use the
# Android shell explicitly.
for f in "$PROJECT_ROOT"/scripts/*.sh "$PROJECT_ROOT"/post-fs-data.sh "$PROJECT_ROOT"/service.sh \
         "$PROJECT_ROOT"/uninstall.sh "$PROJECT_ROOT"/action.sh; do
    head -n 1 "$f" | grep -q '^#!/system/bin/sh' || fail "missing Android shebang in ${f#$PROJECT_ROOT/}"
done
pass "every script declares the Android shell"

# A service started by the kernel can run with PWD=/, so path resolution must
# come from the script location. Run the engine from / and require it to work.
out=$(cd / && "$TEST_SH" "$PROJECT_ROOT/scripts/qos_engine.sh" apply-global 512 wlan1 2>&1) \
    && pass "engine works when started from an unrelated working directory" \
    || fail "engine failed from a foreign working directory: $out"
assert_contains "$(cat "$TC_STATE/qdisc.wlan1" 2>/dev/null)" "htb" "root qdisc installed from a foreign working directory"

# Invoking a worker with a relative path must resolve the same module root.
out=$(cd "$PROJECT_ROOT" && "$TEST_SH" scripts/qos_engine.sh apply-global 256 wlan1 2>&1) \
    && pass "engine works when invoked with a relative path" \
    || fail "engine failed with a relative path: $out"

# The scripts that sit at the module root must treat MODDIR as the root, not
# its parent: that was the bug that stopped v1.0 from doing anything at all.
for f in post-fs-data.sh service.sh uninstall.sh; do
    grep -q '^ROOTDIR=$MODDIR$' "$PROJECT_ROOT/$f" || fail "$f derives the module root from the wrong level"
done
pass "root-level scripts treat MODDIR as the module root"

if grep -l '^ROOTDIR=${MODDIR%/' "$PROJECT_ROOT"/scripts/*.sh >/dev/null 2>&1; then
    fail "a worker still derives ROOTDIR without handling a bare 'scripts' path"
else
    pass "workers handle both relative and absolute invocation"
fi

# --- every scgkeg_* helper that is called is defined ----------------------
# An undefined helper is an empty value at runtime, not an error: the
# download-root state read called scgkeg_class_rate_kbit for a whole
# release cycle and silently read every healthy kernel as broken.
# Scope: every shell file in the repo, not just scripts/ and the root —
# a helper called from a subdirectory or from tests/ was invisible.
repo_sh_files=$(find "$PROJECT_ROOT" -name '*.sh' -not -path '*/.git/*' 2>/dev/null | sort)
undefined_helpers=$(
    printf '%s\n' "$repo_sh_files" | while read -r f; do
        [ -n "$f" ] || continue
        grep -ohE '(^|[[:space:];&|(])scgkeg_[a-z0-9_]+([[:space:]]|$)' "$f" 2>/dev/null
    done | grep -oE 'scgkeg_[a-z0-9_]+' | sort -u |
    while read -r fn; do
        [ -n "$fn" ] || continue
        printf '%s\n' "$repo_sh_files" | while read -r f; do
            [ -n "$f" ] || continue
            grep -qE "^[[:space:]]*${fn}[[:space:]]*\(\)" "$f" 2>/dev/null && printf 'defined\n'
        done | grep -q defined || printf '%s\n' "$fn"
    done
)
# Known gaps, deliberately not chased: a helper called through eval, and a
# file that calls a helper defined elsewhere without sourcing that file
# (the definition check above does not prove the call site can reach it).

assert_eq "$undefined_helpers" "" "every scgkeg_* helper that is called is defined somewhere in the repo"

# --- ShellCheck, with the workflow's own rules ------------------------------
# CI ran ShellCheck as a separate step and this suite did not, so a green local
# run said nothing about the check that actually blocks the build. That is how
# three SC2034 warnings reached main. The rules below are the workflow's, on the
# workflow's file list, with its exclusions; when the binary is not installed the
# suite says so by name instead of passing quietly.
SC_BIN=${SCGKEG_SHELLCHECK:-}
if [ -z "$SC_BIN" ]; then
    SC_BIN=$(command -v shellcheck 2>/dev/null || true)
fi
if [ -z "$SC_BIN" ]; then
    printf 'SKIP: shellcheck is not installed here; the workflow still runs it (SC2086,SC1090,SC3043 excluded)\n'
else
    sc_out=$("$SC_BIN" -S warning -s sh -e SC2086,SC1090,SC3043 \
        "$PROJECT_ROOT"/post-fs-data.sh "$PROJECT_ROOT"/service.sh \
        "$PROJECT_ROOT"/uninstall.sh "$PROJECT_ROOT"/action.sh \
        "$PROJECT_ROOT"/scripts/*.sh "$PROJECT_ROOT"/build.sh \
        "$PROJECT_ROOT"/tests/*.sh 2>&1)
    assert_eq "$sc_out" "" "ShellCheck is clean on the workflow's file list and rules"

    # The rule is only worth anything if it can fire. A file with an unused
    # variable is handed to the same invocation; SC2034 must come back.
    sc_red="$TMP/sc2034-red.sh"
    printf '%s\n' '#!/bin/sh' 'UNUSED_THING=1' 'printf "ok\\n"' > "$sc_red"
    sc_red_out=$("$SC_BIN" -S warning -s sh -e SC2086,SC1090,SC3043 "$sc_red" 2>&1)
    case "$sc_red_out" in
        *SC2034*) pass "SC2034 fires on an unused variable (the rule is live)" ;;
        *) fail "SC2034 did not fire on an unused variable: $sc_red_out" ;;
    esac
fi

finish
