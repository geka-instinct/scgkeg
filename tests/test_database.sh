#!/bin/sh
# Persistence: values, escaping, replacement, backup and repair.
set -u
. "$(dirname "$0")/lib.sh"

run_script database.sh init >/dev/null 2>&1 && pass "init" || fail "init failed"
[ -f "$STATE/config/schema.version" ] && pass "schema marker" || fail "schema marker missing"

run_script database.sh set settings interval 45 >/dev/null 2>&1
assert_eq "$(run_script database.sh get settings interval)" "45" "set/get"

run_script database.sh set settings note 'pipe | value with spaces' >/dev/null 2>&1
assert_eq "$(run_script database.sh get settings note)" 'pipe | value with spaces' "separator is escaped"

run_script database.sh set settings interval 60 >/dev/null 2>&1
assert_eq "$(run_script database.sh get settings interval)" "60" "value replaced"
assert_eq "$(grep -c '^interval=' "$STATE/config/settings.conf")" "1" "no duplicate keys"

run_script database.sh delete settings note >/dev/null 2>&1
run_script database.sh get settings note >/dev/null 2>&1 && fail "deleted key still readable" || pass "key deleted"
# A delete rewrites the file through a temp file; the mode must stay 0600
# (V2-I: the doctor enforces 0600 on state files).
assert_eq "$(stat -c %a "$STATE/config/settings.conf")" "600" "delete keeps the state file at 0600"

run_script database.sh backup >/dev/null 2>&1 && pass "backup created" || fail "backup failed"
printf 'BROKEN=1\n' > "$STATE/config/settings.conf"
run_script database.sh repair >/dev/null 2>&1 && pass "repair ran" || fail "repair failed"
assert_eq "$(run_script database.sh get settings interval)" "60" "repair restored the backup"
assert_eq "$(stat -c %a "$STATE/config/settings.conf")" "600" "repair restores the state file at 0600"

run_script database.sh set nosuchfile key value >/dev/null 2>&1 && fail "unknown file accepted" || pass "unknown file refused"
run_script database.sh set settings 'bad key' value >/dev/null 2>&1 && fail "invalid key accepted" || pass "invalid key refused"

finish
