#!/bin/sh
# Mock diversification (C-C2): every fixture loads, every mock branch
# returns the modelled output, and the suite distinguishes devices.
#
# The point of these tests is the negative space: each assertion below
# names a device the legacy single-fictional-device mock could never
# produce (wlan2 as the hotspot, SDK 37, an IPA line the guard can see, a
# Magisk-only device, no tc at all). A test that only passed against the
# legacy mock would prove nothing about portability.
set -u
. "$(dirname "$0")/lib.sh"

# --- the legacy single fictional device is still the default ------------
assert_eq "$("$BIN/getprop" ro.build.version.sdk)" "34" "legacy mock: SDK 34"
assert_eq "$("$BIN/getprop" ro.product.model)" "Pixel Test" "legacy mock: Pixel Test"
assert_eq "$("$BIN/getprop" ro.soc.model)" "" "legacy mock: no ro.soc.model key at all"
assert_eq "$("$BIN/uname" -r)" "5.10.0-test" "legacy mock: kernel 5.10.0-test"
assert_eq "$("$BIN/tc" -V)" "tc utility, iproute2-ss171113" "legacy mock: tc iproute2-ss171113"
write_fixtures
assert_eq "$(run_script hotspot.sh detect 2>/dev/null)" "wlan1" "legacy mock: hotspot is wlan1"
"$BIN/ksud" >/dev/null 2>&1 && pass "legacy mock: ksud present" || fail "legacy mock: ksud present"
"$BIN/magisk" >/dev/null 2>&1 && fail "legacy mock: magisk is absent" || pass "legacy mock: magisk is absent"
"$BIN/dmesg" | grep -qi 'IPA.*offload.*enable=1' && fail "legacy mock: no IPA evidence" || pass "legacy mock: no IPA evidence"

# --- reference device: Xiaomi 2209116AG (sweet2) --------------------------
load_fixture reference
assert_eq "$("$BIN/getprop" ro.build.version.sdk)" "37" "reference fixture: SDK 37"
assert_eq "$("$BIN/getprop" ro.build.version.release)" "17" "reference fixture: Android 17"
assert_eq "$("$BIN/getprop" ro.product.model)" "Redmi Note 12 Pro 4G" "reference fixture: model"
assert_eq "$("$BIN/getprop" ro.product.device)" "sweet2" "reference fixture: device sweet2"
assert_eq "$("$BIN/getprop" ro.soc.model)" "sm6150" "reference fixture: SoC sm6150"
assert_eq "$("$BIN/getprop" ro.hardware)" "qcom" "reference fixture: hardware qcom"
assert_eq "$("$BIN/uname" -r)" "4.14.357-reforge" "reference fixture: kernel 4.14.357-reforge"
assert_eq "$("$BIN/tc" -V)" "tc utility, iproute2-ss171113" "reference fixture: tc version"
assert_eq "$("$BIN/ksud")" "KernelSU v3.4.2" "reference fixture: ksud 3.4.2"
"$BIN/magisk" >/dev/null 2>&1 && fail "reference fixture: no magisk" || pass "reference fixture: no magisk"
assert_eq "$(run_script hotspot.sh detect 2>/dev/null)" "wlan2" "reference fixture: hotspot is wlan2 (the legacy mock can never produce this)"
assert_contains "$("$BIN/tc" qdisc show dev wlan2)" "qdisc mq 0: root" "reference fixture: wlan2 boots with an mq root"
assert_contains "$("$BIN/tc" qdisc show dev wlan2)" "!!!Deficit" "reference fixture: 4.14 !!!Deficit noise is modelled"
sout=$("$BIN/tc" -s qdisc show dev wlan2)
assert_contains "$sout" "Sent 123456 bytes 789 pkt (dropped 3, overlimits 0 requeues 0)" "reference fixture: old-order tc -s has the Sent line"
assert_not_contains "$sout" "backlog" "reference fixture: old-order tc -s has no rate/backlog line"
assert_contains "$("$BIN/ip" -s link show dev wlan2)" "1234567" "reference fixture: ip -s link returns the seeded RX bytes"
assert_contains "$("$BIN/ip" -o -6 addr show)" "2001:db8::1/64" "reference fixture: ip -o -6 addr returns the IPv6 address"
# The offload guard sees the IPA enable line through the real code path,
# not a hand-written dmesg: the legacy mock can never produce this evidence.
st=$(run_script offload.sh status 2>&1)
assert_contains "$st" "IPA offload in the kernel log: yes" "reference fixture: offload guard sees the IPA enable line"
# An existing engine flow, unchanged, against the reference fixture: the
# global upload limit installs exactly one node on wlan2 and clears cleanly.
run_script qos_engine.sh apply-global-up 512 wlan2 >/dev/null 2>&1
# One node per protocol at the shared prio 999 (PR #13 IPv6 catch-all):
# an unscoped `grep -c 'pref 999'` counts the IPv4 node and its IPv6
# sibling and reads 2. Count per protocol, like test_qos.sh does.
up4_count=0; [ -f "$TC_STATE/ingressfilters.wlan2" ] && up4_count=$(grep -c "protocol ip pref 999" "$TC_STATE/ingressfilters.wlan2" || true)
assert_eq "$up4_count" "1" "reference fixture: one global IPv4 upload node on wlan2"
up6_count=0; [ -f "$TC_STATE/ingressfilters.wlan2" ] && up6_count=$(grep -c "protocol ipv6 pref 999" "$TC_STATE/ingressfilters.wlan2" || true)
assert_eq "$up6_count" "1" "reference fixture: one global IPv6 upload node on wlan2 (one node per protocol at the shared prio)"
run_script qos_engine.sh clear-global-up >/dev/null 2>&1
after=$(grep -c 'pref 999' "$TC_STATE/ingressfilters.wlan2" 2>/dev/null || true)
[ -n "$after" ] || after=0
assert_eq "$after" "0" "reference fixture: the upload node clears"

