#!/bin/sh
# Runtime environment detection (C-C1): one fixture per device class.
# Detection is read-only, so the assertions are all about the recorded
# facts in data/environment — never about QoS state.
set -u
. "$(dirname "$0")/lib.sh"
write_fixtures
D="$STATE/data"; mkdir -p "$D" "$STATE/config" "$STATE/log" "$STATE/run"

# --- data-driven mocks: each fixture writes data files, the mocks read them.
# (The shared mocks model exactly one fictional device; these answer from
# the fixture files instead, and never exit 1 on an unhandled shape.)
cat > "$BIN/getprop" <<'SH'
#!/bin/sh
f="${GETPROP_FILE:?}"
key="${1:-}"
while IFS='=' read -r k v || [ -n "$k" ]; do
    if [ "$k" = "$key" ]; then printf '%s\n' "$v"; exit 0; fi
done < "$f"
printf ''
exit 0
SH
cat > "$BIN/uname" <<'SH'
#!/bin/sh
rel=$(cat "${UNAME_FILE:?}" 2>/dev/null)
case "${1:-}" in
  -a) printf 'Linux localhost %s #1 SMP PREEMPT aarch64 Toybox\n' "$rel" ;;
  -r) printf '%s\n' "$rel" ;;
  *) printf 'Linux\n' ;;
esac
SH
cat > "$BIN/lsmod" <<'SH'
#!/bin/sh
cat "${LSMOD_FILE:?}" 2>/dev/null
SH
cat > "$BIN/dmesg" <<'SH'
#!/bin/sh
cat "${DMESG_FILE:?}" 2>/dev/null
SH
cat > "$BIN/getconf" <<'SH'
#!/bin/sh
case "${1:-}" in
  PAGESIZE) cat "${GETCONF_FILE:?}" 2>/dev/null ;;
  *) exit 1 ;;
esac
SH
cat > "$BIN/dumpsys" <<'SH'
#!/bin/sh
case "$*" in
  "package com.android.tethering") cat "${DUMPSYS_FILE:?}" 2>/dev/null ;;
  *) exit 1 ;;
esac
SH
cat > "$BIN/ksud" <<'SH'
#!/bin/sh
case "${1:-}" in
  --version) cat "${KSUD_FILE:?}" 2>/dev/null ;;
  *) exit 1 ;;
esac
SH
cat > "$BIN/magisk" <<'SH'
#!/bin/sh
case "${1:-}" in
  -V) cat "${MAGISK_FILE:?}" 2>/dev/null ;;
  *) exit 1 ;;
esac
SH
cat > "$BIN/apd" <<'SH'
#!/bin/sh
case "${1:-}" in
  -V) cat "${APD_FILE:?}" 2>/dev/null ;;
  *) exit 1 ;;
esac
SH
chmod 0755 "$BIN/getprop" "$BIN/uname" "$BIN/lsmod" "$BIN/dmesg" "$BIN/getconf" \
    "$BIN/dumpsys" "$BIN/ksud" "$BIN/magisk" "$BIN/apd"

