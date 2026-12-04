#!/system/bin/sh
# SCGKEG — runtime environment detection (C-C1)
# Author: GEKA (@GEKA_EP)
# Channel: https://t.me/SCGKEG
#
# Measures the device once at runtime — Android SDK/release, vendor SDK,
# Tethering APEX version, SoC identity, Wi-Fi driver, ROM label, kernel +
# GKI status, root manager, tc/ip version, state root, BusyBox path, page
# size, hotspot-interface MTU — and records the facts in
# data/environment (KEY=value). Detection only:
#
#   - it never gates a backend (that is C-C5's capabilities() probes);
#   - it never changes any QoS behaviour;
#   - it never decides a verdict (that is U1's probe / U4's compat report).
#
# Consumers: the U3 offload registry (SoC), C-C4 install gates, C-C5
# capability probes, C-C11 compat report, doctor.sh (environment section).
# Signals are matrix §2: S-01, S-02, S-03, S-04, S-05, S-16, S-17, S-20,
# S-21, S-24, S-29, S-31, S-32. No Repeated Apply test: no QoS path is
# touched — this file only reads.
#
# Commands (when executed, not sourced):
#   detect [IFACE]   measure the environment, write data/environment
#   refresh [IFACE]  same as detect (re-measure)
#   show             print the recorded environment (detect first if missing)
#
# All commands are resolved through find_cmd (never bare getprop/uname/
# lsmod/...), with the SCGKEG_* env overrides the test harness sets. The
# filesystem roots (/data/adb, /sys/devices/soc0, /proc/cpuinfo, ...) are
# overridable the same way so fixtures can stand in for a real device.

# Already loaded (common.sh sources this file; executing it sources
# common.sh, which re-sources this file): a second load is a no-op. Do NOT
# export the flag: an executed child must load fresh, a sourced parent
# must see it set.
if [ -n "${SCGKEG_DISCOVERY_LOADED:-}" ]; then
    return 0 2>/dev/null || exit 0
fi
SCGKEG_DISCOVERY_LOADED=1

