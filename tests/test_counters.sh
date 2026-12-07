#!/bin/sh
# Per-device counter parsers (V2-A): scgkeg_class_counters and
# scgkeg_ingress_counters read a `tc -s` listing on stdin and print one row
# per kernel object the module owns. The listings below are shaped like
# real iproute2 output (multi-line blocks, hex matches, BPF slots), not
# like the mock's single-line store format.
set -u
. "$(dirname "$0")/lib.sh"
# shellcheck disable=SC1090
. "$PROJECT_ROOT/scripts/common.sh"

# --- class counters ---------------------------------------------------------

out=$(scgkeg_class_counters <<'EOF'
class htb 1:1 root rate 1024Kbit ceil 1024Kbit
 Sent 999999 bytes 100 pkt (dropped 0, overlimits 0 requeues 0)
  backlog 0b 0p requeues 0
class htb 1:10 parent 1:1 prio 0 rate 1024Kbit ceil 1024Kbit
 Sent 888888 bytes 90 pkt (dropped 0, overlimits 0 requeues 0)
  backlog 0b 0p requeues 0
class htb 1:100 parent 1:1 prio 0 rate 500Kbit ceil 500Kbit
 Sent 11122747 bytes 1000 pkt (dropped 0, overlimits 0 requeues 0)
  backlog 0b 0p requeues 0
  lended: 0 borrowed: 0 giants: 0
  tokens: 1000 ctokens: 1000
class htb 1:101 parent 1:1 prio 0 rate 256Kbit ceil 256Kbit
 Sent 222 bytes 2 pkt (dropped 0, overlimits 0 requeues 0)
  backlog 0b 0p requeues 0
class htb 1:99 parent 1:1 prio 0 rate 100Kbit ceil 100Kbit
 Sent 333 bytes 3 pkt (dropped 0, overlimits 0 requeues 0)
class htb 1:1000 parent 1:1 prio 0 rate 100Kbit ceil 100Kbit
 Sent 444 bytes 4 pkt (dropped 0, overlimits 0 requeues 0)
EOF
)
assert_eq "$out" "1:100|11122747
1:101|222" "class counters report only device minors with a Sent line"

out=$(scgkeg_class_counters <<'EOF'
class htb 1:100 parent 1:1 prio 0 rate 500Kbit ceil 500Kbit
  backlog 0b 0p requeues 0
EOF
)
assert_eq "$out" "" "a class with no Sent line produces no row"

out=$(printf '' | scgkeg_class_counters)
assert_eq "$out" "" "empty class listing produces no rows"

# --- ingress counters -------------------------------------------------------
# Real `tc -s filter show dev IF ingress` output: netd's BPF slots at pref
# 2/3, a per-device police slot at pref 10 (hex match), the catch-all at
# pref 999 (zero match), and a dotted match as `tc -p` prints it.

out=$(scgkeg_ingress_counters <<'EOF'
filter protocol ipv6 pref 2 bpf chain 0
filter protocol ipv6 pref 2 bpf chain 0 handle 0x1 tether_downstream6id:[...]
  not_in_hw
	action order 1: bpf
	 index 1 ref 1 bind 1
 Sent 1234 bytes 10 pkt (dropped 0, overlimits 0 requeues 0)
filter protocol ip pref 3 bpf chain 0
filter protocol ip pref 3 bpf chain 0 handle 0x1 tether_downstream4id:[...]
  not_in_hw
	action order 1: bpf
	 index 1 ref 1 bind 1
 Sent 5678 bytes 20 pkt (dropped 0, overlimits 0 requeues 0)
filter protocol ip pref 10 u32 chain 0
filter protocol ip pref 10 u32 chain 0 fh 800::800 order 2048 key ht 800 bkt 0 terminal flowid ??? not_in_hw
  match 0aee02d9/ffffffff at 0
 police 0x1 rate 500Kbit burst 2999b mtu 2Kb action drop overhead 0b
	ref 1 bind 1
 Sent 80000 bytes 53 pkt (dropped 5, overlimits 0 requeues 0)
filter protocol ip pref 999 u32 chain 0
filter protocol ip pref 999 u32 chain 0 fh 801::801 order 2048 key ht 801 bkt 0 terminal flowid ??? not_in_hw
  match 00000000/00000000 at 0
 police 0x1 rate 1024Kbit burst 3072b mtu 2Kb action drop overhead 0b
	ref 1 bind 1
 Sent 21765846 bytes 27849 pkt (dropped 7278, overlimits 0 requeues 0)
filter protocol ip pref 11 u32 chain 0
filter protocol ip pref 11 u32 chain 0 fh 802::802 order 2048 key ht 802 bkt 0 terminal flowid ??? not_in_hw
  match ip src 10.0.0.5/32 at 16
 police 0x1 rate 256Kbit burst 3000b mtu 2Kb action drop overhead 0b
	ref 1 bind 1
 Sent 43210 bytes 30 pkt (dropped 0, overlimits 0 requeues 0)
filter protocol ip pref 100 u32 chain 0
filter protocol ip pref 100 u32 chain 0 fh 803::803 order 2048 key ht 803 bkt 0 terminal flowid ??? not_in_hw
  match 0a000006/ffffffff at 0
 police 0x1 rate 100Kbit burst 3000b mtu 2Kb action drop overhead 0b
	ref 1 bind 1
 Sent 999 bytes 1 pkt (dropped 0, overlimits 0 requeues 0)
EOF
)
assert_eq "$out" "10|10.238.2.217|72452|5
11|10.0.0.5|43210|0" "ingress counters report only per-device police slots, hex and dotted matches"

out=$(scgkeg_ingress_counters <<'EOF'
filter protocol ip pref 10 u32 chain 0
filter protocol ip pref 10 u32 chain 0 fh 800::800 order 2048 key ht 800 bkt 0 terminal flowid ??? not_in_hw
  match 0aee02d9/ffffffff at 0
 police 0x1 rate 500Kbit burst 2999b mtu 2Kb action drop overhead 0b
	ref 1 bind 1
EOF
)
assert_eq "$out" "" "a police slot with no Sent line produces no row"

out=$(printf '' | scgkeg_ingress_counters)
assert_eq "$out" "" "empty ingress listing produces no rows"

finish