# --- fixture setup: fresh fixture tree, no manager binaries by default ---
new_fixture() {
    FIX="$TMP/fix"
    rm -rf "$FIX"
    mkdir -p "$FIX/soc0" "$FIX/sys-module" "$FIX/vendor-modules" "$FIX/system-modules" \
        "$FIX/adb" "$FIX/product-overlay" "$FIX/vendor-overlay" "$NET/wlan2"
    export SCGKEG_SYS_SOC_DIR="$FIX/soc0" SCGKEG_SYS_MODULE_DIR="$FIX/sys-module"
    export SCGKEG_PROC_CPUINFO="$FIX/cpuinfo" SCGKEG_PROC_VERSION="$FIX/version"
    export SCGKEG_VENDOR_MODULES_DIR="$FIX/vendor-modules" SCGKEG_SYSTEM_MODULES_DIR="$FIX/system-modules"
    export SCGKEG_ADB_DIR="$FIX/adb" SCGKEG_PRODUCT_OVERLAY_DIR="$FIX/product-overlay"
    export SCGKEG_VENDOR_OVERLAY_DIR="$FIX/vendor-overlay"
    export GETPROP_FILE="$FIX/getprop.txt" UNAME_FILE="$FIX/uname.txt"
    export LSMOD_FILE="$FIX/lsmod.txt" DMESG_FILE="$FIX/dmesg.txt"
    export GETCONF_FILE="$FIX/pagesize.txt" DUMPSYS_FILE="$FIX/dumpsys.txt"
    export KSUD_FILE="$FIX/ksud.txt" MAGISK_FILE="$FIX/magisk.txt" APD_FILE="$FIX/apd.txt"
    export SCGKEG_LSMOD="$BIN/lsmod" SCGKEG_DUMPSYS="$BIN/dumpsys" SCGKEG_GETCONF="$BIN/getconf"
    export SCGKEG_CMD=/nonexistent/cmd
    export SCGKEG_KSUD=/nonexistent/ksud SCGKEG_MAGISK=/nonexistent/magisk SCGKEG_APD=/nonexistent/apd
    : > "$FIX/getprop.txt"; : > "$FIX/lsmod.txt"; : > "$FIX/dmesg.txt"; : > "$FIX/dumpsys.txt"
    : > "$FIX/cpuinfo"; : > "$FIX/version"
    printf '4096\n' > "$FIX/pagesize.txt"
    rm -f "$STATE/data/environment"
}

env_of() { cat "$STATE/data/environment" 2>/dev/null; }

# --- fixture 1: the reference device (SDK 37, 4.14.357-reforge, sm6150, KSU)
new_fixture
cat > "$FIX/getprop.txt" <<'EOF'
ro.build.version.sdk=37
ro.build.version.release=17
ro.vendor.build.version.sdk=37
ro.vndk.version=37
ro.soc.model=SM6150
ro.board.platform=sm6150
ro.hardware=qcom
ro.product.brand=Xiaomi
ro.product.device=sweet2
ro.build.display.id=HyperOS 2.0
ro.build.version.incremental=V816.0.1.0
ro.build.flavor=sweet2-user
EOF
printf '4.14.357-reforge\n' > "$FIX/uname.txt"
printf 'Qualcomm Technologies, Inc. SM6150\n' > "$FIX/soc0/machine"
printf '384\n' > "$FIX/soc0/soc_id"
printf 'SM6150\n' > "$FIX/soc0/family"
printf 'processor\t: 0\nHardware\t: Qualcomm Technologies, Inc. SM6150\n' > "$FIX/cpuinfo"
printf 'Linux version 4.14.357-reforge (builder@host) #1 SMP PREEMPT\n' > "$FIX/version"
printf 'qcacld 1234567 0 - Live 0x00000000\nwlan 1234 0 - Live 0x00000000\n' > "$FIX/lsmod.txt"
mkdir -p "$FIX/adb/ksu/bin"
printf '#!/bin/sh\nexit 0\n' > "$FIX/adb/ksu/bin/busybox"; chmod 0755 "$FIX/adb/ksu/bin/busybox"
export SCGKEG_KSUD="$BIN/ksud"
printf 'KernelSU v3.4.2\n' > "$FIX/ksud.txt"
cat > "$FIX/dumpsys.txt" <<'EOF'
Packages:
  Package [com.android.tethering] (1234567):
    versionCode=37
    versionName=2025.12.01
EOF
printf 'com.miui.tethering.overlay\n' > "$FIX/product-overlay/com.miui.tethering.overlay"
printf 'com.vendor.overlay.test\n' > "$FIX/vendor-overlay/com.vendor.overlay.test"
printf '1500\n' > "$NET/wlan2/mtu"

