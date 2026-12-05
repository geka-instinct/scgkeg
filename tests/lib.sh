#!/bin/sh
# Shared harness for the SCGKEG tests. Runs on any POSIX shell (dash, ash,
# bash) with mocked ip/tc/id so the logic can be tested off-device.

TEST_SH=${TEST_SH:-/bin/sh}
PROJECT_ROOT=$(cd "$(dirname "$0")/.." && pwd)
export PROJECT_ROOT
TMP=$(mktemp -d "${TMPDIR:-/tmp}/scgkeg-test.XXXXXX")
STATE="$TMP/state"
BIN="$TMP/bin"
FIXTURE="$TMP/fixture"
NET="$TMP/net"

mkdir -p "$BIN" "$FIXTURE" "$STATE" "$NET"
for mock in ip tc iw id getprop uname logcat dmesg ksud dumpsys settings ping; do
    [ -f "$PROJECT_ROOT/tests/mocks/$mock" ] || continue
    cp "$PROJECT_ROOT/tests/mocks/$mock" "$BIN/"
    chmod 0755 "$BIN/$mock"
done
# The connectivity test (V2-N4) pings real targets by default; the mock
# answers for every target unless $PING_STATE scripts a verdict.
mkdir -p "$TMP/pingstate"
export PING_STATE="$TMP/pingstate"
export SCGKEG_PING="$BIN/ping"

export IP_FIXTURE="$FIXTURE"
export TC_STATE="$TMP/tcstate"
export SCGKEG_STATE_DIR="$STATE"
export SCGKEG_CONFIG_DIR="$STATE/config"
export SCGKEG_DATA_DIR="$STATE/data"
export SCGKEG_RUN_DIR="$STATE/run"
export SCGKEG_LOG_DIR="$STATE/log"
export SCGKEG_LOG_FILE="$STATE/log/test.log"
export SCGKEG_IP="$BIN/ip"
export SCGKEG_IW="$BIN/iw"
export SCGKEG_TC="$BIN/tc"
export SCGKEG_ID="$BIN/id"
export SCGKEG_SYS_CLASS_NET="$NET"
export SCGKEG_SH="$TEST_SH"
export SCGKEG_GETPROP="$BIN/getprop"
export SCGKEG_UNAME="$BIN/uname"
export SCGKEG_LOGCAT="$BIN/logcat"
export SCGKEG_DMESG="$BIN/dmesg"
export SCGKEG_KSUD="$BIN/ksud"
export SCGKEG_DUMPSYS="$BIN/dumpsys"
export SCGKEG_SETTINGS="$BIN/settings"
export SCGKEG_DIAG_DIR="$TMP/download"
export SCGKEG_DIAG_STAMP="20260101-000000"

# The doctor's file-mode checks (V2-I) expect an installed module: git
# stores every file at 644 and build.sh sets 0755 at package time, so a
# source checkout genuinely has the wrong modes. Skip the mode checks when
# the doctor runs against the checkout; tests/test_file_modes.sh stages a
# fake installed module root and runs the checks there with
# SCGKEG_DOCTOR_CHECK_MODES=1.
export SCGKEG_DOCTOR_CHECK_MODES=0

FAILED=0
PASSED=0

fail() { printf 'FAIL: %s\n' "$*" >&2; FAILED=$((FAILED + 1)); }
pass() { printf 'PASS: %s\n' "$*"; PASSED=$((PASSED + 1)); }
assert_eq() {
    if [ "$1" = "$2" ]; then pass "$3"; else fail "$3 (expected '$2', got '$1')"; fi
}
assert_contains() {
    case "$1" in
        *"$2"*) pass "$3" ;;
        *) fail "$3 (expected to contain '$2', got '$1')" ;;
    esac
}
assert_not_contains() {
    case "$1" in
        *"$2"*) fail "$3 (should not contain '$2')" ;;
        *) pass "$3" ;;
    esac
}

cleanup() { rm -rf "$TMP" 2>/dev/null || true; }
trap cleanup EXIT INT TERM

finish() {
    printf '\n%s passed, %s failed\n' "$PASSED" "$FAILED"
    [ "$FAILED" -eq 0 ] || exit 1
    exit 0
}

run_script() {
    script="$1"
    shift
    "$TEST_SH" "$PROJECT_ROOT/scripts/$script" "$@"
}

write_fixtures() {
    cat > "$FIXTURE/addrs" <<'EOF'
1: lo    inet 127.0.0.1/8 scope host lo
4: wlan0    inet 192.168.1.24/24 brd 192.168.1.255 scope global wlan0
9: wlan1    inet 192.168.43.1/24 brd 192.168.43.255 scope global wlan1
EOF
    cat > "$FIXTURE/default" <<'EOF'
default via 192.168.1.1 dev wlan0 proto dhcp metric 600
EOF
    cat > "$FIXTURE/links" <<'EOF'
1: lo: <LOOPBACK,UP>
4: wlan0: <BROADCAST,UP>
9: wlan1: <BROADCAST,UP>
EOF
    cat > "$FIXTURE/neigh.wlan1" <<'EOF'
192.168.43.5 dev wlan1 lladdr aa:bb:cc:dd:ee:01 REACHABLE
192.168.43.6 dev wlan1 lladdr aa:bb:cc:dd:ee:02 STALE
192.168.43.7 dev wlan1 FAILED
fe80::aabb:ccff:fedd:ee01 dev wlan1 lladdr aa:bb:cc:dd:ee:01 STALE
EOF
}
