#!/bin/sh
# The Heaviest devices card on the Traffic page: the markup, the bridge call,
# the allowlists, the keys in both languages, and the honest hint that the
# numbers are recorded rows rather than a live measurement.
set -u
. "$(dirname "$0")/lib.sh"

HTML="$PROJECT_ROOT/webroot/index.html"
UI="$PROJECT_ROOT/webroot/js/ui.js"
API="$PROJECT_ROOT/webroot/js/api.js"
JOB="$PROJECT_ROOT/scripts/webui_job.sh"

for control in reportRows reportDays refreshReport; do
    grep -q "id=\"$control\"" "$HTML" \
        && pass "the page has the $control control" || fail "the page has no $control control"
done

awk '/<section id="analytics"/,/<\/section>/' "$HTML" | grep -q 'reportRows' \
    && pass "the card sits on the Traffic page" || fail "the card is not on the Traffic page"

grep -q 'runStatus("reports.sh", \["top"' "$API" \
    && pass "the bridge reads the report through reports.sh top" || fail "the bridge does not call reports.sh top"
grep -q '"reports.sh"' "$API" \
    && pass "the bridge allowlist carries reports.sh" || fail "the bridge allowlist has no reports.sh"
grep -q 'reports.sh' "$JOB" \
    && pass "the job runner carries reports.sh" || fail "the job runner has no reports.sh"

# The header line of the report is not a data row.
grep -q 'slice(1)' "$UI" \
    && pass "the page drops the report header before rendering" || fail "the header is rendered as a device"

for lang in en ar; do
    for key in reports.title reports.period reports.days7 reports.days30 reports.col.device \
               reports.col.down reports.col.up reports.col.drops reports.hint reports.empty; do
        grep -q "\"$key\"" "$PROJECT_ROOT/webroot/js/lang/$lang.js" \
            && pass "$lang carries $key" || fail "$lang has no $key"
    done
done

# The honest sentence: these are recorded rows, not a live measurement.
grep -q 'not from a live measurement' "$PROJECT_ROOT/webroot/js/lang/en.js" \
    && pass "the card says the numbers are recorded, not measured now" || fail "the card does not say that"
grep -q 'Days are UTC' "$PROJECT_ROOT/webroot/js/lang/en.js" \
    && pass "the card states the time base" || fail "the card does not state the time base"

finish