# --- Tensor / Pixel: GKI, brcmfmac, BPF prefs 2/3 -------------------------
load_fixture tensor-pixel
assert_eq "$("$BIN/getprop" ro.build.version.sdk)" "36" "tensor fixture: SDK 36"
assert_eq "$("$BIN/getprop" ro.product.model)" "Pixel 8 Pro" "tensor fixture: model"
assert_eq "$("$BIN/getprop" ro.soc.model)" "gs201" "tensor fixture: SoC gs201"
assert_eq "$("$BIN/uname" -r)" "6.12.0-android16" "tensor fixture: GKI kernel 6.12"
assert_eq "$(run_script hotspot.sh detect 2>/dev/null)" "wlan1" "tensor fixture: hotspot is wlan1"
assert_contains "$("$BIN/tc" filter show dev wlan1 ingress)" "pref 2 bpf" "tensor fixture: netd BPF pref 2 is visible on ingress"
assert_contains "$("$BIN/tc" filter show dev wlan1 ingress)" "pref 3 bpf" "tensor fixture: netd BPF pref 3 is visible on ingress"
assert_not_contains "$("$BIN/dmesg")" "IPA" "tensor fixture: no IPA line in dmesg"
sout=$("$BIN/tc" -s qdisc show dev wlan1)
assert_contains "$sout" "Sent 123456 bytes 789 pkt (dropped 3, overlimits 0 requeues 0)" "tensor fixture: new-order tc -s has the Sent line"
assert_contains "$sout" "rate 0bit 0pps backlog" "tensor fixture: new-order tc -s has the rate/backlog line"

# --- MediaTek: ap0 hotspot, mt66xx driver, tetheroffload in the manifest --
load_fixture mediatek
assert_eq "$("$BIN/getprop" ro.build.version.sdk)" "34" "mediatek fixture: SDK 34"
assert_eq "$("$BIN/getprop" ro.product.model)" "POCO X6 Pro" "mediatek fixture: model"
assert_eq "$("$BIN/getprop" ro.soc.model)" "mt6893" "mediatek fixture: SoC mt6893"
assert_eq "$("$BIN/uname" -r)" "5.15.148-android12" "mediatek fixture: kernel 5.15"
assert_eq "$(run_script hotspot.sh detect 2>/dev/null)" "ap0" "mediatek fixture: hotspot is ap0 (the legacy mock can never produce this)"
assert_contains "$("$BIN/dmesg")" "mt66xx" "mediatek fixture: mt66xx driver in dmesg"
assert_contains "$(cat "$FIXTURE/manifest.txt")" "android.hardware.tetheroffload" "mediatek fixture: tetheroffload is in the manifest"

