#!/bin/sh
# Moving the module's state out and back: the bundle carries the settings a
# user would hate to set again, never a secret, and an import that is wrong at
# its last file leaves the device exactly as it was.
set -u
. "$(dirname "$0")/lib.sh"
write_fixtures

DATA="$SCGKEG_DATA_DIR"
CONF="$SCGKEG_CONFIG_DIR"
mkdir -p "$DATA" "$CONF"

seed() {
    printf 'LIMIT_KPS=2048\n' > "$DATA/global.conf"
    printf 'aa:bb:cc:dd:ee:01|192.168.43.5|1M|online\n' > "$DATA/devices.conf"
    printf 'groups.conf\n' > "$DATA/groups.conf"
    printf 'theme=dark\n' > "$CONF/settings.conf"
    printf '1\n' > "$CONF/schema.version"
}
seed

BUNDLE="$TMP/b1.txt"
out=$(run_script transfer.sh export "$BUNDLE" 2>&1)
assert_contains "$out" "Exported 4 files" "export says how many files it wrote"
[ -f "$BUNDLE" ] && pass "export wrote the bundle" || fail "export wrote no bundle"

assert_eq "$(head -n 1 "$BUNDLE")" "SCGKEG-STATE 1" "the bundle names its format on the first line"
assert_contains "$(cat "$BUNDLE")" "version=$(sed -n 's/^version=//p' "$PROJECT_ROOT/module.prop")" \
    "the bundle records the module version it came from"
assert_eq "$(stat -c %a "$BUNDLE")" "600" "the bundle is 0600 like every other state file"

# The default path is somewhere a phone can reach, not the state directory.
out=$(run_script transfer.sh export 2>&1)
default_bundle=$(printf '%s' "$out" | sed -n 's/.*to \(.*\)$/\1/p' | head -n 1)
case "$default_bundle" in
    "$SCGKEG_DIAG_DIR"/scgkeg-state-*.txt) pass "the default bundle lands where the user can reach it" ;;
    *) fail "the default bundle path is unexpected: $default_bundle" ;;
esac

# A bundle is for carrying, so it must not carry the things that identify or
# log this device.
printf 'token\n' > "$DATA/portal.token"
printf 'snapshot\n' > "$DATA/qos.snapshot"
printf 'clients\n' > "$DATA/clients.snapshot"
printf 'samples\n' > "$DATA/analytics.samples"
printf 'audit\n' > "$DATA/audit.log"
run_script transfer.sh export "$TMP/b2.txt" >/dev/null 2>&1
for secret in portal.token qos.snapshot clients.snapshot analytics.samples audit.log; do
    if grep -q ">>>FILE $secret " "$TMP/b2.txt"; then
        fail "the bundle carries $secret"
    else
        pass "the bundle leaves $secret behind"
    fi
done