run_script discovery.sh detect wlan2
env=$(env_of)
assert_contains "$env" "sdk=37" "reference: SDK recorded"
assert_contains "$env" "android_release=17" "reference: release recorded"
assert_contains "$env" "vendor_sdk=37" "reference: vendor SDK recorded"
assert_contains "$env" "vndk_version=37" "reference: VNDK recorded"
assert_contains "$env" "tethering_apex_version=2025.12.01" "reference: APEX version recorded, not inferred from SDK"
assert_contains "$env" "soc=SM6150" "reference: SoC from ro.soc.model"
assert_contains "$env" "soc_sources=ro.soc.model,ro.board.platform,soc0/machine,ro.hardware,cpuinfo" "reference: every SoC source recorded"
assert_contains "$env" "soc_agree=4" "reference: 4 of 5 SoC sources agree (ro.hardware=qcom does not)"
assert_contains "$env" "soc_id=384" "reference: soc_id recorded"
assert_contains "$env" "wifi_driver=qcacld" "reference: Wi-Fi driver from lsmod"
assert_contains "$env" "wifi_driver_sources=lsmod" "reference: driver source recorded"
assert_contains "$env" "wifi_chipset=qualcomm" "reference: driver maps to Qualcomm chipset"
assert_contains "$env" "kernel_release=4.14.357-reforge" "reference: kernel release recorded"
assert_contains "$env" "kernel_version=4.14.357" "reference: kernel version parsed"
assert_contains "$env" "kernel_gki=vendor" "reference: non-GKI vendor kernel"
assert_contains "$env" "kernel_gki_signals=kmi_marker=no,dlkm_vendor=no,dlkm_system=no,version_ge_510=no" "reference: GKI signals recorded"
assert_contains "$env" "root_manager=KernelSU" "reference: root manager detected"
assert_contains "$env" "root_manager_version=KernelSU v3.4.2" "reference: manager version from ksud"
assert_contains "$env" "root_manager_source=ksud" "reference: manager source recorded"
assert_contains "$env" "state_root=$FIX/adb/ksu/scgkeg" "reference: state root follows the KSU directory"
assert_contains "$env" "busybox_path=$FIX/adb/ksu/bin/busybox" "reference: BusyBox path probed"
assert_contains "$env" "tc_present=yes" "reference: tc present"
assert_contains "$env" "tc_version_raw=tc utility, iproute2-ss171113" "reference: tc version string recorded raw"
assert_contains "$env" "tc_kind=unknown" "reference: tc kind is unknown until the C-C5 trial (never inferred from the name)"
assert_contains "$env" "ip_version_raw=ip utility, iproute2-ss171113" "reference: ip version recorded"
assert_contains "$env" "pagesize=4096" "reference: page size recorded"
assert_contains "$env" "mtu_wlan2=1500" "reference: hotspot MTU recorded for the given interface"
assert_contains "$env" "rom_overlays=com.miui.tethering.overlay,com.vendor.overlay.test" "reference: overlay package names recorded"
[ -f "$D/qos.owner" ] && fail "detection created QoS state" || pass "detection creates no QoS state"
[ -f "$D/global.conf" ] && fail "detection created policy state" || pass "detection creates no policy state"

# show prints the recorded file; doctor prints the recorded environment.
out=$(run_script discovery.sh show)
assert_contains "$out" "sdk=37" "show prints the recorded environment"
out=$(run_script doctor.sh 2>&1)
assert_contains "$out" "kernel: 4.14.357-reforge (GKI: vendor)" "doctor prints the recorded kernel and GKI status"
assert_contains "$out" "soc: SM6150 (sources: ro.soc.model,ro.board.platform,soc0/machine,ro.hardware,cpuinfo; agree: 4)" "doctor prints the recorded SoC"
assert_contains "$out" "root-manager: KernelSU KernelSU v3.4.2" "doctor prints the recorded root manager"
assert_contains "$out" "tc: $BIN/tc tc utility, iproute2-ss171113 (kind: unknown)" "doctor prints the recorded tc"
if run_script discovery.sh bogus >/dev/null 2>&1; then
    fail "unknown subcommand exits non-zero"
else
    pass "unknown subcommand exits non-zero"
fi

