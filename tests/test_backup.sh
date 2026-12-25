#!/bin/sh
# Backup: export the module's state to one text file, check it, restore it.
#
# The properties worth testing are the ones that decide whether a restore is
# safe: the file is a whitelist of policy files, a version this build does not
# know is refused, a crafted name cannot write outside the two directories,
# and an import keeps the state it replaced so a wrong restore can be undone.
set -u
. "$(dirname "$0")/lib.sh"
write_fixtures

CONF="$STATE/data/global.conf"
BK="$TMP/backup.txt"

# (a) a round trip: export, change things, import, and the state is back
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1 || fail "setup apply failed"
assert_eq "$(sed -n 's/^LIMIT_KPS=//p' "$CONF")" "512" "the policy is set before the backup"
run_script backup.sh export "$BK" >/dev/null 2>&1 && pass "export writes a file" || fail "export failed"
[ -f "$BK" ] && pass "the backup file exists" || fail "no backup file"
assert_eq "$(head -n 1 "$BK")" "SCGKEG-BACKUP 1" "the header carries the schema version"

run_script qos_engine.sh apply-global 1024 wlan1 >/dev/null 2>&1
assert_eq "$(sed -n 's/^LIMIT_KPS=//p' "$CONF")" "1024" "the policy changed after the backup"
run_script backup.sh import "$BK" >/dev/null 2>&1 && pass "import succeeded" || fail "import failed"
assert_eq "$(sed -n 's/^LIMIT_KPS=//p' "$CONF")" "512" "import restored the recorded policy"

# (b) the import keeps what it replaced
ls -d "$STATE"/data/backup-* >/dev/null 2>&1 && pass "the replaced state was kept" || fail "no copy of the replaced state"

# (c) verify reports the files without writing anything
before=$(sed -n 's/^LIMIT_KPS=//p' "$CONF")
out=$(run_script backup.sh verify "$BK" 2>&1)
assert_contains "$out" "data/global.conf" "verify lists the files it carries"
assert_eq "$(sed -n 's/^LIMIT_KPS=//p' "$CONF")" "$before" "verify changed nothing"

# (d) a version this build does not know is refused, not guessed
sed '1s/.*/SCGKEG-BACKUP 99/' "$BK" > "$TMP/v99.txt"
run_script backup.sh verify "$TMP/v99.txt" >/dev/null 2>&1 && fail "an unknown version verified" || pass "an unknown version is refused"
run_script backup.sh import "$TMP/v99.txt" >/dev/null 2>&1 && fail "an unknown version imported" || pass "an unknown version is refused on import"

# (e) a truncated file is refused: no end marker means it cannot be trusted
head -n 3 "$BK" > "$TMP/truncated.txt"
run_script backup.sh verify "$TMP/truncated.txt" >/dev/null 2>&1 && fail "a truncated backup verified" || pass "a truncated backup is refused"

# (f) a crafted name cannot write outside config/ and data/
{
    printf 'SCGKEG-BACKUP 1\n'
    printf -- '--- file: data/../../evil.conf\n'
    printf 'x\n\n'
    printf -- '--- end\n'
} > "$TMP/evil.txt"
run_script backup.sh verify "$TMP/evil.txt" >/dev/null 2>&1 && fail "a path traversal name verified" || pass "a path traversal name is refused"
run_script backup.sh import "$TMP/evil.txt" >/dev/null 2>&1 && fail "a path traversal name imported" || pass "a path traversal name is refused on import"
[ -f "$STATE/evil.conf" ] && fail "a file was written outside the state directory" || pass "nothing was written outside the state directory"

# (g) the backup file is private
mode=$(ls -l "$BK" | cut -c1-10)
assert_eq "$mode" "-rw-------" "the backup file is 0600"

# (h) the list is a whitelist, not a directory walk
list=$(run_script backup.sh list 2>&1)
assert_contains "$list" "config/settings.conf" "settings are carried"
assert_contains "$list" "data/global.conf" "the policy is carried"
assert_not_contains "$list" "audit.log" "the audit trail is not carried"
assert_not_contains "$list" "service.log" "logs are not carried"

finish
