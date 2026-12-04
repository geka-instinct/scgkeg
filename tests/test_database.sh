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

run_script database.sh backup >/dev/null 2>&1 && pass "backup created" || fail "backup failed"
printf 'BROKEN=1\n' > "$STATE/config/settings.conf"
run_script database.sh repair >/dev/null 2>&1 && pass "repair ran" || fail "repair failed"
assert_eq "$(run_script database.sh get settings interval)" "60" "repair restored the backup"

run_script database.sh set nosuchfile key value >/dev/null 2>&1 && fail "unknown file accepted" || pass "unknown file refused"
run_script database.sh set settings 'bad key' value >/dev/null 2>&1 && fail "invalid key accepted" || pass "invalid key refused"

finish
