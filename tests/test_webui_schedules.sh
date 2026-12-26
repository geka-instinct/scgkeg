#!/bin/sh
# The Schedules card on the Bandwidth page: the markup, the bridge calls, the
# allowlists, the keys in both languages, and the two rules the group asked
# for: the day numbering and the UTC base are stated, and removing a window
# arms before it runs.
set -u
. "$(dirname "$0")/lib.sh"

HTML="$PROJECT_ROOT/webroot/index.html"
UI="$PROJECT_ROOT/webroot/js/ui.js"
API="$PROJECT_ROOT/webroot/js/api.js"
JOB="$PROJECT_ROOT/scripts/webui_job.sh"

for control in schedNow schedRows schedName schedDays schedStart schedEnd schedDown schedUp schedAdd; do
    grep -q "id=\"$control\"" "$HTML" \
        && pass "the page has the $control control" || fail "the page has no $control control"
done

awk '/<section id="bandwidth"/,/<\/section>/' "$HTML" | grep -q 'schedRows' \
    && pass "the card sits on the Bandwidth page, beside the limits it changes" \
    || fail "the card is not on the Bandwidth page"

for call in '"schedules.sh", \["list"' '"schedules.sh", \["add"' '"schedules.sh", \["remove"' \
            '"schedules.sh", \["enable"' '"schedules.sh", \["disable"' '"schedule_tick.sh", \["status"'; do
    grep -q "$call" "$API" && pass "the bridge calls $call" || fail "the bridge does not call $call"
done
for script in schedules.sh schedule_tick.sh; do
    grep -q "\"$script\"" "$API" && pass "the bridge allowlist carries $script" || fail "the allowlist has no $script"
    grep -q "$script" "$JOB" && pass "the job runner carries $script" || fail "the job runner has no $script"
done

# Removing a window arms first.
_block=$(grep -n 'sched.confirmRemove' "$UI" | head -1 | cut -d: -f1)
if [ -n "$_block" ]; then
    _slice=$(sed -n "$((_block - 8)),$((_block + 2))p" "$UI")
    printf '%s\n' "$_slice" | grep -q 'dataset.armed' \
        && pass "removing a window arms before it runs" || fail "removing a window does not arm"
else
    fail "the remove handler is missing"
fi

# The two things the group asked to be explicit: day numbers, and UTC with the
# local time shown for reading only.
grep -q '0 for Sunday to 6 for Saturday' "$PROJECT_ROOT/webroot/js/lang/en.js" \
    && pass "the page states the day numbering" || fail "the day numbering is not stated"
grep -q 'localTimeOf' "$UI" \
    && pass "the page converts the window to local time for reading" || fail "no local time conversion"
grep -q 'sched.manualHint' "$HTML" \
    && pass "the page states the manual-change rule" || fail "the manual rule is not stated"

# The in-force line names the window and its end.
grep -q 'sched.inForce' "$UI" \
    && pass "the page names the window in force and its end" || fail "the in-force line is missing"

for lang in en ar; do
    for key in sched.title sched.hint sched.none sched.inForce sched.col.name sched.col.days \
               sched.col.window sched.add sched.enable sched.disable sched.on sched.off \
               sched.daysAll sched.day.0 sched.day.6 sched.confirmRemove sched.empty sched.manualHint \
               job.scheduleAdd job.scheduleRemove job.scheduleToggle; do
        grep -q "\"$key\"" "$PROJECT_ROOT/webroot/js/lang/$lang.js" \
            && pass "$lang carries $key" || fail "$lang has no $key"
    done
done

# A window that applied only partly must not be shown as simply in force.
grep -q 'partly applied' "$PROJECT_ROOT/webroot/js/ui.js" \
    && pass "the card reads the partly-applied line from the status" \
    || fail "the card ignores a partly-applied window"
for lang in en ar; do
    grep -q '"sched.partly"' "$PROJECT_ROOT/webroot/js/lang/$lang.js" \
        && pass "$lang says a window applied only partly" || fail "$lang has no sched.partly"
done

finish
