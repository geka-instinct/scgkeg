#!/bin/sh
# The upgrade guard: a backup taken when the module version changes, before
# anything else reads the state.
#
# What matters is what it does NOT do: a fresh install writes no backup, an
# unchanged version writes nothing, and a backup that cannot be written must
# not fail the supervisor cycle.
set -u
. "$(dirname "$0")/lib.sh"
write_fixtures
mkdir -p "$STATE/data"

PROP="$TMP/module.prop"
SEEN="$STATE/data/version.seen"

# (a) fresh install: the version is recorded, nothing is backed up
printf 'id=scgkeg\nversion=v1.0.0\n' > "$PROP"
SCGKEG_ROOT="$TMP" run_script upgrade_guard.sh check >/dev/null 2>&1 && pass "the first check succeeds" || fail "the first check failed"
assert_eq "$(cat "$SEEN" 2>/dev/null)" "v1.0.0" "the version is recorded on a fresh install"
[ -d "$STATE/data/backups" ] && fail "a fresh install made a backup" || pass "a fresh install makes no backup"

# (b) the same version again: nothing happens
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1
SCGKEG_ROOT="$TMP" run_script upgrade_guard.sh check >/dev/null 2>&1
[ -d "$STATE/data/backups" ] && fail "an unchanged version made a backup" || pass "an unchanged version makes no backup"

# (c) a version change: the state is backed up before anything else
printf 'id=scgkeg\nversion=v1.1.0\n' > "$PROP"
SCGKEG_ROOT="$TMP" run_script upgrade_guard.sh check >/dev/null 2>&1 && pass "the upgrade check succeeds" || fail "the upgrade check failed"
assert_eq "$(cat "$SEEN")" "v1.1.0" "the new version is recorded"
backup="$STATE/data/backups/pre-v1.0.0-to-v1.1.0.txt"
[ -f "$backup" ] && pass "a backup is written on a version change" || fail "no backup after a version change"
assert_contains "$(cat "$backup" 2>/dev/null)" "SCGKEG-BACKUP 1" "the backup is a real backup file"
assert_contains "$(cat "$backup" 2>/dev/null)" "LIMIT_KPS=512" "the backup carries the policy in force"

# (d) the backup is in the audit trail
run_script audit.sh history 20 2>/dev/null | grep -q 'upgrade.backup' \
    && pass "the upgrade backup is recorded in the audit trail" || fail "the upgrade backup is not recorded"

# (e) only the newest few backups are kept
for v in v1.2.0 v1.3.0 v1.4.0 v1.5.0; do
    printf 'id=scgkeg\nversion=%s\n' "$v" > "$PROP"
    SCGKEG_ROOT="$TMP" run_script upgrade_guard.sh check >/dev/null 2>&1
done
count=$(ls -1 "$STATE/data/backups" | wc -l | tr -d ' ')
[ "$count" -le 3 ] && pass "old backups are pruned, $count kept" || fail "$count backups kept"

# (f) a backup that cannot be written does not fail the run
printf 'id=scgkeg\nversion=v9.0.0\n' > "$PROP"
chmod 500 "$STATE/data/backups" 2>/dev/null
SCGKEG_ROOT="$TMP" run_script upgrade_guard.sh check >/dev/null 2>&1 && pass "a failed backup does not fail the check" || fail "a failed backup failed the check"
chmod 700 "$STATE/data/backups" 2>/dev/null
assert_eq "$(cat "$SEEN")" "v9.0.0" "the version is recorded even when the backup fails"

# (g) status answers without changing anything
out=$(SCGKEG_ROOT="$TMP" run_script upgrade_guard.sh status 2>&1)
assert_contains "$out" "version seen: v9.0.0" "status reports the version seen"

finish