# --- Samsung: softap0, Magisk-only, Samsung overlays ----------------------
load_fixture samsung
assert_eq "$("$BIN/getprop" ro.build.version.sdk)" "35" "samsung fixture: SDK 35"
assert_eq "$("$BIN/getprop" ro.product.model)" "Galaxy S24" "samsung fixture: model"
assert_eq "$("$BIN/getprop" ro.soc.model)" "s5e9945" "samsung fixture: SoC s5e9945"
assert_eq "$("$BIN/uname" -r)" "6.6.0-android14" "samsung fixture: kernel 6.6"
assert_eq "$(run_script hotspot.sh detect 2>/dev/null)" "softap0" "samsung fixture: hotspot is softap0 (the legacy mock can never produce this)"
"$BIN/ksud" >/dev/null 2>&1 && fail "samsung fixture: no ksud" || pass "samsung fixture: no ksud"
assert_eq "$("$BIN/magisk" -V)" "28000" "samsung fixture: magisk -V answers"
assert_contains "$(cat "$FIXTURE/overlays")" "com.samsung.android.wifi.resources" "samsung fixture: Samsung overlay packages present"
assert_contains "$("$BIN/dmesg")" "DEFEX" "samsung fixture: DEFEX line in dmesg"

# --- Android 11: SDK 30, no ro.soc.model, pref 2 only ---------------------
load_fixture android11
assert_eq "$("$BIN/getprop" ro.build.version.sdk)" "30" "android11 fixture: SDK 30"
assert_eq "$("$BIN/getprop" ro.build.version.release)" "11" "android11 fixture: Android 11"
assert_eq "$("$BIN/getprop" ro.soc.model)" "" "android11 fixture: no ro.soc.model on SDK 30"
assert_eq "$("$BIN/uname" -r)" "4.19.157-android11" "android11 fixture: kernel 4.19"
assert_eq "$(run_script hotspot.sh detect 2>/dev/null)" "wlan1" "android11 fixture: hotspot is wlan1"
assert_contains "$("$BIN/tc" filter show dev wlan1 ingress)" "pref 2 bpf" "android11 fixture: pref 2 BPF is present"
assert_not_contains "$("$BIN/tc" filter show dev wlan1 ingress)" "pref 3" "android11 fixture: no pref 3 (Android 11 offloads IPv6 download only)"
[ -f "$FIXTURE/dnsmasq.leases" ] && pass "android11 fixture: legacy dnsmasq lease file present" || fail "android11 fixture: legacy dnsmasq lease file present"

# --- no root manager at all -------------------------------------------------
load_fixture noroot
assert_eq "$("$BIN/getprop" ro.build.version.sdk)" "33" "noroot fixture: SDK 33"
"$BIN/ksud" >/dev/null 2>&1 && fail "noroot fixture: no ksud" || pass "noroot fixture: no ksud"
"$BIN/magisk" >/dev/null 2>&1 && fail "noroot fixture: no magisk" || pass "noroot fixture: no magisk"

# --- BusyBox tc: HTB fails, TBF passes --------------------------------------
load_fixture busybox-tc
assert_eq "$("$BIN/tc" -V)" "BusyBox v1.36.1 (tc applet)" "busybox-tc fixture: tc -V names the BusyBox applet"
if "$BIN/tc" qdisc replace dev wlan1 root htb default 10 >/dev/null 2>&1; then
    fail "busybox-tc fixture: HTB root is refused"
else
    pass "busybox-tc fixture: HTB root is refused"
fi
if "$BIN/tc" qdisc replace dev wlan1 root tbf rate 1000kbit burst 6000b lat 200ms >/dev/null 2>&1; then
    pass "busybox-tc fixture: TBF root succeeds"
else
    fail "busybox-tc fixture: TBF root succeeds"
fi
assert_contains "$("$BIN/tc" qdisc show dev wlan1)" "tbf" "busybox-tc fixture: the TBF root is recorded"
if "$BIN/tc" filter add dev wlan1 parent 1: protocol ip prio 101 u32 match ip dst 192.168.43.5/32 flowid 1:101 >/dev/null 2>&1; then
    fail "busybox-tc fixture: u32 filter is refused"
else
    pass "busybox-tc fixture: u32 filter is refused"
fi

