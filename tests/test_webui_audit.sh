#!/bin/sh
# The Audit trail card on the Diagnostics page: the markup, the bridge call,
# the allowlist entries and the keys in both languages.
#
# This suite has no DOM harness, so what is asserted is structural: the card
# reads the trail through the bridge, the script is allowlisted in both places
# the project enforces, and the page states that an empty trail is not proof
# that nothing happened.
set -u
. "$(dirname "$0")/lib.sh"

HTML="$PROJECT_ROOT/webroot/index.html"
UI="$PROJECT_ROOT/webroot/js/ui.js"
API="$PROJECT_ROOT/webroot/js/api.js"
JOB="$PROJECT_ROOT/scripts/webui_job.sh"

for control in refreshAudit auditRows; do
    grep -q "id=\"$control\"" "$HTML" \
        && pass "the page has the $control control" || fail "the page has no $control control"
done

# The card lives on the Diagnostics page, not on a new tab: an audit read is a
# diagnostic, and a new tab would push the navigation past its tested count.
grep -q 'diag.auditTitle' "$HTML" \
    && pass "the card is titled in the markup" || fail "the card has no title key"
awk '/<section id="admin"/,/<\/section>/' "$HTML" | grep -q 'auditRows' \
    && pass "the card sits inside the Diagnostics section" || fail "the card is outside Diagnostics"

grep -q 'runStatus("audit.sh", \["show"' "$API" \
    && pass "the bridge reads the trail through audit.sh show" || fail "the bridge does not call audit.sh show"
grep -q '"audit.sh"' "$API" \
    && pass "the bridge allowlist carries audit.sh" || fail "the bridge allowlist has no audit.sh"
grep -q 'audit.sh' "$JOB" \
    && pass "the job runner carries audit.sh" || fail "the job runner has no audit.sh"

# The controller parses the recorded layout and renders newest first, which is
# the order audit.sh show prints.
grep -q 'AUDIT_LINE' "$UI" \
    && pass "the controller parses the recorded line layout" || fail "no line parser"
grep -q 'api.auditTrail' "$UI" \
    && pass "the controller reads the trail through the bridge" || fail "the controller does not read the trail"
grep -q 'refreshAudit()' "$UI" \
    && pass "the Diagnostics refresh includes the trail" || fail "the Diagnostics refresh skips the trail"

for lang in en ar; do
    for key in diag.auditTitle diag.auditHint diag.audit.col.time diag.audit.col.source \
               diag.audit.col.action diag.audit.col.detail diag.auditEmpty diag.auditEmptyHint api.auditCount; do
        grep -q "\"$key\"" "$PROJECT_ROOT/webroot/js/lang/$lang.js" \
            && pass "$lang carries $key" || fail "$lang has no $key"
    done
done

# The honest sentence: an empty trail is not evidence that nothing happened.
grep -q 'diag.auditEmptyHint' "$HTML" \
    && pass "the page says an empty trail is not proof" || fail "the page does not qualify an empty trail"
grep -q 'nothing has been recorded yet, not that nothing happened' "$PROJECT_ROOT/webroot/js/lang/en.js" \
    && pass "the English wording says it plainly" || fail "the English wording is missing"

# Read-only: the card must not offer anything that changes state.
awk '/diag.auditTitle/,/diag.auditEmptyHint/' "$HTML" | grep -qi 'danger\|delete\|apply\|clear' \
    && fail "the audit card offers a state-changing control" \
    || pass "the audit card offers nothing that changes state"

finish
