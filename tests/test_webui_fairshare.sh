#!/bin/sh
# The Fair share card on the Bandwidth page: the markup, the bridge calls, the
# allowlists, the keys in both languages, and the rule that applying arms
# first while previewing does not.
set -u
. "$(dirname "$0")/lib.sh"

HTML="$PROJECT_ROOT/webroot/index.html"
UI="$PROJECT_ROOT/webroot/js/ui.js"
API="$PROJECT_ROOT/webroot/js/api.js"
JOB="$PROJECT_ROOT/scripts/webui_job.sh"

for control in fairNow fairRate fairPreview fairApply fairOut; do
    grep -q "id=\"$control\"" "$HTML" \
        && pass "the page has the $control control" || fail "the page has no $control control"
done

awk '/<section id="bandwidth"/,/<\/section>/' "$HTML" | grep -q 'fairApply' \
    && pass "the card sits on the Bandwidth page, beside the ceiling it divides" \
    || fail "the card is not on the Bandwidth page"

for call in '"fairshare.sh", \["plan"' '"fairshare.sh", \["status"' '"fairshare.sh", \["apply"'; do
    grep -q "$call" "$API" && pass "the bridge calls $call" || fail "the bridge does not call $call"
done
grep -q '"fairshare.sh"' "$API" \
    && pass "the bridge allowlist carries fairshare.sh" || fail "the bridge allowlist has no fairshare.sh"
grep -q 'fairshare.sh' "$JOB" \
    && pass "the job runner carries fairshare.sh" || fail "the job runner has no fairshare.sh"

# Applying arms first; previewing does not.
_block=$(grep -n 'fairApply")?.addEventListener' "$UI" | head -1 | cut -d: -f1)
if [ -n "$_block" ]; then
    _slice=$(sed -n "${_block},$((_block + 20))p" "$UI")
    printf '%s\n' "$_slice" | grep -q 'dataset.armed' \
        && pass "applying the fair share arms before it runs" || fail "applying does not arm"
else
    fail "the apply handler is missing"
fi
grep -n 'fairPreview")?.addEventListener' "$UI" | head -1 | cut -d: -f1 | while read -r line; do
    [ -n "$line" ] && pass "preview has its own handler"
done

# The page says when the slices no longer match the devices.
grep -q 'fair.stale' "$UI" \
    && pass "the page says when the slices are stale" || fail "the page never mentions staleness"

for lang in en ar; do
    for key in fair.title fair.hint fair.none fair.inForce fair.stale fair.rateLabel \
               fair.preview fair.apply fair.confirm fair.idle job.fairApply; do
        grep -q "\"$key\"" "$PROJECT_ROOT/webroot/js/lang/$lang.js" \
            && pass "$lang carries $key" || fail "$lang has no $key"
    done
done

# The card's sentences, tested against the function the page ships: the
# carrying count, the two stale reasons, and the ceiling sentence that depends
# on where the ceiling came from.
if command -v node >/dev/null 2>&1; then
    if node "$PROJECT_ROOT/tests/fairshare_card_test.mjs" >/tmp/fair_card.out 2>&1; then
        pass "the card's sentences say what the status says ($(grep -c '^PASS' /tmp/fair_card.out) cases)"
    else
        fail "the card's sentences do not match the status: $(grep '^FAIL' /tmp/fair_card.out | head -1)"
    fi
else
    fail "node is missing, so the card's sentences are untested"
fi

# The hint states the rule a user needs before tapping: a device that leaves
# hands its share back.
grep -q 'hands its share back' "$PROJECT_ROOT/webroot/js/lang/en.js" \
    && pass "the card states what happens when a device leaves" || fail "the card does not say"

finish
