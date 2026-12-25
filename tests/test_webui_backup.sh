#!/bin/sh
# The Backup card on the Diagnostics page: the markup, the bridge calls, the
# allowlists, the keys in both languages, and the rule that a restore arms
# before it runs and refuses to run without a path.
set -u
. "$(dirname "$0")/lib.sh"

HTML="$PROJECT_ROOT/webroot/index.html"
UI="$PROJECT_ROOT/webroot/js/ui.js"
API="$PROJECT_ROOT/webroot/js/api.js"
JOB="$PROJECT_ROOT/scripts/webui_job.sh"

for control in backupExport backupPath backupVerify backupRestore backupOut; do
    grep -q "id=\"$control\"" "$HTML" \
        && pass "the page has the $control control" || fail "the page has no $control control"
done

awk '/<section id="admin"/,/<\/section>/' "$HTML" | grep -q 'backupRestore' \
    && pass "the card sits inside the Diagnostics section" || fail "the card is outside Diagnostics"

for call in '"backup.sh", \["export"' '"backup.sh", \["verify"' '"backup.sh", \["import"'; do
    grep -q "$call" "$API" \
        && pass "the bridge calls $call" || fail "the bridge does not call $call"
done
grep -q '"backup.sh"' "$API" \
    && pass "the bridge allowlist carries backup.sh" || fail "the bridge allowlist has no backup.sh"
grep -q 'backup.sh' "$JOB" \
    && pass "the job runner carries backup.sh" || fail "the job runner has no backup.sh"

# Restore arms before it runs, and refuses without a path.
_block=$(grep -n 'backupRestore")?.addEventListener' "$UI" | head -1 | cut -d: -f1)
if [ -n "$_block" ]; then
    _slice=$(sed -n "${_block},$((_block + 30))p" "$UI")
    printf '%s\n' "$_slice" | grep -q 'dataset.armed' \
        && pass "the restore button arms before it runs" || fail "the restore button does not arm"
    printf '%s\n' "$_slice" | grep -q 'backup.needPath' \
        && pass "a restore without a path is refused" || fail "a restore without a path is attempted"
else
    fail "the restore handler is missing"
fi

grep -q 'backup.needPath' "$UI" \
    && pass "the verify path is refused too" || fail "verify runs without a path"

for lang in en ar; do
    for key in backup.title backup.hint backup.export backup.pathLabel backup.verify \
               backup.restore backup.confirm backup.idle backup.needPath backup.reconcileHint \
               job.backupExport job.backupImport; do
        grep -q "\"$key\"" "$PROJECT_ROOT/webroot/js/lang/$lang.js" \
            && pass "$lang carries $key" || fail "$lang has no $key"
    done
done

# The card says the kernel follows later: a restore that claims to reach the
# kernel instantly would be a lie about what the import does.
grep -q 'next reconcile' "$PROJECT_ROOT/webroot/js/lang/en.js" \
    && pass "the card says the kernel follows on reconcile" || fail "the card does not say that"

finish
