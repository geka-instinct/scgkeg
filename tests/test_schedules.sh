#!/bin/sh
# Schedules: the store. Named time windows with their own limits.
#
# Nothing here applies anything - this file only holds and validates the
# records, so a damaged store can never change shaping. The tests pin what is
# refused as much as what is accepted: a window that crosses midnight, a
# schedule with no limit, a duplicate name, and a damaged line.
set -u
. "$(dirname "$0")/lib.sh"
mkdir -p "$STATE/data"

S="$STATE/data/schedules.conf"

# (a) a schedule can be added and listed
run_script schedules.sh add school all 08:00 16:00 512 >/dev/null 2>&1 \
    && pass "a schedule can be added" || fail "add failed"
assert_contains "$(run_script schedules.sh list 2>&1)" "school|all|08:00|16:00|512|0|1" "the record carries every field"

# (b) rates are normalised through the shared parser
run_script schedules.sh add evening 1,2,3 18:00 22:00 1M 256 >/dev/null 2>&1
assert_contains "$(run_script schedules.sh show evening 2>&1)" "evening|1,2,3|18:00|22:00|1024|256|1" "1M becomes 1024 and the upload limit is kept"

# (c) what is refused
run_script schedules.sh add school all 09:00 10:00 512 >/dev/null 2>&1 && fail "a duplicate name is accepted" || pass "a duplicate name is refused"
run_script schedules.sh add night all 22:00 06:00 512 >/dev/null 2>&1 && fail "a window across midnight is accepted" || pass "a window across midnight is refused"
run_script schedules.sh add bad "8-9" 08:00 09:00 512 >/dev/null 2>&1 && fail "bad days are accepted" || pass "bad days are refused"
run_script schedules.sh add bad2 all 8:00 09:00 512 >/dev/null 2>&1 && fail "a single-digit hour is accepted" || pass "a single-digit hour is refused"
run_script schedules.sh add bad3 all 08:00 09:00 0 >/dev/null 2>&1 && fail "a schedule with no limit is accepted" || pass "a schedule with no limit is refused"
run_script schedules.sh add "bad name" all 08:00 09:00 512 >/dev/null 2>&1 && fail "a name with a space is accepted" || pass "a name with a space is refused"
run_script schedules.sh add bad4 all 08:00 09:00 nonsense >/dev/null 2>&1 && fail "an invalid rate is accepted" || pass "an invalid rate is refused"

# (d) a refused add leaves the file exactly as it was
assert_eq "$(wc -l < "$S" | tr -d ' ')" "2" "refusals did not write a line"

# (e) enable, disable, remove
run_script schedules.sh disable school >/dev/null 2>&1 && pass "a schedule can be disabled" || fail "disable failed"
assert_contains "$(run_script schedules.sh show school 2>&1)" "|0" "the flag is 0 after disable"
run_script schedules.sh enable school >/dev/null 2>&1
assert_contains "$(run_script schedules.sh show school 2>&1)" "|1" "the flag is 1 after enable"
run_script schedules.sh remove evening >/dev/null 2>&1 && pass "a schedule can be removed" || fail "remove failed"
run_script schedules.sh show evening >/dev/null 2>&1 && fail "a removed schedule is still there" || pass "the removed schedule is gone"
run_script schedules.sh remove nothing >/dev/null 2>&1 && fail "removing a missing schedule succeeds" || pass "removing a missing schedule is refused"

# (f) validate: sound file says OK, a damaged line is named
assert_eq "$(run_script schedules.sh validate 2>&1)" "OK" "a sound file validates"
printf 'broken|all|08:00\n' >> "$S"
run_script schedules.sh validate >/dev/null 2>&1 && fail "a damaged line validates" || pass "a damaged line is caught"
printf 'school|all|08:00|16:00|512|0|1\n' > "$S"
assert_eq "$(run_script schedules.sh validate 2>&1)" "OK" "the file validates again once repaired"

# (g) the store is private and changes are logged
mode=$(ls -l "$S" | cut -c1-10)
assert_eq "$mode" "-rw-------" "the schedule file is 0600"
[ -f "$STATE/data/schedules.log" ] && pass "changes are logged" || fail "changes are not logged"

# (i) which window is in force: read-only, and the boundaries are exact
printf 'school|all|08:00|16:00|512|0|1\nfriday|5|08:00|16:00|256|0|1\n' > "$S"
assert_eq "$(run_script schedules.sh active '2026-12-25 10:00:00' 2>/dev/null | head -n 1)" "school|512|0|16:00" "a window is active inside its hours"
assert_eq "$(run_script schedules.sh active '2026-12-25 07:59:00' 2>/dev/null)" "" "a window is not active before it starts"
assert_eq "$(run_script schedules.sh active '2026-12-25 16:00:00' 2>/dev/null)" "" "a window is not active at its end"
assert_eq "$(run_script schedules.sh active '2026-12-25 15:59:00' 2>/dev/null | wc -l | tr -d ' ')" "2" "both windows are active one minute before the end"

# Day numbers: 2026-12-25 is a Friday (5), 2026-12-24 is a Thursday (4).
assert_contains "$(run_script schedules.sh active '2026-12-25 10:00:00' 2>/dev/null)" "friday|" "a Friday window is active on Friday"
assert_not_contains "$(run_script schedules.sh active '2026-12-24 10:00:00' 2>/dev/null)" "friday|" "a Friday window is not active on Thursday"

# A disabled window is never in force.
run_script schedules.sh disable school >/dev/null 2>&1
assert_not_contains "$(run_script schedules.sh active '2026-12-25 10:00:00' 2>/dev/null)" "school|" "a disabled window is not in force"
run_script schedules.sh enable school >/dev/null 2>&1

run_script schedules.sh active '2026-12-25' >/dev/null 2>&1 && fail "a bare date is accepted as a time" || pass "a bare date is refused"

# Reading never writes.
before=$(cat "$S")
run_script schedules.sh active '2026-12-25 10:00:00' >/dev/null 2>&1
assert_eq "$(cat "$S")" "$before" "asking which window is active writes nothing"

# (h) nothing here touches the engine
grep -q 'qos_engine' "$PROJECT_ROOT/scripts/schedules.sh" \
    && fail "the store calls the engine" || pass "the store never calls the engine"

finish
