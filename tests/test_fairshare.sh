#!/bin/sh
# Fair sharing, as a plan: the slice each active device would get.
#
# Nothing here applies anything, and the tests are written to keep it that way:
# the arithmetic is checked against numbers a person can verify, the remainder
# is reported rather than handed out, an offline device is not counted, and the
# file never calls the engine.
set -u
. "$(dirname "$0")/lib.sh"
mkdir -p "$STATE/data"

DEV="$STATE/data/devices.conf"
POL="$STATE/data/global.conf"

# (a) no active devices: a sentence, not a division by zero
out=$(run_script fairshare.sh plan 1024 2>&1)
assert_contains "$out" "active devices: 0" "no active devices is reported as zero"
assert_contains "$out" "no active device" "the plan says there is nothing to share"

# (b) three active devices share the ceiling
{
    printf 'id1|192.168.43.5|aa:bb:cc:dd:ee:01|online|wlan1|-|-|1\n'
    printf 'id2|192.168.43.6|aa:bb:cc:dd:ee:02|online|wlan1|-|-|1\n'
    printf 'id3|192.168.43.7|aa:bb:cc:dd:ee:03|online|wlan1|-|-|1\n'
    printf 'id4|192.168.43.8|aa:bb:cc:dd:ee:04|offline|wlan1|-|-|1\n'
} > "$DEV"
out=$(run_script fairshare.sh plan 1024 2>&1)
assert_contains "$out" "ceiling: 1024 kbit/s" "the ceiling is reported"
assert_contains "$out" "active devices: 3" "an offline device is not counted"
assert_contains "$out" "slice: 341 kbit/s each" "the slice is the ceiling divided by the active count"
assert_contains "$out" "remainder: 1 kbit/s" "the remainder is reported"
assert_not_contains "$out" "aa:bb:cc:dd:ee:04" "an offline device gets no slice"

# (c) the remainder is never handed to the first device in file order
out=$(run_script fairshare.sh plan 1000 2>&1)
assert_contains "$out" "slice: 333 kbit/s each" "a clean division rounds down"
assert_contains "$out" "remainder: 1 kbit/s" "the leftover is stated, not distributed"

# (d) without a rate the recorded global limit is used
printf 'LIMIT_KPS=900\n' > "$POL"
out=$(run_script fairshare.sh show 2>&1)
assert_contains "$out" "ceiling: 900 kbit/s" "the recorded limit is the default ceiling"
assert_contains "$out" "slice: 300 kbit/s each" "the default ceiling is divided the same way"

# (e) no rate anywhere is an error with a reason
rm -f "$POL"
run_script fairshare.sh plan >/dev/null 2>&1 && fail "a plan with no ceiling succeeded" || pass "a plan with no ceiling is refused"

# (f) an invalid rate is refused
run_script fairshare.sh plan nonsense >/dev/null 2>&1 && fail "an invalid rate is accepted" || pass "an invalid rate is refused"

# (g) this file never applies anything
grep -q 'qos_engine' "$PROJECT_ROOT/scripts/fairshare.sh" \
    && fail "the plan calls the engine" || pass "the plan never calls the engine"

finish