# When executed directly, load common.sh first (which re-sources this file
# for the functions only — the guard above makes that a no-op). When
# sourced, common.sh is already loaded and scgkeg_log exists.
if ! command -v scgkeg_log >/dev/null 2>&1; then
    case "$0" in
        */*) MODDIR=${0%/*} ;;
        *) MODDIR=. ;;
    esac
    case "$MODDIR" in
        */*) ROOTDIR=${MODDIR%/*} ;;
        *) ROOTDIR=. ;;
    esac
    [ -n "$ROOTDIR" ] || ROOTDIR=.
    SCGKEG_ROOT="$ROOTDIR"
    export SCGKEG_ROOT
    COMMON="$ROOTDIR/scripts/common.sh"
    if [ ! -f "$COMMON" ]; then
        printf 'discovery.sh: common.sh is missing\n' >&2
        exit 1
    fi
    # shellcheck disable=SC1090
    . "$COMMON" || exit 1
fi

# Resolved commands (env override wins, like diag_export.sh). A missing
# command is not an error here: every detector records "unknown" for the
# signal it cannot read, so detection degrades instead of failing.
SCGKEG_GETPROP="${SCGKEG_GETPROP:-$(find_cmd getprop /system/bin/getprop)}"
SCGKEG_UNAME="${SCGKEG_UNAME:-$(find_cmd uname /system/bin/uname)}"
SCGKEG_LSMOD="${SCGKEG_LSMOD:-$(find_cmd lsmod /system/bin/lsmod)}"
SCGKEG_DMESG="${SCGKEG_DMESG:-$(find_cmd dmesg /system/bin/dmesg)}"
SCGKEG_DUMPSYS="${SCGKEG_DUMPSYS:-$(find_cmd dumpsys /system/bin/dumpsys)}"
SCGKEG_GETCONF="${SCGKEG_GETCONF:-$(find_cmd getconf /system/bin/getconf)}"
SCGKEG_CMD="${SCGKEG_CMD:-$(find_cmd cmd /system/bin/cmd)}"
SCGKEG_KSUD="${SCGKEG_KSUD:-$(find_cmd ksud /data/adb/ksu/bin/ksud)}"
SCGKEG_MAGISK="${SCGKEG_MAGISK:-$(find_cmd magisk /system/bin/magisk)}"
SCGKEG_APD="${SCGKEG_APD:-$(find_cmd apd /data/adb/ap/bin/apd)}"
SCGKEG_LS="${SCGKEG_LS:-$(find_cmd ls /system/bin/ls)}"

# Filesystem roots (env-overridable for test fixtures).
SCGKEG_ADB_DIR="${SCGKEG_ADB_DIR:-/data/adb}"
SCGKEG_SYS_SOC_DIR="${SCGKEG_SYS_SOC_DIR:-/sys/devices/soc0}"
SCGKEG_SYS_MODULE_DIR="${SCGKEG_SYS_MODULE_DIR:-/sys/module}"
SCGKEG_PROC_CPUINFO="${SCGKEG_PROC_CPUINFO:-/proc/cpuinfo}"
SCGKEG_PROC_VERSION="${SCGKEG_PROC_VERSION:-/proc/version}"
SCGKEG_VENDOR_MODULES_DIR="${SCGKEG_VENDOR_MODULES_DIR:-/vendor/lib/modules}"
SCGKEG_SYSTEM_MODULES_DIR="${SCGKEG_SYSTEM_MODULES_DIR:-/system/lib/modules}"
SCGKEG_PRODUCT_OVERLAY_DIR="${SCGKEG_PRODUCT_OVERLAY_DIR:-/product/overlay}"
SCGKEG_VENDOR_OVERLAY_DIR="${SCGKEG_VENDOR_OVERLAY_DIR:-/vendor/overlay}"
SCGKEG_ENVIRONMENT_FILE="${SCGKEG_ENVIRONMENT_FILE:-$SCGKEG_DATA_DIR/environment}"

# --- small helpers ---------------------------------------------------------
# One line, trimmed, or empty. A getprop value is a single line; taking the
# first line keeps a hostile or wrapped value from breaking the KEY=value
# record.
_scd_clean() {
    printf '%s' "${1:-}" | "$SCGKEG_SED" -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | "$SCGKEG_SED" -n '1p'
}

_scd_or_unknown() {
    if [ -n "${1:-}" ]; then printf '%s\n' "$1"; else printf 'unknown\n'; fi
}

# Lowercase, alphanumerics only — for comparing SoC spellings ("SM6150"
# vs "sm6150", "Qualcomm SM6150" vs "sm6150"). sed, not tr: tr is still a
# bare command in this tree (C-C3's scope) and discovery must use resolved
# commands from the start.
_scd_norm() {
    printf '%s' "${1:-}" | "$SCGKEG_SED" -e 'y/ABCDEFGHIJKLMNOPQRSTUVWXYZ/abcdefghijklmnopqrstuvwxyz/' -e 's/[^a-z0-9]//g'
}

_scd_getprop() {
    scgkeg_cmd_usable "$SCGKEG_GETPROP" || return 0
    _scd_clean "$("$SCGKEG_GETPROP" "$1" 2>/dev/null)"
}

_scd_read_file() {
    [ -f "${1:-}" ] || return 0
    _scd_clean "$("$SCGKEG_CAT" "$1" 2>/dev/null)"
}

# A directory counts as populated when ls returns at least one entry.
_scd_dir_populated() {
    scgkeg_cmd_usable "$SCGKEG_LS" || return 1
    [ -d "${1:-}" ] || return 1
    [ -n "$("$SCGKEG_LS" "$1" 2>/dev/null | "$SCGKEG_SED" -n '1p')" ]
}

# Append one KEY=value line to the record being built.
_scd_emit() {
    printf '%s=%s\n' "$1" "$2" >> "$_scd_out"
}

# --- S-01 / S-03 / S-24: Android, vendor SDK, ROM label --------------------
_scd_tethering_apex_version() {
    scgkeg_cmd_usable "$SCGKEG_DUMPSYS" || { printf 'unknown\n'; return 0; }
    ver=$("$SCGKEG_DUMPSYS" package com.android.tethering 2>/dev/null \
        | "$SCGKEG_SED" -n 's/^[[:space:]]*versionName=//p' | "$SCGKEG_SED" -n '1p')
    _scd_or_unknown "$(_scd_clean "$ver")"
}

_scd_detect_android() {
    sdk=$(_scd_getprop ro.build.version.sdk)
    case "$sdk" in ''|*[!0-9]*) sdk=unknown ;; esac
    _scd_emit sdk "$sdk"
    _scd_emit android_release "$(_scd_or_unknown "$(_scd_getprop ro.build.version.release)")"
    vsdk=$(_scd_getprop ro.vendor.build.version.sdk)
    case "$vsdk" in ''|*[!0-9]*) vsdk=unknown ;; esac
    _scd_emit vendor_sdk "$vsdk"
    _scd_emit vndk_version "$(_scd_or_unknown "$(_scd_getprop ro.vndk.version)")"
    _scd_emit rom_display_id "$(_scd_or_unknown "$(_scd_getprop ro.build.display.id)")"
    _scd_emit rom_incremental "$(_scd_or_unknown "$(_scd_getprop ro.build.version.incremental)")"
    _scd_emit rom_brand "$(_scd_or_unknown "$(_scd_getprop ro.product.brand)")"
    _scd_emit rom_device "$(_scd_or_unknown "$(_scd_getprop ro.product.device)")"
    _scd_emit rom_flavor "$(_scd_or_unknown "$(_scd_getprop ro.build.flavor)")"
    _scd_emit tethering_apex_version "$(_scd_tethering_apex_version)"
}

# --- S-24: ROM overlay package names (best effort, names only) -------------
_scd_detect_overlays() {
    names=""
    if scgkeg_cmd_usable "$SCGKEG_LS"; then
        names=$({
            for dir in "$SCGKEG_PRODUCT_OVERLAY_DIR" "$SCGKEG_VENDOR_OVERLAY_DIR"; do
                [ -d "$dir" ] && "$SCGKEG_LS" "$dir" 2>/dev/null
            done
            if scgkeg_cmd_usable "$SCGKEG_CMD"; then
                "$SCGKEG_CMD" overlay list 2>/dev/null | "$SCGKEG_AWK" '{ print $1 }'
            fi
        } | "$SCGKEG_AWK" '
            /^[a-z][a-z0-9_.]*$/ && !seen[$0]++ {
                if (n) printf ","
                printf "%s", $0
                n = 1
            }
            END { if (n) printf "\n" }')
    fi
    _scd_emit rom_overlays "${names:-none}"
}

# --- S-04: SoC identity (combine >= 2 sources; record which agreed) -------
_scd_soc_source() {
    # $1 = source name, $2 = value. Appends the source to the list when it
    # provided a value; counts it as agreeing when its normalised form
    # contains the chosen SoC (substring, so "Qualcomm SM6150" agrees
    # with "sm6150" while "qcom" does not).
    [ -n "${2:-}" ] || return 0
    if [ -n "$_scd_soc_sources" ]; then _scd_soc_sources="$_scd_soc_sources,$1"; else _scd_soc_sources="$1"; fi
    if [ -n "$_scd_soc_norm" ]; then
        src_norm=$(_scd_norm "$2")
        case "$src_norm" in
            *"$_scd_soc_norm"*) _scd_soc_agree=$((_scd_soc_agree + 1)) ;;
        esac
    fi
}

_scd_detect_soc() {
    model=$(_scd_getprop ro.soc.model)
    platform=$(_scd_getprop ro.board.platform)
    hardware=$(_scd_getprop ro.hardware)
    machine=$(_scd_read_file "$SCGKEG_SYS_SOC_DIR/machine")
    soc_id=$(_scd_read_file "$SCGKEG_SYS_SOC_DIR/soc_id")
    family=$(_scd_read_file "$SCGKEG_SYS_SOC_DIR/family")
    cpuinfo=$(_scd_clean "$("$SCGKEG_SED" -n 's/^Hardware[[:space:]]*:[[:space:]]*//p' "$SCGKEG_PROC_CPUINFO" 2>/dev/null | "$SCGKEG_SED" -n '1p')")
    # Chosen value: first non-empty in priority order. ro.soc.model is
    # absent on SDK 30 — that is not an error, the fallbacks cover it.
    soc=""
    for candidate in "$model" "$platform" "$machine" "$hardware" "$cpuinfo"; do
        if [ -n "$candidate" ]; then soc=$candidate; break; fi
    done
    _scd_soc_norm=$(_scd_norm "$soc")
    _scd_soc_sources=""
    _scd_soc_agree=0
    _scd_soc_source "ro.soc.model" "$model"
    _scd_soc_source "ro.board.platform" "$platform"
    _scd_soc_source "soc0/machine" "$machine"
    _scd_soc_source "ro.hardware" "$hardware"
    _scd_soc_source "cpuinfo" "$cpuinfo"
    _scd_emit soc "$(_scd_or_unknown "$soc")"
    _scd_emit soc_sources "${_scd_soc_sources:-none}"
    _scd_emit soc_agree "$_scd_soc_agree"
    _scd_emit soc_model "$(_scd_or_unknown "$model")"
    _scd_emit soc_platform "$(_scd_or_unknown "$platform")"
    _scd_emit soc_hardware "$(_scd_or_unknown "$hardware")"
    _scd_emit soc_machine "$(_scd_or_unknown "$machine")"
    _scd_emit soc_id "$(_scd_or_unknown "$soc_id")"
    _scd_emit soc_family "$(_scd_or_unknown "$family")"
    _scd_emit soc_cpuinfo "$(_scd_or_unknown "$cpuinfo")"
}

