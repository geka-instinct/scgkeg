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

# Police/TBF burst is a separate helper with a 3000-byte floor (see
# common.sh): the HTB 1500-byte floor would break full-size packets on an
# idle police/TBF link.
assert_eq "$(scgkeg_police_burst_bytes 1)" "3000" "police burst floor is 3000 bytes"
assert_eq "$(scgkeg_police_burst_bytes 100)" "3000" "police burst floor at 100 kbit/s"
assert_eq "$(scgkeg_police_burst_bytes 256)" "3000" "police burst floor at 256 kbit/s"
assert_eq "$(scgkeg_police_burst_bytes 1024)" "3072" "police burst scales with rate"

# --- HTB r2q / quantum (v1.3.3-mv1) -------------------------------------------
# The r2q for a rate aims the leaf quantum at ~1500 bytes (one MTU), and the
# quantum for the devices-only ceiling must stay inside the kernel's
# no-warning band (1000..60000 bytes per the HTB manual). The band holds
# from 8 kbit/s up: at 8 kbit/s r2q is already at its floor of 1 and the
# quantum is exactly 1000 bytes, and below that no r2q can aim at one MTU.
assert_eq "$(scgkeg_r2q_for 100000)" "8333" "devices-only ceiling r2q aims at one MTU"
assert_eq "$(scgkeg_htb_quantum_bytes 100000 "$(scgkeg_r2q_for 100000)")" "1500" "devices-only ceiling quantum is ~1 MTU"
assert_eq "$(scgkeg_htb_quantum_bytes 256 "$(scgkeg_r2q_for 256)")" "1523" "256 kbit/s quantum is ~1 MTU"
for _rate in 8 256 512 1024 100000; do
    _q=$(scgkeg_htb_quantum_bytes "$_rate" "$(scgkeg_r2q_for "$_rate")")
    if [ "$_q" -ge 1000 ] && [ "$_q" -le 60000 ]; then
        pass "quantum for ${_rate} kbit/s ($_q bytes) is inside the no-warning band"
    else
        fail "quantum for ${_rate} kbit/s ($_q bytes) is outside the no-warning band"
    fi
done
# At 1 kbit/s r2q is already at its floor of 1, so the computed quantum is
# 125 bytes — below the kernel's 1000-byte "small" threshold. That is why
# every class the module installs carries an explicit `quantum 1500`
# (see qos_engine.sh): the explicit quantum, not r2q, keeps the kernel
# quiet for a 1 kbit/s soft-block class.
assert_eq "$(scgkeg_htb_quantum_bytes 1 "$(scgkeg_r2q_for 1)")" "125" "1 kbit/s computed quantum is 125 bytes (r2q at its floor)"

scgkeg_valid_ipv4 192.168.43.5 && pass "valid IPv4 accepted" || fail "valid IPv4 rejected"
for bad in "" "192.168.43" "192.168.43.5.1" "999.1.1.1" "a.b.c.d"; do
    scgkeg_valid_ipv4 "$bad" && fail "invalid IPv4 '$bad' accepted" || pass "invalid IPv4 '$bad' rejected"
done

finish
