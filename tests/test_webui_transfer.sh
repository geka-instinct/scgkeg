#!/bin/sh
# The "carry this setup" card on the Diagnostics page: one button that writes a
# state bundle, an honest line about importing, and both allowlists in the same
# commit.
set -u
. "$(dirname "$0")/lib.sh"

HTML="$PROJECT_ROOT/webroot/index.html"
UI="$PROJECT_ROOT/webroot/js/ui.js"
API="$PROJECT_ROOT/webroot/js/api.js"
JOB="$PROJECT_ROOT/scripts/webui_job.sh"

for control in exportState exportStateOut; do
    grep -q "id=\"$control\"" "$HTML" \
        && pass "the page has the $control control" || fail "the page has no $control control"
done

awk '/<section id="admin"/,/<\/section>/' "$HTML" | grep -q 'exportState' \
    && pass "the card sits on the Diagnostics page" || fail "the card is not on the Diagnostics page"

grep -q '"transfer.sh", \["export"\]' "$API" \
    && pass "the bridge calls transfer.sh export" || fail "the bridge does not call transfer.sh export"
grep -q '"transfer.sh"' "$API" \
    && pass "the bridge allowlist carries transfer.sh" || fail "the bridge allowlist has no transfer.sh"
grep -q 'transfer.sh' "$JOB" \
    && pass "the job runner carries transfer.sh" || fail "the job runner has no transfer.sh"

# A long write must go through the job runner, not the status bridge.
grep -q 'runJob(t("job.transferExport"), "transfer.sh", \["export"\])' "$UI" \
    && pass "the button writes the bundle through the job runner" \
    || fail "the button does not use the job runner"

# Export changes no limit, so it must not arm: arming is for state changes.
line=$(grep -n 'exportState")?.addEventListener' "$UI" | head -1 | cut -d: -f1)
if [ -n "$line" ]; then
    slice=$(sed -n "${line},$((line + 14))p" "$UI")
    printf '%s\n' "$slice" | grep -q 'dataset.armed' \
        && fail "export arms like a state change, which it is not" \
        || pass "export does not arm, because it changes nothing"
else
    fail "the export handler is missing"
fi

# The page must not pretend it can import: it cannot receive a file.
grep -q 'transfer.importCli' "$HTML" \
    && pass "the card says importing is a shell step" || fail "the card says nothing about importing"
grep -q 'cannot receive' "$PROJECT_ROOT/webroot/js/lang/en.js" \
    && pass "the page says why importing is not a button here" \
    || fail "the page does not say why importing is not a button"

for lang in en ar; do
    for key in transfer.title transfer.hint transfer.export transfer.idle \
               transfer.importCli transfer.working transfer.done job.transferExport; do
        grep -q "\"$key\"" "$PROJECT_ROOT/webroot/js/lang/$lang.js" \
            && pass "$lang carries $key" || fail "$lang has no $key"
    done
done

# The card promises what the script actually does: no token, no trail, no logs.
grep -q 'never contains a token' "$PROJECT_ROOT/webroot/js/lang/en.js" \
    && pass "the card states what the bundle leaves behind" || fail "the card does not say"
grep -q '>>>FILE portal.token' "$PROJECT_ROOT/scripts/transfer.sh" \
    && fail "the script names a token file as portable" || pass "the script never lists a token file"

finish
