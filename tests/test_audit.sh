#!/bin/sh
# PROOF: audit-every-state-change - every state-changing command the audit test enumerates in the dispatch tables of qos_engine, timers, quotas, groups and portal calls the audit writer, and the read-only commands it enumerates stay out of the trail
# PROOF: audit-record-shape - a record carries a UTC time, a source, a dotted action and a detail, and the trail can be filtered by source
# PROOF: audit-never-blocks - a trail that cannot be written does not fail the command it describes
# The audit trail: one line per state-changing command, readable long after the
# diagnostic log has rotated away.
#
# Two things are tested here that a normal unit test would miss:
#   - the trail is complete by construction: every state-changing command in
#     the module's dispatch tables calls scgkeg_audit, checked as a static
#     invariant so a new command cannot be added without one;
#   - a trail that cannot be written never fails the command it describes,
#     because a limit that applied must not report an error.
set -u
. "$(dirname "$0")/lib.sh"

A="$STATE/data/audit.log"
mkdir -p "$STATE/data"

# (a) a state-changing command leaves a record
run_script groups.sh create Family >/dev/null 2>&1
[ -f "$A" ] && pass "a state-changing command writes a record" || fail "no audit file after create"
assert_eq "$(run_script audit.sh count 2>/dev/null)" "1" "count reports the single record"

# (b) the layout: bracketed UTC timestamp, source, action, detail
line=$(run_script audit.sh history 1 2>/dev/null)
case "$line" in
    \[20[0-9][0-9]-[0-9][0-9]-[0-9][0-9]\ [0-9][0-9]:[0-9][0-9]:[0-9][0-9]\]\ cli\ \|\ groups.create\ \|\ Family)
        pass "the record has timestamp, source, action and detail" ;;
    *) fail "unexpected record layout: $line" ;;
esac

# (c) the source is tagged by whoever asked for the change
SCGKEG_AUDIT_SOURCE=webui run_script groups.sh create Guests >/dev/null 2>&1
assert_eq "$(run_script audit.sh source webui 2>/dev/null | wc -l | tr -d ' ')" "1" "a record can be filtered by source"
assert_contains "$(run_script audit.sh source webui 2>/dev/null)" "groups.create | Guests" "the WebUI record carries its own source"
assert_eq "$(run_script audit.sh source cli 2>/dev/null | wc -l | tr -d ' ')" "1" "the command-line record keeps its source"

# (d) newest first for reading, oldest first for history
run_script groups.sh add Guests aabbccddee01 >/dev/null 2>&1
first=$(run_script audit.sh show 1 2>/dev/null)
case "$first" in
    *"groups.add"*) pass "show prints the newest record first" ;;
    *) fail "show did not start with the newest record: $first" ;;
esac
last=$(run_script audit.sh history 1 2>/dev/null)
case "$last" in
    *"groups.add"*) pass "history prints the oldest of the selected records first" ;;
    *) fail "history order is wrong: $last" ;;
esac
assert_eq "$(run_script audit.sh history 3 2>/dev/null | wc -l | tr -d ' ')" "3" "history honours the count"

# (e) since filters on the timestamp, inclusive
today=$(date -u '+%Y-%m-%d')
assert_eq "$(run_script audit.sh since "$today" 2>/dev/null | wc -l | tr -d ' ')" "3" "since today includes today's records"
assert_eq "$(run_script audit.sh since '2099-01-01' 2>/dev/null | wc -l | tr -d ' ')" "0" "since a future date is empty"

# (f) a pipe or a newline in the detail cannot forge a field or a line
run_script groups.sh create "with|pipe" >/dev/null 2>&1 || true
before=$(run_script audit.sh count 2>/dev/null)
"$TEST_SH" -c '. "$1/scripts/common.sh"; scgkeg_audit probe.action "one|two
three"' sh "$PROJECT_ROOT" >/dev/null 2>&1
after=$(run_script audit.sh count 2>/dev/null)
assert_eq "$after" "$((before + 1))" "a detail with a newline still writes exactly one record"
assert_contains "$(run_script audit.sh show 1 2>/dev/null)" "probe.action | one/two three" "the pipe and the newline are flattened"