# inspect reads and changes nothing.
before=$(cat "$DATA"/*.conf "$CONF"/*.conf 2>/dev/null | sha256sum)
out=$(run_script transfer.sh inspect "$BUNDLE" 2>&1)
after=$(cat "$DATA"/*.conf "$CONF"/*.conf 2>/dev/null | sha256sum)
assert_eq "$before" "$after" "inspect changes no state"
assert_contains "$out" "global.conf" "inspect lists the files in the bundle"
assert_contains "$out" "This version can import it." "inspect says whether this version can read it"
assert_contains "$out" "checksum:    matches" "inspect reports the checksum"

# Round trip.
printf 'LIMIT_KPS=4096\n' > "$DATA/global.conf"
out=$(run_script transfer.sh import "$BUNDLE" 2>&1)
assert_contains "$out" "Imported 1 file(s)" "import replaces the file that differs"
assert_contains "$out" "replaced: global.conf" "import names what it replaced"
assert_eq "$(cat "$DATA/global.conf")" "LIMIT_KPS=2048" "the imported value is the one from the bundle"
assert_contains "$out" "were not touched" "import says the running rules were not changed"
ls -d "$SCGKEG_STATE_DIR"/backup/* >/dev/null 2>&1 \
    && pass "import takes a database backup first" || fail "import took no backup"

# A second import of the same bundle has nothing to do, and says so.
out=$(run_script transfer.sh import "$BUNDLE" 2>&1)
assert_contains "$out" "Imported 0 file(s)" "re-importing the same bundle changes nothing"

# Damage: one edited byte in the body.
printf 'LIMIT_KPS=7777\n' > "$DATA/global.conf"
sed 's/LIMIT_KPS=2048/LIMIT_KPS=9999/' "$BUNDLE" > "$TMP/tampered.txt"
out=$(run_script transfer.sh import "$TMP/tampered.txt" 2>&1)
assert_contains "$out" "checksum does not match" "an edited bundle is refused"
assert_eq "$(cat "$DATA/global.conf")" "LIMIT_KPS=7777" "a refused bundle leaves the state alone"

# Damage: the file stopped arriving halfway.
sed '$d' "$BUNDLE" > "$TMP/truncated.txt"
out=$(run_script transfer.sh import "$TMP/truncated.txt" 2>&1)
assert_contains "$out" "no closing checksum" "a truncated bundle is refused"

# A bundle from a newer schema is not guessed at.
resum() {
    # resum FILE: rewrite the trailer checksum after an edit.
    body="$1.body"
    sed '$d' "$1" > "$body"
    sum=$(sha256sum "$body" | cut -d' ' -f1)
    cp "$body" "$1"
    printf '>>>SUM %s\n' "$sum" >> "$1"
    rm -f "$body"
}
sed 's/^schema=1$/schema=2/' "$BUNDLE" > "$TMP/newer-schema.txt"
resum "$TMP/newer-schema.txt"
out=$(run_script transfer.sh import "$TMP/newer-schema.txt" 2>&1)
assert_contains "$out" "written by schema 2" "a newer schema is refused"
assert_eq "$(cat "$DATA/global.conf")" "LIMIT_KPS=7777" "the newer-schema refusal changes nothing"

# A name the module does not keep is refused, not written.
sed 's|^>>>ENDSCGKEG$|>>>FILE evil.conf 1 x\nwhatever\n>>>END evil.conf\n>>>ENDSCGKEG|' "$BUNDLE" > "$TMP/evil.txt"
resum "$TMP/evil.txt"
out=$(run_script transfer.sh import "$TMP/evil.txt" 2>&1)
assert_contains "$out" "does not keep" "a bundle naming a foreign file is refused"
[ -e "$DATA/evil.conf" ] && fail "the refused bundle wrote evil.conf" || pass "the refused bundle wrote nothing"

# A bundle from a newer module needs --force, and says what forcing costs.
sed 's/^versionCode=.*/versionCode=999999/' "$BUNDLE" > "$TMP/newer.txt"
resum "$TMP/newer.txt"
out=$(run_script transfer.sh import "$TMP/newer.txt" 2>&1)
assert_contains "$out" "newer module" "a newer module's bundle needs --force"
out=$(run_script transfer.sh import "$TMP/newer.txt" --force 2>&1)
assert_contains "$out" "Forcing an import" "force proceeds, and says so"

# A target that is not a regular file is refused before anything is written.
printf 'LIMIT_KPS=5555\n' > "$DATA/global.conf"
rm -f "$DATA/groups.conf"
mkdir -p "$DATA/groups.conf"
out=$(run_script transfer.sh import "$BUNDLE" 2>&1)
assert_contains "$out" "not a regular file" "a directory in a state file's place is refused"
assert_eq "$(cat "$DATA/global.conf")" "LIMIT_KPS=5555" "the refusal left the other files alone"
rmdir "$DATA/groups.conf"

# A bundle is a file someone hands you. A marker with no fields after the name
# is invisible to the list of announced names, and an extractor that trusts it
# would write to whatever path it names, as root. Every one of these must be
# refused whole, and nothing may appear outside the state directory.
craft() {
    # craft FILE MARKER-BLOCK (the block is one line, with \n for newlines)
    python3 - "$1" "$2" <<'PY2'
import sys, hashlib
out, extra = sys.argv[1], sys.argv[2].replace("\\n", "\n")
good = "LIMIT_KPS=2048\n"
body = "SCGKEG-STATE 1\nmodule=scgkeg\nversion=v1.6.1\nversionCode=161001\nschema=1\n"
body += "created=2026-12-26T00:00:00Z\nfiles=1\n"
body += ">>>FILE global.conf 1 " + hashlib.sha256(good.encode()).hexdigest() + "\n"
body += good + ">>>END global.conf\n"
body += extra
body += ">>>ENDSCGKEG\n"
open(out, "w").write(body + ">>>SUM %s\n" % hashlib.sha256(body.encode()).hexdigest())
PY2
}

ESCAPE="$TMP/escaped-by-bundle"
rm -f "$ESCAPE"
craft "$TMP/hidden-path.txt" '>>>FILE ../../escaped-by-bundle\nPWNED\n>>>END ../../escaped-by-bundle\n'
out=$(run_script transfer.sh import "$TMP/hidden-path.txt" 2>&1)
assert_contains "$out" "malformed" "a marker with no fields after the name is refused"
[ -e "$ESCAPE" ] && fail "the bundle wrote a file outside the state directory" || pass "nothing was written outside the state directory"

craft "$TMP/glob-name.txt" '>>>FILE *\nPWNED\n>>>END *\n'
out=$(run_script transfer.sh import "$TMP/glob-name.txt" 2>&1)
assert_contains "$out" "refusing the whole bundle" "a marker naming a glob is refused"

craft "$TMP/mismatch.txt" '>>>FILE global.conf 1 x\nPWNED\n>>>END devices.conf\n'
out=$(run_script transfer.sh import "$TMP/mismatch.txt" 2>&1)
assert_contains "$out" "does not match" "a closing marker that names another file is refused"

craft "$TMP/absolute.txt" '>>>FILE /tmp/absolute-write\nPWNED\n>>>END /tmp/absolute-write\n'
out=$(run_script transfer.sh import "$TMP/absolute.txt" 2>&1)
assert_contains "$out" "refusing the whole bundle" "a marker naming an absolute path is refused"
[ -e /tmp/absolute-write ] && fail "an absolute path from a bundle was written" || pass "no absolute path from a bundle was written"

# The ordinary bundle still imports after all that.
out=$(run_script transfer.sh import "$BUNDLE" 2>&1)
assert_contains "$out" "Imported" "a valid bundle still imports after the refusals"

# Not a bundle at all.
printf 'hello\n' > "$TMP/notabundle.txt"
out=$(run_script transfer.sh import "$TMP/notabundle.txt" 2>&1)
assert_contains "$out" "not a bundle this version can read" "a random file is refused"
out=$(run_script transfer.sh import "$TMP/missing.txt" 2>&1)
assert_contains "$out" "no such bundle" "a missing file is named as missing"

# Every command is in the usage text, and an unknown one says so.
out=$(run_script transfer.sh nonsense 2>&1)
assert_contains "$out" "export [FILE]|" "usage lists export"
assert_contains "$out" "import FILE" "usage lists import"
assert_contains "$out" "inspect FILE" "usage lists inspect"

finish
