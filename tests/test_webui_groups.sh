#!/bin/sh
# The Groups page: the markup, the bridge calls, the keys in both languages,
# and the rule that a group is never deleted on a single tap.
#
# The controller is browser code and this suite has no DOM harness, so what is
# asserted here is structural: the page calls groups.sh for every action it
# offers, the allowlist carries the script, both dictionaries define the keys
# the markup uses, and delete arms before it runs.
set -u
. "$(dirname "$0")/lib.sh"

HTML="$PROJECT_ROOT/webroot/index.html"
UI="$PROJECT_ROOT/webroot/js/ui.js"
API="$PROJECT_ROOT/webroot/js/api.js"
JOB="$PROJECT_ROOT/scripts/webui_job.sh"

grep -q '<section id="groups"' "$HTML" \
    && pass "the page has a groups section" || fail "index.html has no groups section"
grep -q 'data-tab="groups" aria-controls="groups"' "$HTML" \
    && pass "the navigation offers the groups page" || fail "the navigation has no groups item"

for control in groupName createGroup refreshGroups groupRows memberGroup memberMac addMember removeMember; do
    grep -q "id=\"$control\"" "$HTML" \
        && pass "the page has the $control control" || fail "the page has no $control control"
done

grep -q 'groups.sh", \["set-rate"' "$UI" \
    && pass "saving a rate calls set-rate" || fail "saving a rate does not call set-rate"
grep -q 'groups.sh", \["apply"' "$UI" \
    && pass "applying calls apply" || fail "applying does not call apply"
grep -q 'groups.sh", \["add"' "$UI" \
    && pass "adding a member calls add" || fail "adding a member does not call add"
grep -q 'groups.sh", \["remove"' "$UI" \
    && pass "removing a member calls remove" || fail "removing a member does not call remove"

grep -q '"groups.sh"' "$API" \
    && pass "the bridge allowlist carries groups.sh" || fail "the bridge allowlist has no groups.sh"
grep -q 'groups.sh' "$JOB" \
    && pass "the job runner carries groups.sh" || fail "the job runner has no groups.sh"

# Delete is the destructive action: it arms first and says what it removes.
_block=$(grep -n 'deletingGroup' "$UI" | head -1 | cut -d: -f1)
if [ -n "$_block" ]; then
    _start=$((_block - 18))
    [ "$_start" -lt 1 ] && _start=1
    _slice=$(sed -n "${_start},${_block}p" "$UI")
    printf '%s\n' "$_slice" | grep -q 'dataset.armed' \
        && pass "deleting a group arms before it runs" || fail "deleting a group does not arm"
else
    fail "the delete handler is missing"
fi

for lang in en ar; do
    for key in tab.groups screen.groups groups.title groups.create groups.perMemberHint groups.confirmDelete groups.empty; do
        grep -q "\"$key\"" "$PROJECT_ROOT/webroot/js/lang/$lang.js" \
            && pass "$lang carries $key" || fail "$lang has no $key"
    done
done

# The per-member model is stated where a user sets the rate, not only in code.
grep -q 'groups.perMemberHint' "$HTML" \
    && pass "the page states that the rate is per member" || fail "the page does not state the per-member model"

finish
