#!/bin/sh
# Backup: export the module's state to one text file, check it, restore it.
#
# PROOF: backup-partial-import-fails - an import that could not restore an entry exits non-zero instead of reporting success
# PROOF: backup-skip-list-named - a partial import names every entry it skipped and the reason, rather than failing in general
# PROOF: backup-export-under-the-lock - the export takes the module's single-writer lock, so it cannot read a file while a writer is changing it
# PROOF: backup-one-moment - every file in one backup comes from the same moment, taken under that lock, with a single creation stamp
# PROOF: backup-replaces-what-it-carries - a restore replaces the files the backup carries and leaves every other file as it was, and says so
# PROOF: backup-created-stamp-checked - the creation stamp is read and checked on verify and import, and a backup without a valid one is refused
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

# (i) a partial import is a failure with a named list, not a success with a note
{
    printf 'SCGKEG-BACKUP 1\n'
    printf 'created=2026-12-27 01:00:00\n'
    printf -- '--- file: data/global.conf\n'
    printf 'LIMIT_KPS=256\n\n'
    printf -- '--- file: data/../../evil.conf\n'
    printf 'x\n\n'
    printf -- '--- end\n'
} > "$TMP/partial.txt"
partial_out=$(run_script backup.sh import "$TMP/partial.txt" 2>&1)
partial_rc=$?
[ "$partial_rc" -ne 0 ] && pass "a partial import exits non-zero" || fail "a partial import reported success"
assert_contains "$partial_out" "skipped 1 entries" "the import declares how many entries it skipped"
assert_contains "$partial_out" "data/../../evil.conf" "the import names the entry it skipped"
assert_contains "$partial_out" "not a plain file in config/ or data/" "the import gives the reason the entry was skipped"
assert_contains "$partial_out" "the restore is incomplete" "the import says the restore is incomplete"
assert_eq "$(sed -n 's/^LIMIT_KPS=//p' "$CONF")" "256" "the entries it could restore were restored"

# (j) the restore replaces what the backup carries and leaves the rest alone
printf 'untouched=1\n' > "$STATE/data/group-members.conf"
{
    printf 'SCGKEG-BACKUP 1\n'
    printf 'created=2026-12-27 01:00:00\n'
    printf -- '--- file: data/global.conf\n'
    printf 'LIMIT_KPS=384\n\n'
    printf -- '--- end\n'
} > "$TMP/one-file.txt"
repl_out=$(run_script backup.sh import "$TMP/one-file.txt" 2>&1) || fail "a one-file import failed"
assert_eq "$(sed -n 's/^LIMIT_KPS=//p' "$CONF")" "384" "the file the backup carries was replaced"
assert_contains "$(cat "$STATE/data/group-members.conf" 2>/dev/null)" "untouched=1" "a file the backup does not carry is left as it was"
assert_contains "$repl_out" "the restore replaced the files in this backup" "the import states what it does to the rest of the state"

# (k) the export takes the lock, so it cannot read a half-written file
mkdir -p "$SCGKEG_RUN_DIR/state.lock" 2>/dev/null || true
printf '%s\n' "$$" > "$SCGKEG_RUN_DIR/state.lock/pid" 2>/dev/null || true
SCGKEG_LOCK_TIMEOUT=1 run_script backup.sh export "$TMP/locked.txt" >/dev/null 2>&1
locked_rc=$?
[ "$locked_rc" -ne 0 ] && pass "the export waits for the state lock instead of reading past it" || fail "the export ignored the state lock"
rm -rf "$SCGKEG_RUN_DIR/state.lock" 2>/dev/null || true
run_script backup.sh export "$TMP/locked.txt" >/dev/null 2>&1 && pass "the export runs once the lock is free" || fail "the export failed with the lock free"
assert_eq "$(grep -c '^created=' "$TMP/locked.txt")" "1" "one backup carries exactly one creation stamp"

# (m) a backup cannot write a file this build does not export. The whitelist is
# the format: without this gate any flat name under data/ is a legal entry, so a
# crafted bundle rewrites the audit trail, a probe verdict, the fair-share
# ceiling or the version guard's record, and the pre-import copy does not cover
# what it wrote.
printf 'keep\n' > "$STATE/data/audit.log"
{
    printf 'SCGKEG-BACKUP 1\n'
    printf 'created=2026-12-27 01:00:00\n'
    printf -- '--- file: data/audit.log\n'
    printf 'forged line\n\n'
    printf -- '--- file: data/fairshare.state\n'
    printf 'ceiling=999999\n\n'
    printf -- '--- file: data/version.seen\n'
    printf 'forged\n\n'
    printf -- '--- end\n'
} > "$TMP/crafted.txt"
run_script backup.sh verify "$TMP/crafted.txt" >/dev/null 2>&1 && fail "a crafted backup verified" || pass "a crafted backup is refused by verify"
crafted_out=$(run_script backup.sh import "$TMP/crafted.txt" 2>&1)
crafted_rc=$?
[ "$crafted_rc" -ne 0 ] && pass "a crafted import exits non-zero" || fail "a crafted import reported success"
assert_contains "$crafted_out" "this build does not export that file" "the import names why the entry was refused"
assert_eq "$(cat "$STATE/data/audit.log" 2>/dev/null)" "keep" "the audit trail was not rewritten by a backup"
[ -f "$STATE/data/fairshare.state" ] && fail "a crafted import wrote the fair-share state" || pass "the fair-share state was not written by a backup"
[ -f "$STATE/data/version.seen" ] && fail "a crafted import wrote the version guard's record" || pass "the version guard's record was not written by a backup"

# (l) the creation stamp is read and checked, not carried dead
{
    printf 'SCGKEG-BACKUP 1\n'
    printf -- '--- file: data/global.conf\n'
    printf 'LIMIT_KPS=512\n\n'
    printf -- '--- end\n'
} > "$TMP/nostamp.txt"
run_script backup.sh verify "$TMP/nostamp.txt" >/dev/null 2>&1 && fail "a backup with no creation stamp verified" || pass "a backup with no creation stamp is refused"
run_script backup.sh import "$TMP/nostamp.txt" >/dev/null 2>&1 && fail "a backup with no creation stamp imported" || pass "a backup with no creation stamp is refused on import"
{
    printf 'SCGKEG-BACKUP 1\n'
    printf 'created=yesterday\n'
    printf -- '--- file: data/global.conf\n'
    printf 'LIMIT_KPS=512\n\n'
    printf -- '--- end\n'
} > "$TMP/badstamp.txt"
run_script backup.sh verify "$TMP/badstamp.txt" >/dev/null 2>&1 && fail "a backup with a non-date stamp verified" || pass "a backup with a non-date stamp is refused"
verify_out=$(run_script backup.sh verify "$BK" 2>&1)
assert_contains "$verify_out" "created: " "verify prints the stamp it checked"

finish
