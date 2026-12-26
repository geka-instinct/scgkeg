#!/bin/sh
# PROOF: undo-carries-its-files - an undo point records the policy files it captured with whether each existed, and a restore touches only the files it names
# PROOF: undo-old-point-refused - a point taken before that list existed is refused with a reason and changes no file
# What an undo point is allowed to remove. A point that holds a copy of one
# file must not delete the policy files it never captured: "the point has no
# copy of this" and "this did not exist then" are different facts, and only
# the second one means the change created the file.
set -u
. "$(dirname "$0")/lib.sh"
write_fixtures

UNDO="$STATE/data/undo"
LAST="$UNDO/last"
GLOBAL_RATE() { sed -n 's/^LIMIT_KPS=//p' "$STATE/data/global.conf" 2>/dev/null; }

run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1 || fail "setup apply failed"
run_script qos_engine.sh apply-device 192.168.43.5 256 wlan1 >/dev/null 2>&1 || fail "setup device apply failed"
[ -f "$STATE/data/qos.devices" ] && pass "the device policy exists before the undo" || fail "no device policy to protect"

# The point names every policy file with whether it existed. That list is what
# a restore follows.
run_script qos_engine.sh apply-global 1024 wlan1 >/dev/null 2>&1 || fail "second apply failed"
[ -f "$LAST/files" ] && pass "the undo point carries a list of its files" || fail "the undo point has no file list"
assert_contains "$(cat "$LAST/files")" "global.conf|1" "the list records a file that existed"
assert_contains "$(cat "$LAST/files")" "qos.devices|1" "the list records the device policy it holds"

# (a) an old point with no list is refused rather than guessed at
rm -f "$LAST/files"
out=$(run_script qos_engine.sh undo 2>&1)
assert_contains "$out" "no list of the files it holds" "a point without a file list is refused"
[ -f "$STATE/data/qos.devices" ] && pass "the device policy survives a refused undo" || fail "the refused undo deleted the device policy"
assert_eq "$(GLOBAL_RATE)" "1024" "a refused undo changes no file"

# (b) a point that lists only the global file leaves the other files alone
rm -f "$LAST"/*.conf "$LAST"/qos.* "$LAST"/devices.* "$LAST"/owner.* "$LAST"/device.bind
cp "$STATE/data/global.conf" "$LAST/global.conf"
printf 'global.conf|1\n' > "$LAST/files"
printf 'qos.devices|0\n' > "$LAST/files.unused"
out=$(run_script qos_engine.sh undo 2>&1)
assert_contains "$out" "undone" "an undo that only names the global file succeeds"
[ -f "$STATE/data/qos.devices" ] && pass "a file the point does not name is left alone" || fail "an unnamed file was deleted"

# (c) a file the point marks as absent is removed, because the change made it
run_script qos_engine.sh apply-global 2048 wlan1 >/dev/null 2>&1 || fail "third apply failed"
printf 'qos.devices|0\n' > "$LAST/files"
out=$(run_script qos_engine.sh undo 2>&1)
assert_contains "$out" "undone" "an undo with an absent-file entry succeeds"
[ -f "$STATE/data/qos.devices" ] && fail "a file marked absent was not removed" || pass "a file marked absent is removed"

finish