# --- fixture 2: GKI Pixel-like (SDK 36, 6.12-android16, gs201, brcmfmac, Magisk)
new_fixture
cat > "$FIX/getprop.txt" <<'EOF'
ro.build.version.sdk=36
ro.build.version.release=16
ro.vendor.build.version.sdk=36
ro.vndk.version=36
ro.soc.model=gs201
ro.board.platform=gs201
ro.hardware=gs201
ro.product.brand=google
ro.product.device=husky
ro.build.display.id=AP3A.241005.015
ro.build.flavor=husky-user
EOF
printf '6.12.42-android16-6-gabcdef1234\n' > "$FIX/uname.txt"
printf 'Google Tensor G3 (gs201)\n' > "$FIX/soc0/machine"
printf 'Hardware\t: gs201\n' > "$FIX/cpuinfo"
printf 'brcmfmac 1234567 0 - Live 0x00000000\n' > "$FIX/lsmod.txt"
printf 'gs201.ko\n' > "$FIX/vendor-modules/gs201.ko"
mkdir -p "$FIX/adb/magisk"
printf '#!/bin/sh\nexit 0\n' > "$FIX/adb/magisk/busybox"; chmod 0755 "$FIX/adb/magisk/busybox"
export SCGKEG_MAGISK="$BIN/magisk"
printf '27002\n' > "$FIX/magisk.txt"

run_script discovery.sh detect
env=$(env_of)
assert_contains "$env" "sdk=36" "pixel: SDK recorded"
assert_contains "$env" "soc=gs201" "pixel: SoC recorded"
assert_contains "$env" "soc_agree=5" "pixel: all 5 SoC sources agree"
assert_contains "$env" "wifi_driver=brcmfmac" "pixel: brcmfmac driver"
assert_contains "$env" "wifi_chipset=broadcom" "pixel: brcmfmac is a Broadcom chip, not a SoC identifier"
assert_contains "$env" "kernel_release=6.12.42-android16-6-gabcdef1234" "pixel: kernel release recorded"
assert_contains "$env" "kernel_gki=gki" "pixel: KMI marker means GKI"
assert_contains "$env" "kernel_gki_signals=kmi_marker=yes,dlkm_vendor=yes,dlkm_system=no,version_ge_510=yes" "pixel: GKI signals recorded"
assert_contains "$env" "root_manager=Magisk" "pixel: Magisk detected when ksud is absent"
assert_contains "$env" "root_manager_version=27002" "pixel: Magisk version from magisk -V"
assert_contains "$env" "state_root=$FIX/adb/magisk/scgkeg" "pixel: state root follows the Magisk directory"
assert_contains "$env" "busybox_path=$FIX/adb/magisk/busybox" "pixel: BusyBox path follows Magisk"
assert_contains "$env" "tethering_apex_version=unknown" "pixel: unreadable APEX version is unknown, never inferred from SDK"

# --- fixture 3: MediaTek (SDK 34, 5.15, mt6893; GKI signals disagree)
new_fixture
cat > "$FIX/getprop.txt" <<'EOF'
ro.build.version.sdk=34
ro.build.version.release=14
ro.soc.model=MT6893
ro.board.platform=mt6893
ro.hardware=mt6893
ro.product.brand=Xiaomi
ro.product.device=venus
EOF
printf '5.15.41-g1234567890ab\n' > "$FIX/uname.txt"
printf 'MediaTek MT6893\n' > "$FIX/soc0/machine"
printf 'Hardware\t: MediaTek MT6893\n' > "$FIX/cpuinfo"
printf '[ 2.000000] mt66xx chip id 0x6893\n' > "$FIX/dmesg.txt"
printf 'mt6893.ko\n' > "$FIX/vendor-modules/mt6893.ko"
export SCGKEG_KSUD="$BIN/ksud"
printf 'KernelSU v3.4.2\n' > "$FIX/ksud.txt"
mkdir -p "$FIX/adb/ksu/bin"
printf '#!/bin/sh\nexit 0\n' > "$FIX/adb/ksu/bin/busybox"; chmod 0755 "$FIX/adb/ksu/bin/busybox"