# --- no tc at all ------------------------------------------------------------
load_fixture no-tc
[ -x "$BIN/tc" ] && fail "no-tc fixture: the tc binary is gone" || pass "no-tc fixture: the tc binary is gone"
# The host has a tc in /usr/sbin, so the PATH is scrubbed of sbin dirs:
# the resolver must find nothing, not the host's tc.
caps=$(PATH="$BIN:/usr/bin:/bin" run_script qos_engine.sh capabilities 2>&1)
assert_contains "$caps" "tc_available=0" "no-tc fixture: capabilities reports no tc"
assert_contains "$caps" "tc_command=none" "no-tc fixture: no tc command recorded"

# --- IPv6 filters: modelled by the mock before any engine code ships ------
# (V2-F mock-first rule — an IPv6 filter must not ship untested.)
load_fixture reference
# The mock prints real tc output (hex multi-line blocks), so addresses are given expanded, as the engine does, and the assertions below use the hex form.
"$BIN/tc" filter add dev wlan2 ingress protocol ipv6 prio 999 u32 match ip6 src 2001:0db8:0000:0000:0000:0000:0000:0005/128 police rate 256kbit burst 3000b drop flowid :1
v6in=$("$BIN/tc" filter show dev wlan2 ingress)
assert_contains "$v6in" "protocol ipv6" "ipv6 filter: ingress police lists protocol ipv6"
assert_contains "$v6in" "match 20010db8/ffffffff at 8" "ipv6 filter: ingress police matches the IPv6 source (first word)"
assert_contains "$v6in" "match 00000005/ffffffff at 20" "ipv6 filter: ingress police matches the IPv6 source (last word)"
"$BIN/tc" filter add dev wlan2 parent 1: protocol ipv6 prio 101 u32 match ip6 dst 2001:0db8:0000:0000:0000:0000:0000:0005/128 flowid 1:101
v6eg=$("$BIN/tc" filter show dev wlan2)
assert_contains "$v6eg" "protocol ipv6" "ipv6 filter: egress filter lists protocol ipv6"
assert_contains "$v6eg" "match 20010db8/ffffffff at 24" "ipv6 filter: egress filter matches the IPv6 destination (first word)"
assert_contains "$v6eg" "match 00000005/ffffffff at 36" "ipv6 filter: egress filter matches the IPv6 destination (last word)"
# IPv4 behaviour is unchanged alongside the IPv6 branches.
"$BIN/tc" filter add dev wlan2 ingress protocol ip prio 999 u32 match ip src 10.210.29.5/32 police rate 256kbit burst 3000b drop flowid :1
assert_contains "$("$BIN/tc" filter show dev wlan2 ingress)" "match 0ad21d05/ffffffff at 12" "ipv6 filter: IPv4 police still works next to IPv6"

# --- foreign roots: mq/mqprio/noqueue are exclusive, pfifo_fast is not ----
load_fixture reference
"$BIN/tc" qdisc replace dev wlan0 root mqprio
assert_contains "$("$BIN/tc" qdisc show dev wlan0)" "qdisc mqprio 0: root" "foreign root: mqprio installs as the root"
if "$BIN/tc" qdisc replace dev wlan0 root htb default 10 >/dev/null 2>&1; then
    fail "foreign root: an mqprio root refuses an in-place HTB replace"
else
    pass "foreign root: an mqprio root refuses an in-place HTB replace"
fi
# The exclusive root has to be deleted before another root can take its place.
"$BIN/tc" qdisc del dev wlan0 root
"$BIN/tc" qdisc replace dev wlan0 root noqueue
assert_contains "$("$BIN/tc" qdisc show dev wlan0)" "qdisc noqueue 0: root" "foreign root: noqueue installs as the root"
if "$BIN/tc" qdisc replace dev wlan0 root htb default 10 >/dev/null 2>&1; then
    fail "foreign root: a noqueue root refuses an in-place HTB replace"
else
    pass "foreign root: a noqueue root refuses an in-place HTB replace"
fi
"$BIN/tc" qdisc del dev wlan0 root
"$BIN/tc" qdisc replace dev wlan0 root pfifo_fast
if "$BIN/tc" qdisc replace dev wlan0 root htb default 10 >/dev/null 2>&1; then
    pass "foreign root: a pfifo_fast root accepts an HTB replace"
else
    fail "foreign root: a pfifo_fast root accepts an HTB replace"
fi
assert_contains "$("$BIN/tc" qdisc show dev wlan0)" "qdisc htb 1: root" "foreign root: HTB is the root after the pfifo_fast replace"

finish
