#!/bin/sh
# Rate parsing and validation.
set -u
. "$(dirname "$0")/lib.sh"
# shellcheck disable=SC1090
. "$PROJECT_ROOT/scripts/common.sh"

assert_eq "$(scgkeg_rate_kbps 512)" "512" "plain number is kilobits"
assert_eq "$(scgkeg_rate_kbps 512k)" "512" "k suffix is kilobits"
assert_eq "$(scgkeg_rate_kbps 1M)" "1024" "M suffix is 1024 kbit"
assert_eq "$(scgkeg_rate_kbps 1m)" "1024" "lowercase m is 1024 kbit"
assert_eq "$(scgkeg_rate_kbps 1.5M)" "1536" "decimal rate is supported"
assert_eq "$(scgkeg_rate_kbps ' 256 ')" "256" "surrounding spaces are trimmed"

for bad in "" "0" "abc" "10T" "1.2.3M" "-5" "512kk"; do
    if out=$(scgkeg_rate_kbps "$bad" 2>/dev/null); then
        fail "invalid rate '$bad' accepted as '$out'"
    else
        pass "invalid rate '$bad' rejected"
    fi
done

assert_eq "$(scgkeg_burst_bytes 1024)" "3072" "burst scales with rate"
assert_eq "$(scgkeg_burst_bytes 100)" "1500" "burst floor is one MTU packet"
assert_eq "$(scgkeg_burst_bytes 1)" "1500" "a 1 kbit/s soft-block cannot burst 24 kbit"
assert_eq "$(scgkeg_burst_bytes 256)" "1500" "256 kbit/s burst is one MTU packet"

scgkeg_valid_ipv4 192.168.43.5 && pass "valid IPv4 accepted" || fail "valid IPv4 rejected"
for bad in "" "192.168.43" "192.168.43.5.1" "999.1.1.1" "a.b.c.d"; do
    scgkeg_valid_ipv4 "$bad" && fail "invalid IPv4 '$bad' accepted" || pass "invalid IPv4 '$bad' rejected"
done

finish