# --- S-05: Wi-Fi driver / chipset (driver is not a SoC identifier) ---------
_scd_driver_match() {
    # First driver token in the text, or nothing.
    printf '%s\n' "${1:-}" | "$SCGKEG_GREP" -ioE 'qcacld[A-Za-z0-9_]*|qca_cld[A-Za-z0-9_]*|brcmfmac|mt66[A-Za-z0-9_]*|sprdwl[A-Za-z0-9_]*|hi110[A-Za-z0-9_]*' 2>/dev/null | "$SCGKEG_SED" -n '1p'
}

_scd_detect_wifi() {
    hit_lsmod=""; hit_sys=""; hit_dmesg=""
    if scgkeg_cmd_usable "$SCGKEG_LSMOD"; then
        hit_lsmod=$(_scd_driver_match "$("$SCGKEG_LSMOD" 2>/dev/null)")
    fi
    if [ -d "$SCGKEG_SYS_MODULE_DIR" ] && scgkeg_cmd_usable "$SCGKEG_LS"; then
        hit_sys=$(_scd_driver_match "$("$SCGKEG_LS" "$SCGKEG_SYS_MODULE_DIR" 2>/dev/null)")
    fi
    if scgkeg_cmd_usable "$SCGKEG_DMESG"; then
        hit_dmesg=$(_scd_driver_match "$("$SCGKEG_DMESG" 2>/dev/null)")
    fi
    driver=""
    sources=""
    for pair in "lsmod|$hit_lsmod" "sys_module|$hit_sys" "dmesg|$hit_dmesg"; do
        src=${pair%%|*}; hit=${pair#*|}
        [ -n "$hit" ] || continue
        if [ -n "$sources" ]; then sources="$sources,$src"; else sources="$src"; fi
        [ -z "$driver" ] && driver=$hit
    done
    # Driver -> connectivity chipset (first match wins). Broadcom Wi-Fi is
    # not a SoC identifier: Tensor and many Exynos/Samsung phones share it.
    chipset=unknown
    case "$driver" in
        *qcacld*|*qca_cld*) chipset=qualcomm ;;
        *brcmfmac*) chipset=broadcom ;;
        *mt66*) chipset=mediatek ;;
        *sprdwl*) chipset=unisoc ;;
        *hi110*) chipset=hisilicon ;;
    esac
    _scd_emit wifi_driver "$(_scd_or_unknown "$driver")"
    _scd_emit wifi_driver_sources "${sources:-none}"
    _scd_emit wifi_chipset "$chipset"
}