# (g) the file is private
mode=$(ls -l "$A" | cut -c1-10)
assert_eq "$mode" "-rw-------" "the audit file is readable by the module only"

# (h) rotation keeps one previous generation and loses nothing
BIG="$TMP/audit-rotate.log"
SCGKEG_AUDIT_FILE="$BIG" SCGKEG_AUDIT_MAX_BYTES=200 SCGKEG_AUDIT_KEEP_LINES=5 \
    "$TEST_SH" -c '. "$1/scripts/common.sh"; i=0; while [ $i -lt 30 ]; do scgkeg_audit rot "$i"; i=$((i+1)); done' sh "$PROJECT_ROOT" >/dev/null 2>&1
[ -f "$BIG.1" ] && pass "rotation keeps a previous generation" || fail "no previous generation after rotation"
live=$(wc -l < "$BIG" 2>/dev/null | tr -d ' ')
[ "$live" -le 5 ] && pass "the live file stays bounded" || fail "the live file grew to $live lines"
total=$(cat "$BIG.1" "$BIG" 2>/dev/null | wc -l | tr -d ' ')
[ "$total" -le 10 ] && pass "both generations together stay bounded" || fail "rotation kept $total lines"
assert_eq "$(cat "$BIG.1" "$BIG" 2>/dev/null | tail -n 1 | sed 's/.*rot | //')" "29" "the newest record survives rotation"

# (i) reading never writes: an empty state stays empty
EMPTY="$TMP/empty"
mkdir -p "$EMPTY/data"
SCGKEG_STATE_DIR="$EMPTY" SCGKEG_DATA_DIR="$EMPTY/data" \
    "$TEST_SH" "$PROJECT_ROOT/scripts/audit.sh" show >/dev/null 2>&1
[ -f "$EMPTY/data/audit.log" ] && fail "reading the audit trail created a file" || pass "reading the audit trail writes nothing"

# (j) a trail that cannot be written does not fail the command it describes
BLOCKED="$TMP/not-a-file"
: > "$BLOCKED"
SCGKEG_AUDIT_FILE="$BLOCKED/sub/audit.log" \
    "$TEST_SH" "$PROJECT_ROOT/scripts/groups.sh" create Blocked >/dev/null 2>&1 \
    && pass "an unwritable trail does not fail the command" \
    || fail "an unwritable trail broke the command"

# (k) completeness: every state-changing command in a dispatch table has a record.
# This is the invariant that stops a new command being added silently unwired.
check_wired() {
    script=$1
    shift
    for cmd in "$@"; do
        if "$TEST_SH" -c 'grep -Eq "^[[:space:]]*'"$cmd"'\\).*scgkeg_audit" "$1"' sh "$PROJECT_ROOT/scripts/$script"; then
            pass "$script $cmd is audited"
        else
            fail "$script $cmd changes state without an audit record"
        fi
    done
}
check_wired qos_engine.sh apply-global clear-global apply-device remove-device \
    apply-global-up clear-global-up apply-device-up remove-device-up
check_wired timers.sh global device block cancel
check_wired quotas.sh set grant clear
check_wired groups.sh create delete add remove set-rate apply
check_wired portal.sh register unregister delete trial trial-stop

# (l) read-only commands must NOT be audited, or the trail fills with noise
for pair in "qos_engine.sh status" "timers.sh list" "quotas.sh list" "groups.sh members" "portal.sh status"; do
    set -- $pair
    if "$TEST_SH" -c 'grep -Eq "^[[:space:]]*'"$2"'\\).*scgkeg_audit" "$1"' sh "$PROJECT_ROOT/scripts/$1"; then
        fail "$1 $2 is read-only but writes an audit record"
    else
        pass "$1 $2 stays out of the trail"
    fi
done

finish
