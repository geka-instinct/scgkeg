#!/bin/sh
# The coverage card on the Diagnostics page: the markup, the bridge call, the
# allowlists, the keys in both languages, and the rule that an undecided check
# is shown as unknown rather than folded into working.
set -u
. "$(dirname "$0")/lib.sh"

HTML="$PROJECT_ROOT/webroot/index.html"
UI="$PROJECT_ROOT/webroot/js/ui.js"
API="$PROJECT_ROOT/webroot/js/api.js"
JOB="$PROJECT_ROOT/scripts/webui_job.sh"

for control in refreshCoverage coverageRows; do
    grep -q "id=\"$control\"" "$HTML" \
        && pass "the page has the $control control" || fail "the page has no $control control"
done

awk '/<section id="admin"/,/<\/section>/' "$HTML" | grep -q 'coverageRows' \
    && pass "the card sits inside the Diagnostics section" || fail "the card is outside Diagnostics"

grep -q 'runStatus("coverage.sh"' "$API" \
    && pass "the bridge reads the report through coverage.sh" || fail "the bridge does not call coverage.sh"
grep -q '"coverage.sh"' "$API" \
    && pass "the bridge allowlist carries coverage.sh" || fail "the bridge allowlist has no coverage.sh"
grep -q 'coverage.sh' "$JOB" \
    && pass "the job runner carries coverage.sh" || fail "the job runner has no coverage.sh"

grep -q 'api.coverage' "$UI" \
    && pass "the controller reads the report through the bridge" || fail "the controller does not read the report"
grep -q 'coverage.state\.' "$UI" \
    && pass "the controller translates the state instead of printing the token" || fail "the state is printed raw"

for lang in en ar; do
    for key in coverage.title coverage.hint coverage.col.feature coverage.col.state \
               coverage.col.why coverage.empty coverage.state.available coverage.state.limited \
               coverage.state.unavailable coverage.state.unknown; do
        grep -q "\"$key\"" "$PROJECT_ROOT/webroot/js/lang/$lang.js" \
            && pass "$lang carries $key" || fail "$lang has no $key"
    done
done

# Four states, not two: unknown must exist as its own word in both languages.
grep -q '"coverage.state.unknown": "Unknown"' "$PROJECT_ROOT/webroot/js/lang/en.js" \
    && pass "English has its own word for unknown" || fail "English folds unknown into another state"
grep -q '"coverage.state.unknown": "غير معروف"' "$PROJECT_ROOT/webroot/js/lang/ar.js" \
    && pass "Arabic has its own word for unknown" || fail "Arabic folds unknown into another state"

# The card must not offer anything that changes state.
awk '/coverage.title/,/coverage.col.why/' "$HTML" | grep -qi 'danger\|apply\|clear\|delete' \
    && fail "the coverage card offers a state-changing control" \
    || pass "the coverage card offers nothing that changes state"

finish