# --- S-17: kernel + GKI (combine >= 2 signals) -----------------------------
_scd_detect_kernel() {
    release=""
    if scgkeg_cmd_usable "$SCGKEG_UNAME"; then
        release=$(_scd_clean "$("$SCGKEG_UNAME" -r 2>/dev/null)")
    fi
    _scd_emit kernel_release "$(_scd_or_unknown "$release")"
    # Leading numeric dotted components: 4.14.357-reforge -> 4.14.357.
    kver=$(printf '%s' "$release" | "$SCGKEG_SED" -e 's/^[^0-9]*//' -e 's/[^0-9.].*$//' -e 's/\.$//')
    _scd_emit kernel_version "$(_scd_or_unknown "$kver")"
    _scd_emit kernel_proc_version "$(_scd_or_unknown "$(_scd_read_file "$SCGKEG_PROC_VERSION")")"
    # Signal 1: the KMI marker -android<release>-<kmi-gen>- . A vendor
    # kernel can keep an androidXX substring without a KMI generation
    # (e.g. 5.4.242-android12-g...), which is NOT a marker.
    kmi=no
    printf '%s' "$release" | "$SCGKEG_GREP" -Eq 'android[0-9]+-[0-9]+-' 2>/dev/null && kmi=yes
    # Signal 2: DLKM layout — a populated /vendor/lib/modules leans GKI.
    dlkm=no
    _scd_dir_populated "$SCGKEG_VENDOR_MODULES_DIR" && dlkm=yes
    sysmod=no
    _scd_dir_populated "$SCGKEG_SYSTEM_MODULES_DIR" && sysmod=yes
    # Signal 3: kernel >= 5.10 (weak on its own — vendor forks of 5.10+
    # exist without KMI).
    ge510=no
    major=${kver%%.*}; rest=${kver#*.}; minor=${rest%%.*}
    case "$major$minor" in
        ''|*[!0-9]*) ;;
        *) if [ "$major" -gt 5 ] || { [ "$major" -eq 5 ] && [ "$minor" -ge 10 ]; }; then ge510=yes; fi ;;
    esac
    # Outcome: the KMI marker is the strong signal; without it, a 5.10+
    # kernel or a DLKM layout is ambiguous (vendor fork), not GKI.
    gki=unknown
    if [ "$kmi" = "yes" ]; then
        gki=gki
    elif [ "$dlkm" = "no" ] && [ "$ge510" = "no" ]; then
        gki=vendor
    fi
    _scd_emit kernel_gki "$gki"
    _scd_emit kernel_gki_signals "kmi_marker=$kmi,dlkm_vendor=$dlkm,dlkm_system=$sysmod,version_ge_510=$ge510"
}

