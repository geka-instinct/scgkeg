#!/bin/sh
# Doctor file-mode checks (V2-I) + boot permission repair.
#
# The doctor runs against a staged fake installed module root: the real
# checkout has 644 everywhere (git stores 644; build.sh sets 0755 at package
# time), so lib.sh disables the mode checks for the checkout and this test
# re-enables them for the staged root. The boot repair runs against the same
# staged root with SCGKEG_STATE_DIR pointed at staged state.
set -u
. "$(dirname "$0")/lib.sh"
write_fixtures

# --- scgkeg_file_mode --------------------------------------------------------
mode_probe="$TMP/probe.sh"
printf '#!/bin/sh\n' > "$mode_probe"
chmod 0755 "$mode_probe"
out=$("$TEST_SH" -c ". '$PROJECT_ROOT/scripts/common.sh'; scgkeg_file_mode '$mode_probe'" 2>&1)
assert_eq "$out" "755" "scgkeg_file_mode reads 0755"
chmod 0644 "$mode_probe"
out=$("$TEST_SH" -c ". '$PROJECT_ROOT/scripts/common.sh'; scgkeg_file_mode '$mode_probe'" 2>&1)
assert_eq "$out" "644" "scgkeg_file_mode reads 0644"
mkdir -p "$TMP/probedir"
chmod 0700 "$TMP/probedir"
out=$("$TEST_SH" -c ". '$PROJECT_ROOT/scripts/common.sh'; scgkeg_file_mode '$TMP/probedir'" 2>&1)
assert_eq "$out" "700" "scgkeg_file_mode reads a directory mode"
out=$("$TEST_SH" -c ". '$PROJECT_ROOT/scripts/common.sh'; scgkeg_file_mode '$TMP/no-such-file' 2>/dev/null; echo rc=\$?" 2>&1)
assert_eq "$out" "rc=1" "scgkeg_file_mode fails on a missing file"
# stat unusable: the `ls -ld` fallback must give the same answer.
out=$(SCGKEG_STAT=/nonexistent/stat "$TEST_SH" -c ". '$PROJECT_ROOT/scripts/common.sh'; scgkeg_file_mode '$mode_probe'" 2>&1)
assert_eq "$out" "644" "scgkeg_file_mode falls back to ls when stat is unusable"
out=$(SCGKEG_STAT=/nonexistent/stat SCGKEG_LS=/nonexistent/ls "$TEST_SH" -c ". '$PROJECT_ROOT/scripts/common.sh'; scgkeg_file_mode '$mode_probe' 2>/dev/null; echo rc=\$?" 2>&1)
assert_eq "$out" "rc=1" "scgkeg_file_mode fails when neither stat nor ls works"

# --- staged installed module root -------------------------------------------
STAGE="$TMP/modroot"
MST="$TMP/modstate"
mkdir -p "$STAGE/scripts" "$STAGE/bin" "$STAGE/tests/mocks"
cp "$PROJECT_ROOT"/post-fs-data.sh "$PROJECT_ROOT"/service.sh "$PROJECT_ROOT"/uninstall.sh \
    "$PROJECT_ROOT"/action.sh "$PROJECT_ROOT"/build.sh "$PROJECT_ROOT"/module.prop "$STAGE"/