run_script discovery.sh detect
env=$(env_of)
assert_contains "$env" "soc=MT6893" "mtk: SoC recorded"
assert_contains "$env" "soc_agree=5" "mtk: all SoC sources agree"
assert_contains "$env" "wifi_driver=mt66xx" "mtk: driver found in dmesg when lsmod is empty"
assert_contains "$env" "wifi_driver_sources=dmesg" "mtk: dmesg recorded as the driver source"
assert_contains "$env" "wifi_chipset=mediatek" "mtk: driver maps to MediaTek"
assert_contains "$env" "kernel_gki=unknown" "mtk: 5.15 + DLKM without a KMI marker is ambiguous, not GKI"
assert_contains "$env" "kernel_gki_signals=kmi_marker=no,dlkm_vendor=yes,dlkm_system=no,version_ge_510=yes" "mtk: both disagreeing signals recorded"

# --- fixture 4: SDK 30 (no ro.soc.model — fall back, do not fail)
new_fixture
cat > "$FIX/getprop.txt" <<'EOF'
ro.build.version.sdk=30
ro.build.version.release=11
ro.board.platform=sm8150
ro.hardware=qcom
ro.product.brand=OnePlus
ro.product.device=OnePlus7Pro
EOF
printf '4.19.191-perf+\n' > "$FIX/uname.txt"
printf 'Qualcomm Technologies, Inc. SM8150\n' > "$FIX/soc0/machine"
printf 'Hardware\t: Qualcomm Technologies, Inc. SM8150\n' > "$FIX/cpuinfo"
printf 'qcacld 1234567 0 - Live 0x00000000\n' > "$FIX/lsmod.txt"
export SCGKEG_KSUD="$BIN/ksud"
printf 'KernelSU v3.4.2\n' > "$FIX/ksud.txt"
mkdir -p "$FIX/adb/ksu/bin"

run_script discovery.sh detect
env=$(env_of)
assert_contains "$env" "sdk=30" "sdk30: SDK recorded"
assert_contains "$env" "soc=sm8150" "sdk30: SoC falls back to ro.board.platform when ro.soc.model is absent"
assert_contains "$env" "soc_sources=ro.board.platform,soc0/machine,ro.hardware,cpuinfo" "sdk30: absent ro.soc.model is not listed as a source"
assert_contains "$env" "soc_agree=3" "sdk30: 3 sources agree on sm8150"
assert_contains "$env" "kernel_gki=vendor" "sdk30: 4.19 vendor kernel"

# --- fixture 5: vendor kernel with an androidXX substring but no KMI generation
new_fixture
cat > "$FIX/getprop.txt" <<'EOF'
ro.build.version.sdk=31
ro.build.version.release=12
ro.soc.model=SM8250
ro.board.platform=sm8250
ro.hardware=qcom
EOF
printf '5.4.242-android12-gabcdef1234\n' > "$FIX/uname.txt"
export SCGKEG_KSUD="$BIN/ksud"
printf 'KernelSU v3.4.2\n' > "$FIX/ksud.txt"
mkdir -p "$FIX/adb/ksu"

run_script discovery.sh detect
env=$(env_of)
assert_contains "$env" "kernel_release=5.4.242-android12-gabcdef1234" "android-substring: kernel release recorded"
assert_contains "$env" "kernel_gki=vendor" "android-substring: android12 without a KMI generation number is not GKI"
assert_contains "$env" "kernel_gki_signals=kmi_marker=no,dlkm_vendor=no,dlkm_system=no,version_ge_510=no" "android-substring: signals recorded"