# --- S-20 / S-31 / S-21: root manager, state root, BusyBox ------------------
_scd_detect_root() {
    manager=unknown; version=unknown; mgr_source=none; others=""
    ksud_present=0; magisk_present=0; apd_present=0
    scgkeg_cmd_usable "$SCGKEG_KSUD" && ksud_present=1
    scgkeg_cmd_usable "$SCGKEG_MAGISK" && magisk_present=1
    # APatch: the daemon binary, or the /data/adb/ap directory.
    if scgkeg_cmd_usable "$SCGKEG_APD" || [ -d "$SCGKEG_ADB_DIR/ap" ]; then apd_present=1; fi
    if [ "$ksud_present" = "1" ]; then
        raw=$(_scd_clean "$("$SCGKEG_KSUD" --version 2>/dev/null)")
        case "$raw" in
            *Next*|*next*) manager="KernelSU-Next" ;;
            *ReSukiSU*) manager="ReSukiSU" ;;
            *SukiSU*|*sukisu*) manager="SukiSU" ;;
            *) manager="KernelSU" ;;
        esac
        version=$raw
        mgr_source=ksud
    fi
    if [ "$magisk_present" = "1" ]; then
        if [ "$manager" = "unknown" ]; then
            manager="Magisk"
            version=$(_scd_clean "$("$SCGKEG_MAGISK" -V 2>/dev/null)")
            mgr_source=magisk
        else
            others="Magisk"
        fi
    fi
    if [ "$apd_present" = "1" ]; then
        if [ "$manager" = "unknown" ]; then
            manager="APatch"
            if scgkeg_cmd_usable "$SCGKEG_APD"; then
                version=$(_scd_clean "$("$SCGKEG_APD" -V 2>/dev/null)")
            fi
            mgr_source=apd
        else
            if [ -n "$others" ]; then others="$others,APatch"; else others="APatch"; fi
        fi
    fi
    # No binary found: fall back to the manager env (KernelSU sets $KSU,
    # Magisk sets $MAGISK_VER). Never getprop for the manager app version.
    if [ "$manager" = "unknown" ]; then
        if [ "${KSU:-}" = "true" ]; then
            manager="KernelSU"; mgr_source="env"
        elif [ -n "${MAGISK_VER:-}" ]; then
            manager="Magisk"; version="$MAGISK_VER"; mgr_source="env"
        fi
    fi
    _scd_emit root_manager "$manager"
    _scd_emit root_manager_version "$(_scd_or_unknown "$version")"
    _scd_emit root_manager_source "$mgr_source"
    _scd_emit root_manager_others "${others:-none}"
    # State root: the detected manager's directory first, then whichever
    # manager directory exists, then the current KSU default. Recorded
    # only — this does not re-point the running module (C-C1 detects).
    state_root="$SCGKEG_ADB_DIR/ksu/scgkeg"
    found=0
    case "$manager" in
        KernelSU*|SukiSU*|ReSukiSU*)
            if [ -d "$SCGKEG_ADB_DIR/ksu" ]; then state_root="$SCGKEG_ADB_DIR/ksu/scgkeg"; found=1; fi ;;
        Magisk)
            if [ -d "$SCGKEG_ADB_DIR/magisk" ]; then state_root="$SCGKEG_ADB_DIR/magisk/scgkeg"; found=1; fi ;;
        APatch)
            if [ -d "$SCGKEG_ADB_DIR/ap" ]; then state_root="$SCGKEG_ADB_DIR/ap/scgkeg"; found=1; fi ;;
    esac
    if [ "$found" = "0" ]; then
        if [ -d "$SCGKEG_ADB_DIR/ksu" ]; then
            state_root="$SCGKEG_ADB_DIR/ksu/scgkeg"
        elif [ -d "$SCGKEG_ADB_DIR/magisk" ]; then
            state_root="$SCGKEG_ADB_DIR/magisk/scgkeg"
        elif [ -d "$SCGKEG_ADB_DIR/ap" ]; then
            state_root="$SCGKEG_ADB_DIR/ap/scgkeg"
        fi
    fi
    _scd_emit state_root "$state_root"
    # BusyBox: probe the per-manager locations in order.
    busybox=none
    for candidate in "$SCGKEG_ADB_DIR/ksu/bin/busybox" "$SCGKEG_ADB_DIR/magisk/busybox" "$SCGKEG_ADB_DIR/ap/bin/busybox" "$KSU_BUSYBOX"; do
        if [ -x "$candidate" ]; then busybox=$candidate; break; fi
    done
    _scd_emit busybox_path "$busybox"
}