cp "$PROJECT_ROOT"/scripts/*.sh "$STAGE/scripts"/
cp "$PROJECT_ROOT"/tests/mocks/* "$STAGE/tests/mocks"/ 2>/dev/null || true
mkdir -p "$STAGE/webroot-portal/cgi-bin"
cp "$PROJECT_ROOT"/webroot-portal/index.html "$STAGE/webroot-portal"/
cp "$PROJECT_ROOT"/webroot-portal/cgi-bin/* "$STAGE/webroot-portal/cgi-bin"/
chmod 0755 "$STAGE"/*.sh "$STAGE"/scripts/*.sh "$STAGE"/tests/mocks/* \
    "$STAGE"/webroot-portal/cgi-bin/*
mkdir -p "$MST/config" "$MST/data" "$MST/run" "$MST/log" "$MST/backup"
chmod 0700 "$MST" "$MST/config" "$MST/data" "$MST/run" "$MST/log" "$MST/backup"
printf '1\n' > "$MST/config/schema.version"
printf 'LIMIT_KPS=512\nINTERFACE=wlan1\n' > "$MST/data/global.conf"
: > "$MST/data/devices.conf"
: > "$MST/data/qos.devices"
chmod 0600 "$MST/config/schema.version" "$MST/data/global.conf" \
    "$MST/data/devices.conf" "$MST/data/qos.devices"

# tc fixtures for the doctor ingress probe (same shape as test_deps.sh).
mkdir -p "$TC_STATE"
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan1"
rm -f "$TC_STATE/ingressfilters.wlan1" "$TC_STATE/calls"

staged_doctor() {
    SCGKEG_DOCTOR_CHECK_MODES=1 SCGKEG_STATE_DIR="$MST" SCGKEG_CONFIG_DIR="$MST/config" \
        SCGKEG_DATA_DIR="$MST/data" SCGKEG_RUN_DIR="$MST/run" SCGKEG_LOG_DIR="$MST/log" \
        SCGKEG_LOG_FILE="$MST/log/service.log" \
        "$TEST_SH" "$STAGE/scripts/doctor.sh" 2>&1
}

staged_boot() {
    SCGKEG_STATE_DIR="$MST" "$TEST_SH" "$STAGE/post-fs-data.sh" 2>&1
}

staged_boot_ok() {
    staged_boot >/dev/null 2>&1
    assert_eq "$?" "0" "boot repair exits 0"
}

# A clean installed root passes, and the doctor names the counts.
doc=$(staged_doctor 2>&1); rc=$?
assert_eq "$rc" "0" "doctor passes on a clean installed root"
# The count is derived from the staged tree with the same file sets the
# boot repair walks (root scripts + bin/tc, scripts/*.sh, tests/mocks/*,
# webroot-portal/cgi-bin/*), so a new script or CGI cannot silently fall
# out of the doctor's list the way portal.sh and cgi-bin/register did.
expected_doctor_exec=0
for f in "$STAGE/post-fs-data.sh" "$STAGE/service.sh" "$STAGE/uninstall.sh" \
    "$STAGE/action.sh" "$STAGE/build.sh" "$STAGE/bin/tc"; do
    [ -f "$f" ] && expected_doctor_exec=$((expected_doctor_exec + 1))
done
for f in "$STAGE"/scripts/*.sh "$STAGE"/tests/mocks/* \
    "$STAGE"/webroot-portal/cgi-bin/*; do
    [ -f "$f" ] && expected_doctor_exec=$((expected_doctor_exec + 1))
done
assert_contains "$doc" "OK   file-modes: $expected_doctor_exec executable(s) at 0755" "doctor counts the executables it checked"
assert_contains "$doc" "OK   state-modes: 11 state path(s) at 0700/0600" "doctor counts the state paths it checked"

# Unreadable modes fail closed: when neither stat nor ls works the doctor
# cannot see the executable bits, and an unchecked mode is a failure, not
# a warning that lets the run pass.
doc=$(SCGKEG_STAT=/nonexistent/stat SCGKEG_LS=/nonexistent/ls staged_doctor 2>&1); rc=$?
assert_eq "$rc" "1" "doctor fails when file modes cannot be read"
assert_contains "$doc" "FAIL file-modes: scripts/doctor.sh: mode could not be read, expected 0755" "doctor names an unreadable file mode as a failure"
assert_not_contains "$doc" "OK   file-modes:" "no clean bill of health when modes are unreadable"
assert_not_contains "$doc" "executable bits not checked" "unreadable modes are not downgraded to a warning"
assert_contains "$doc" "FAIL state-modes: directory $MST/config: mode could not be read, expected 0700" "doctor names an unreadable state mode as a failure"
doc=$(staged_doctor 2>&1); rc=$?
assert_eq "$rc" "0" "doctor passes again once modes are readable"

# A file that is not shipped (build.sh) is skipped when absent, not failed.
rm -f "$STAGE/build.sh"
doc=$(staged_doctor 2>&1); rc=$?
assert_eq "$rc" "0" "doctor passes when an unshipped file is absent"
assert_not_contains "$doc" "FAIL file-modes" "no mode failure for an absent file"
cp "$PROJECT_ROOT/build.sh" "$STAGE/build.sh"
chmod 0755 "$STAGE/build.sh"

# The original bug: diag_export.sh at 644. The doctor must fail, naming the
# file and both modes — presence alone used to pass on exactly this state.
chmod 0644 "$STAGE/scripts/diag_export.sh"
doc=$(staged_doctor 2>&1); rc=$?
assert_eq "$rc" "1" "doctor fails when diag_export.sh loses its exec bit"
assert_contains "$doc" "FAIL file-modes: scripts/diag_export.sh is 644, expected 0755" "doctor names the file and both modes"
assert_not_contains "$doc" "OK   file-modes:" "no clean bill of health while a mode is wrong"

# The boot repair puts it right again.
staged_boot_ok
assert_eq "$(stat -c %a "$STAGE/scripts/diag_export.sh")" "755" "boot repair restores 0755 on diag_export.sh"
# The count is derived from the staged tree with the same file lists the boot
# repair walks, so adding a script does not turn this into a stale number, and
# a repair that stops counting or chmodding a whole group still fails here.
expected_exec=0
for f in "$STAGE/post-fs-data.sh" "$STAGE/service.sh" "$STAGE/uninstall.sh" \
    "$STAGE/action.sh" "$STAGE/build.sh" "$STAGE/bin/tc"; do
    [ -f "$f" ] && expected_exec=$((expected_exec + 1))
done
for f in "$STAGE"/scripts/*.sh "$STAGE"/tests/mocks/* "$STAGE"/webroot-portal/cgi-bin/*; do
    [ -f "$f" ] && expected_exec=$((expected_exec + 1))
done
assert_contains "$(cat "$MST/log/boot.log" 2>/dev/null)" "permission repair: ensured 0755 on $expected_exec executable(s), 0600 on 4 state file(s)" "boot repair logs what it ensured"
assert_eq "$(stat -c %a "$STAGE/webroot-portal/cgi-bin/register" 2>/dev/null)" "755" "boot repair makes the portal CGI executable"
assert_eq "$(stat -c %a "$STAGE/webroot-portal/cgi-bin/ping" 2>/dev/null)" "755" "boot repair makes the portal CGI self-test executable"
doc=$(staged_doctor 2>&1); rc=$?
assert_eq "$rc" "0" "doctor passes after the boot repair"

# Repeated apply: a second boot repair is a no-op, and the doctor still passes.
staged_boot_ok
assert_eq "$(stat -c %a "$STAGE/scripts/diag_export.sh")" "755" "a second boot repair leaves 0755 alone"
doc=$(staged_doctor 2>&1); rc=$?
assert_eq "$rc" "0" "doctor still passes after a repeated boot repair"
doc2=$(staged_doctor 2>&1); rc2=$?
assert_eq "$rc2" "0" "running the doctor twice changes nothing"
assert_contains "$doc2" "OK   file-modes:" "the second doctor run still reports clean modes"

# A test mock with a stripped bit is the same failure, named the same way.
chmod 0644 "$STAGE/tests/mocks/tc"
doc=$(staged_doctor 2>&1); rc=$?
assert_eq "$rc" "1" "doctor fails when tests/mocks/tc loses its exec bit"
assert_contains "$doc" "FAIL file-modes: tests/mocks/tc is 644, expected 0755" "doctor names the mock and both modes"
chmod 0755 "$STAGE/tests/mocks/tc"

# bin/tc (the V2-J slot): wrong when present, skipped when absent.
cp "$PROJECT_ROOT/tests/mocks/tc" "$STAGE/bin/tc"
chmod 0644 "$STAGE/bin/tc"
doc=$(staged_doctor 2>&1); rc=$?
assert_eq "$rc" "1" "doctor fails when a present bin/tc is not executable"
assert_contains "$doc" "FAIL file-modes: bin/tc is 644, expected 0755" "doctor names bin/tc and both modes"
chmod 0755 "$STAGE/bin/tc"
doc=$(staged_doctor 2>&1); rc=$?
assert_eq "$rc" "0" "doctor passes once bin/tc is executable"
rm -f "$STAGE/bin/tc"
doc=$(staged_doctor 2>&1); rc=$?
assert_eq "$rc" "0" "doctor passes when bin/tc is absent"

# The portal CGI and portal.sh were missing from the doctor's hand-written
# list: a register CGI stripped to 644 (busybox httpd then refuses to run
# it, so registration silently never works) passed the doctor clean. The
# doctor must fail on both, naming the file and both modes.
chmod 0644 "$STAGE/webroot-portal/cgi-bin/register"
doc=$(staged_doctor 2>&1); rc=$?
assert_eq "$rc" "1" "doctor fails when the portal register CGI loses its exec bit"
assert_contains "$doc" "FAIL file-modes: webroot-portal/cgi-bin/register is 644, expected 0755" "doctor names the register CGI and both modes"
chmod 0755 "$STAGE/webroot-portal/cgi-bin/register"
chmod 0644 "$STAGE/scripts/portal.sh"
doc=$(staged_doctor 2>&1); rc=$?
assert_eq "$rc" "1" "doctor fails when portal.sh loses its exec bit"
assert_contains "$doc" "FAIL file-modes: scripts/portal.sh is 644, expected 0755" "doctor names portal.sh and both modes"
chmod 0755 "$STAGE/scripts/portal.sh"
doc=$(staged_doctor 2>&1); rc=$?
assert_eq "$rc" "0" "doctor passes once the portal files are executable again"

# State files: a 644 state file fails, and the boot repair fixes it.
chmod 0644 "$MST/data/global.conf"
doc=$(staged_doctor 2>&1); rc=$?
assert_eq "$rc" "1" "doctor fails when a state file is 644"
assert_contains "$doc" "FAIL state-modes: $MST/data/global.conf is 644, expected 0600" "doctor names the state file and both modes"
staged_boot_ok
assert_eq "$(stat -c %a "$MST/data/global.conf")" "600" "boot repair restores 0600 on a state file"
doc=$(staged_doctor 2>&1); rc=$?
assert_eq "$rc" "0" "doctor passes after the state-file repair"

# State directories: the backup dir is the one the doctor itself does not
# repair first (scgkeg_init_state already forces the other five to 0700),
# so it is the observable directory case.
chmod 0755 "$MST/backup"
doc=$(staged_doctor 2>&1); rc=$?
assert_eq "$rc" "1" "doctor fails when the backup directory is 755"
assert_contains "$doc" "FAIL state-modes: directory $MST/backup is 755, expected 0700" "doctor names the directory and both modes"
staged_boot_ok
assert_eq "$(stat -c %a "$MST/backup")" "700" "boot repair restores 0700 on the backup directory"
doc=$(staged_doctor 2>&1); rc=$?
assert_eq "$rc" "0" "doctor passes after the directory repair"

finish
