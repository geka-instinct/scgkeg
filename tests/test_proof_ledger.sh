#!/bin/sh
# PROOF: proof-ledger-generated — every declared claim reaches the ledger
# PROOF: proof-ledger-honest — the ledger names what it cannot prove and does not claim device proof
# PROOF: proof-ledger-in-sync — the committed ledger is checked against what the tests declare
set -u
. "$(dirname "$0")/lib.sh"
write_fixtures

LEDGER="$PROJECT_ROOT/scripts/proof_ledger.sh"
OUT="$TMP/PROOF-LEDGER.md"

# The ledger exists because a green suite was being read as a working feature.
# These assertions are about what it refuses to say, as much as what it says.
sh "$LEDGER" generate --out "$OUT" >"$TMP/gen.out" 2>"$TMP/gen.err"
assert_eq "$?" "0" 'the ledger generator runs'
[ -f "$OUT" ] && pass 'the ledger file is written' || fail 'the ledger file was not written'
assert_eq "$(wc -l < "$TMP/gen.err" | tr -d ' ')" "0" 'the generator writes nothing to stderr'

# Every claim declared in a test file must appear, with the test that proves it.
declared=$(grep -h '^# PROOF:' "$PROJECT_ROOT"/tests/test_*.sh 2>/dev/null | sed -n 's/^# PROOF:[[:space:]]*//p' | wc -l | tr -d ' ')
listed=$(grep -c '^| `' "$OUT" 2>/dev/null || true)
assert_eq "$listed" "$declared" 'the ledger lists exactly the declared claims, no more and no fewer'
assert_contains "$(cat "$OUT")" '| `portal-trial-expiry-removal` | `test_portal` |' 'a declared claim is listed with the test that proves it'
if grep -q '^| `[^`]*` | `[^`]*` | [-—]' "$OUT" 2>/dev/null; then
    fail 'a claim text kept the separator in front of it'
else
    pass 'the claim text carries no separator'
fi

# Honesty: without a run it says unverified, and it always says what it cannot prove.
assert_contains "$(cat "$OUT")" 'unverified' 'a claim whose suite was not run is marked unverified'
assert_contains "$(cat "$OUT")" 'unknown (no device record supplied)' 'with no device record the ledger refuses to imply device proof'
assert_contains "$(cat "$OUT")" '## What this ledger cannot prove' 'the ledger has a section for what it cannot prove'
assert_contains "$(cat "$OUT")" 'upload especially' 'and names the upload path as unproven'

# A test file with no declaration is reported, not silently skipped: silence
# is the failure this ledger exists to end. Shown on a fixture tree so the
# assertion keeps working when every real suite gains a declaration.
fixture="$TMP/fixture-tests"
mkdir -p "$fixture"
printf '#!/bin/sh\n# PROOF: fixture-declared \xe2\x80\x94 the fixture claim\n' > "$fixture/test_fixture_declared.sh"
printf '#!/bin/sh\nprintf "nothing declared here\\n"\n' > "$fixture/test_fixture_undeclared.sh"
sh "$LEDGER" generate --tests-dir "$fixture" --out "$TMP/fixture.md" >/dev/null 2>&1
assert_contains "$(cat "$TMP/fixture.md")" '`test_fixture_undeclared` declares no claim' 'a test with no declaration is named in the ledger'
assert_contains "$(cat "$TMP/fixture.md")" '| `fixture-declared` | `test_fixture_declared` |' 'a declared claim in the same fixture tree is listed'
assert_not_contains "$(cat "$TMP/fixture.md")" '`test_fixture_declared` declares no claim' 'and the declared fixture test is not called undeclared'

# The device line changes only when a record is supplied.
printf 'sweet2 — Qualcomm, kernel 4.19, iproute2 5.10\n' > "$TMP/device.txt"
sh "$LEDGER" generate --device "$TMP/device.txt" --out "$OUT" >/dev/null 2>&1
assert_contains "$(cat "$OUT")" 'sweet2' 'a supplied device record is carried into the ledger'
assert_not_contains "$(cat "$OUT")" 'unknown (no device record supplied)' 'and replaces the unknown line'

# Drift: the committed ledger is the copy people read. If it no longer matches
# what the tests declare, that has to fail here instead of being discovered by
# whoever trusted the file.
committed="$PROJECT_ROOT/docs/PROOF-LEDGER.md"
sh "$LEDGER" check >/dev/null 2>"$TMP/check.err"
assert_eq "$?" "0" 'the committed ledger matches the claims the tests declare'

# A hand edit anywhere has to fail, not just a claim that went missing: the
# header is what tells a reader what this file does not prove.
sed '5,8d' "$committed" > "$TMP/edited-header.md"
sh "$LEDGER" check --out "$TMP/edited-header.md" >/dev/null 2>"$TMP/edited-header.err"
assert_eq "$?" "1" 'a hand edit to the header fails the check'
assert_contains "$(cat "$TMP/edited-header.err")" 'is not what the generator produces' 'and says the file is not what the generator produces'

# The claim this change rests on: a result number edited on one side only has
# to fail. Change it in the table alone, then in the provenance alone. The
# number is read from the committed file rather than written here: a branch
# that legitimately regenerates the ledger moves that number, and a hard-coded
# one would then match nothing and leave the check passing while proving
# nothing.
RES=$(sed -n 's/^result: test_portal|\(.*\)$/\1/p' "$committed" | head -n 1)
[ -n "$RES" ] || fail 'the committed ledger records no result for test_portal'
sed "0,/$RES/s//999 passed, 0 failed/" "$committed" > "$TMP/edited-table.md"
sh "$LEDGER" check --out "$TMP/edited-table.md" >/dev/null 2>"$TMP/edited-table.err"
assert_eq "$?" "1" 'a result number edited in the table alone fails the check'

sed "s/^result: test_portal|$RES\$/result: test_portal|999 passed, 0 failed/" "$committed" > "$TMP/edited-prov.md"
sh "$LEDGER" check --out "$TMP/edited-prov.md" >/dev/null 2>"$TMP/edited-prov.err"
assert_eq "$?" "1" 'a result number edited in the provenance block alone fails the check'

grep -v '^result: ' "$committed" > "$TMP/no-provenance.md"
sh "$LEDGER" check --out "$TMP/no-provenance.md" >/dev/null 2>"$TMP/no-provenance.err"
assert_eq "$?" "1" 'a file whose provenance block was edited away fails the check'

grep -v 'quota-grant' "$committed" > "$TMP/missing.md"
sh "$LEDGER" check --out "$TMP/missing.md" >/dev/null 2>"$TMP/missing.err"
assert_eq "$?" "1" 'a ledger missing a declared claim fails the check'
assert_contains "$(cat "$TMP/missing.err")" 'quota-grant' 'and names the claim it is missing'

{ cat "$committed"; printf '| `ghost-claim` | `test_ghost` | nothing declares this | unverified |\n'; } > "$TMP/stale.md"
sh "$LEDGER" check --out "$TMP/stale.md" >/dev/null 2>"$TMP/stale.err"
assert_eq "$?" "1" 'a ledger listing a claim nothing declares fails the check'
assert_contains "$(cat "$TMP/stale.err")" 'ghost-claim' 'and names the stale claim'

finish