# --- S-16: tc / ip version + kind -------------------------------------------
_scd_detect_tc() {
    tc_present=no; tc_cmd=""; tc_version=unknown
    if scgkeg_tc_resolve 2>/dev/null; then
        tc_present=yes
        tc_cmd=$SCGKEG_TC_CMD
        tc_version=$(_scd_clean "$(scgkeg_tc -V 2>/dev/null)")
        [ -n "$tc_version" ] || tc_version=unknown
    fi
    _scd_emit tc_present "$tc_present"
    _scd_emit tc_path "${tc_cmd:-none}"
    _scd_emit tc_version_raw "$tc_version"
    # Kind is decided by live trial (C-C5), never by the command string
    # containing "busybox" (audit 5.14): a BusyBox tc reached through a
    # path without "busybox" in the name would be misclassified as
    # iproute2. Until the trial exists, the kind is honestly unknown.
    _scd_emit tc_kind "unknown"
    ip_path=none; ip_version=unknown
    if scgkeg_cmd_usable "$SCGKEG_IP"; then
        ip_path=$SCGKEG_IP
        ip_version=$(_scd_clean "$("$SCGKEG_IP" -V 2>/dev/null)")
        [ -n "$ip_version" ] || ip_version=unknown
    fi
    _scd_emit ip_path "$ip_path"
    _scd_emit ip_version_raw "$ip_version"
}

