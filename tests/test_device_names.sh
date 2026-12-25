#!/bin/sh
# A name the owner gave a device: it beats the DHCP hostname in the listing,
# it survives a refresh that rewrites devices.conf, and a name that would need
# escaping is dropped rather than shown wrong.
set -u
. "$(dirname "$0")/lib.sh"
write_fixtures

DATA="$SCGKEG_DATA_DIR"
mkdir -p "$DATA"
printf 'ID|IP|MAC|STATE|INTERFACE|POLICY|QUOTA|LAST_SEEN|TIMER|VENDOR|NAME|BADGE\n' > /dev/null
printf '1|192.168.43.5|aa:bb:cc:dd:ee:01|online|wlan1|-|-|-|-|-|\n' > "$DATA/devices.conf"
printf 'aa:bb:cc:dd:ee:01 192.168.43.5 android-1f2e *\n' > "$TMP/leases"

out=$(run_script device_manager.sh name AA:BB:CC:DD:EE:01 "Sara phone" 2>&1)
assert_contains "$out" "Named aa:bb:cc:dd:ee:01" "a name is stored, and the MAC is normalised"
[ -f "$DATA/device.names" ] && pass "the names live in their own file" || fail "no names file"
assert_eq "$(stat -c %a "$DATA/device.names")" "600" "the names file is 0600"

names=$(run_script device_manager.sh names 2>&1)
assert_contains "$names" "aa:bb:cc:dd:ee:01|Sara phone" "names lists what was set"

# The listing shows the owner's name in the NAME column.
list=$(run_script device_manager.sh list 2>&1)
assert_contains "$list" "Sara phone" "the listing carries the name the owner gave"

# A refresh rewrites devices.conf; the name must not depend on that file.
printf '1|192.168.43.5|aa:bb:cc:dd:ee:01|online|wlan1|-|-|-|-|-|\n' > "$DATA/devices.conf"
list=$(run_script device_manager.sh list 2>&1)
assert_contains "$list" "Sara phone" "the name survives a rewritten device record"

# A name is not a place to smuggle markup or a separator into the listing.
out=$(run_script device_manager.sh name aa:bb:cc:dd:ee:01 'a|b<script>&x' 2>&1)
names=$(run_script device_manager.sh names 2>&1)
assert_not_contains "$names" "<script>" "markup is dropped from a name"
case "$names" in
    *"aa:bb:cc:dd:ee:01|"*"|"*) fail "a pipe survived into the names file" ;;
    *) pass "no separator survives into the names file" ;;
esac

# The listing strips anything that is not a letter, digit, space or separator:
# the name is shown in a table and must not need escaping anywhere it lands.
run_script device_manager.sh name aa:bb:cc:dd:ee:01 "Sara's phone" >/dev/null 2>&1
list=$(run_script device_manager.sh list 2>&1)
assert_contains "$list" "Saras phone" "an apostrophe is dropped from the listing, not escaped"
run_script device_manager.sh name aa:bb:cc:dd:ee:01 "Sara phone" >/dev/null 2>&1

# Clearing.
out=$(run_script device_manager.sh name aa:bb:cc:dd:ee:01 2>&1)
assert_contains "$out" "Cleared the name" "an empty name clears it"
assert_eq "$(run_script device_manager.sh names 2>&1)" "" "nothing is left in the names file"
list=$(run_script device_manager.sh list 2>&1)
assert_not_contains "$list" "Sara" "a cleared name leaves the listing"

# A MAC that is not a MAC is refused rather than stored.
out=$(run_script device_manager.sh name not-a-mac "x" 2>&1)
assert_contains "$out" "Usage" "a malformed MAC is refused"
out=$(run_script device_manager.sh name 2>&1)
assert_contains "$out" "Usage" "naming without a MAC is refused"

# The audit trail says who renamed what.
run_script device_manager.sh name aa:bb:cc:dd:ee:02 "Tablet" >/dev/null 2>&1
assert_contains "$(cat "$SCGKEG_DATA_DIR/audit.log" 2>/dev/null)" "device.name | aa:bb:cc:dd:ee:02 Tablet" \
    "the rename is recorded in the audit trail"

# A long name is cut, not refused: 24 characters is what the column shows.
run_script device_manager.sh name aa:bb:cc:dd:ee:03 "abcdefghijklmnopqrstuvwxyz0123" >/dev/null 2>&1
got=$(run_script device_manager.sh names 2>&1 | sed -n 's/^aa:bb:cc:dd:ee:03|//p')
assert_eq "$(printf '%s' "$got" | wc -c | tr -d ' ')" "24" "a long name is cut to the column width"

out=$(run_script device_manager.sh nonsense 2>&1)
assert_contains "$out" "name MAC" "usage lists the name command"

finish