# --- fixture 6: APatch + 16 KB page size (Samsung Exynos)
new_fixture
cat > "$FIX/getprop.txt" <<'EOF'
ro.build.version.sdk=35
ro.build.version.release=15
ro.board.platform=exynos2100
ro.hardware=exynos2100
ro.product.brand=samsung
ro.product.device=c1s
EOF
printf '5.10.43-android12-9-g1234567890ab\n' > "$FIX/uname.txt"
printf 'Samsung Exynos 2100\n' > "$FIX/soc0/machine"
printf 'Hardware\t: Samsung Exynos 2100\n' > "$FIX/cpuinfo"
printf 'brcmfmac 1234567 0 - Live 0x00000000\n' > "$FIX/lsmod.txt"
printf 'exynos2100.ko\n' > "$FIX/vendor-modules/exynos2100.ko"
printf '16384\n' > "$FIX/pagesize.txt"
export SCGKEG_APD="$BIN/apd"
printf 'APatch 0.11.3\n' > "$FIX/apd.txt"
mkdir -p "$FIX/adb/ap/bin"
printf '#!/bin/sh\nexit 0\n' > "$FIX/adb/ap/bin/busybox"; chmod 0755 "$FIX/adb/ap/bin/busybox"

run_script discovery.sh detect
env=$(env_of)
assert_contains "$env" "soc=exynos2100" "apatch: SoC falls back to ro.board.platform"
assert_contains "$env" "kernel_gki=gki" "apatch: KMI marker means GKI"
assert_contains "$env" "root_manager=APatch" "apatch: APatch detected when ksud and magisk are absent"
assert_contains "$env" "root_manager_version=APatch 0.11.3" "apatch: version from apd"
assert_contains "$env" "state_root=$FIX/adb/ap/scgkeg" "apatch: state root follows the APatch directory"
assert_contains "$env" "busybox_path=$FIX/adb/ap/bin/busybox" "apatch: BusyBox path follows APatch"
assert_contains "$env" "pagesize=16384" "apatch: 16 KB page size recorded"

# --- fixture 7: almost nothing available (graceful unknown, never a failure)
new_fixture
cat > "$FIX/getprop.txt" <<'EOF'
ro.build.version.sdk=33
ro.build.version.release=13
EOF
printf '5.4.0-test\n' > "$FIX/uname.txt"
export SCGKEG_LSMOD=/nonexistent/lsmod SCGKEG_DUMPSYS=/nonexistent/dumpsys SCGKEG_GETCONF=/nonexistent/getconf
rm -f "$BIN/tc"
( PATH="$BIN:/usr/bin:/bin" run_script discovery.sh detect )
cp "$PROJECT_ROOT/tests/mocks/tc" "$BIN/tc"; chmod 0755 "$BIN/tc"
env=$(env_of)
assert_contains "$env" "sdk=33" "minimal: SDK still recorded"
assert_contains "$env" "soc=unknown" "minimal: no SoC source means unknown, not a failure"
assert_contains "$env" "soc_sources=none" "minimal: no SoC sources"
assert_contains "$env" "wifi_driver=unknown" "minimal: no driver source means unknown"
assert_contains "$env" "tethering_apex_version=unknown" "minimal: no dumpsys means unknown"
assert_contains "$env" "pagesize=unknown" "minimal: no getconf means unknown"
assert_contains "$env" "tc_present=no" "minimal: no tc binary means tc_present=no"
assert_contains "$env" "tc_version_raw=unknown" "minimal: no tc means no version"
assert_contains "$env" "root_manager=unknown" "minimal: no manager means unknown"
assert_contains "$env" "kernel_gki=vendor" "minimal: 5.4 with no DLKM is a vendor kernel"

# show re-detects when the record is missing.
rm -f "$STATE/data/environment"
out=$(run_script discovery.sh show)
assert_contains "$out" "sdk=33" "show re-detects when the record is missing"

# --- tc present but -V unreadable: present stays yes, version is unknown ---
cat > "$BIN/tc" <<'SH'
#!/bin/sh
case "${1:-}" in
  -V) exit 1 ;;
  *) exit 0 ;;
esac
SH
chmod 0755 "$BIN/tc"
run_script discovery.sh detect >/dev/null 2>&1
env=$(env_of)
assert_contains "$env" "tc_present=yes" "tc -V failing: the binary is still present"
assert_contains "$env" "tc_version_raw=unknown" "tc -V failing: version is unknown"
cp "$PROJECT_ROOT/tests/mocks/tc" "$BIN/tc"; chmod 0755 "$BIN/tc"

finish