# --- S-29: 16 KB page size ---------------------------------------------------
_scd_detect_pagesize() {
    pagesize=unknown
    if scgkeg_cmd_usable "$SCGKEG_GETCONF"; then
        raw=$(_scd_clean "$("$SCGKEG_GETCONF" PAGESIZE 2>/dev/null)")
        case "$raw" in ''|*[!0-9]*) ;; *) pagesize=$raw ;; esac
    fi
    _scd_emit pagesize "$pagesize"
}

# --- S-32: interface MTU (belongs to the interface, read per hotspot) -------
_scd_detect_mtu() {
    iface="${1:-}"
    [ -n "$iface" ] || return 0
    scgkeg_valid_iface "$iface" || return 0
    mtu=""
    sysfs="${SCGKEG_SYS_CLASS_NET:-/sys/class/net}/$iface/mtu"
    if [ -f "$sysfs" ]; then mtu=$(_scd_read_file "$sysfs"); fi
    if [ -z "$mtu" ] && scgkeg_cmd_usable "$SCGKEG_IP"; then
        mtu=$("$SCGKEG_IP" link show dev "$iface" 2>/dev/null \
            | "$SCGKEG_SED" -n 's/.*mtu \([0-9][0-9]*\).*/\1/p' | "$SCGKEG_SED" -n '1p')
    fi
    case "$mtu" in ''|*[!0-9]*) mtu=unknown ;; esac
    _scd_emit "mtu_$iface" "$mtu"
}

# --- entry points ------------------------------------------------------------
scgkeg_discover_environment() {
    scgkeg_init_state >/dev/null 2>&1 || true
    _scd_out="$SCGKEG_ENVIRONMENT_FILE.new.$$"
    {
        printf '# SCGKEG runtime environment — recorded by scripts/discovery.sh (C-C1).\n'
        printf '# Detection only: these facts never gate a backend and never change QoS behaviour.\n'
        printf '# Consumers: U3 registry (SoC), C-C4 install gates, C-C5 capability probes,\n'
        printf '# C-C11 compat report, doctor.sh (environment section).\n'
    } > "$_scd_out" 2>/dev/null || return 1
    epoch=$(scgkeg_now 2>/dev/null)
    [ -n "$epoch" ] || epoch=0
    _scd_emit detected_epoch "$epoch"
    _scd_detect_android
    _scd_detect_overlays
    _scd_detect_soc
    _scd_detect_wifi
    _scd_detect_kernel
    _scd_detect_root
    _scd_detect_tc
    _scd_detect_pagesize
    _scd_detect_mtu "${1:-}"
    "$SCGKEG_CHMOD" 0600 "$_scd_out" 2>/dev/null || true
    "$SCGKEG_MV" -f "$_scd_out" "$SCGKEG_ENVIRONMENT_FILE" 2>/dev/null || {
        "$SCGKEG_RM" -f "$_scd_out" 2>/dev/null
        return 1
    }
    scgkeg_log "runtime environment recorded in $SCGKEG_ENVIRONMENT_FILE"
    return 0
}

scgkeg_show_environment() {
    if [ ! -f "$SCGKEG_ENVIRONMENT_FILE" ]; then
        scgkeg_discover_environment "${1:-}" || return 1
    fi
    "$SCGKEG_CAT" "$SCGKEG_ENVIRONMENT_FILE" 2>/dev/null
}

# CLI only when executed, not when sourced (sourcing sets $0 to the caller).
case "$0" in
    *discovery.sh)
        case "${1:-detect}" in
            detect|refresh) scgkeg_discover_environment "${2:-}" ;;
            show) scgkeg_show_environment "${2:-}" ;;
            *) printf 'Usage: %s {detect [IFACE]|refresh [IFACE]|show}\n' "$0" >&2; exit 2 ;;
        esac
        ;;
esac

return 0 2>/dev/null || exit 0
