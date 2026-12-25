#!/bin/sh
# The Undo card on the Bandwidth page: the markup, the bridge calls, the keys
# in both languages, and the rule that an undo never runs on a single tap.
#
# No DOM harness here, so the assertions are structural, like the other page
# tests: the card reads the point through the engine, the button arms before it
# runs, and the page says the point is one level and expires.
set -u
. "$(dirname "$0")/lib.sh"

HTML="$PROJECT_ROOT/webroot/index.html"
UI="$PROJECT_ROOT/webroot/js/ui.js"
API="$PROJECT_ROOT/webroot/js/api.js"

for control in undoState undoLast; do
    grep -q "id=\"$control\"" "$HTML" \
        && pass "the page has the $control control" || fail "the page has no $control control"
done

awk '/<section id="bandwidth"/,/<\/section>/' "$HTML" | grep -q 'undoLast' \
    && pass "the card sits on the Bandwidth page, next to the limits it undoes" \
    || fail "the card is not on the Bandwidth page"

grep -q 'runStatus("qos_engine.sh", \["undo-info"\]' "$API" \
    && pass "the card reads the point through undo-info" || fail "the card does not call undo-info"
grep -q 'run("qos_engine.sh", \["undo"\]' "$API" \
    && pass "the card runs undo through the engine" || fail "the card does not call undo"

# One tap must never undo: the handler arms first and disarms on a timer.
_block=$(grep -n 'undoLast")?.addEventListener' "$UI" | head -1 | cut -d: -f1)
if [ -n "$_block" ]; then
    _slice=$(sed -n "${_block},$((_block + 30))p" "$UI")
    printf '%s\n' "$_slice" | grep -q 'dataset.armed' \
        && pass "the undo button arms before it runs" || fail "the undo button does not arm"
    printf '%s\n' "$_slice" | grep -q '_disarmTimer' \
        && pass "an armed button disarms itself" || fail "an armed button never disarms"
else
    fail "the undo handler is missing"
fi

# An expired point is shown as expired and the button is disabled: the engine
# would refuse it, and the page must not invite a tap that cannot work.
grep -q 'indexOf("expired")' "$UI" \
    && pass "an expired point disables the button" || fail "an expired point still invites a tap"

for lang in en ar; do
    for key in undo.title undo.hint undo.none undo.button undo.confirm undo.point undo.afterHint job.undoing; do
        grep -q "\"$key\"" "$PROJECT_ROOT/webroot/js/lang/$lang.js" \
            && pass "$lang carries $key" || fail "$lang has no $key"
    done
done

# The card states the two limits a user needs before tapping: one level, 24h.
grep -q 'One change only' "$PROJECT_ROOT/webroot/js/lang/en.js" \
    && pass "the card says the point is one level" || fail "the card does not say it is one level"
grep -q '24 hours' "$PROJECT_ROOT/webroot/js/lang/en.js" \
    && pass "the card says the point expires" || fail "the card does not say it expires"

finish
