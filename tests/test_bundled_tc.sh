#!/bin/sh
# Bundled tc (V2-J): resolver order, TC_LIB_DIR handoff, checksum states,
# doctor reporting and capabilities output.
#
# The binary itself is deferred (see bin/README.md), so every test here
# runs against fixture binaries and checksum records, never a real tc.
# Resolution probes run in subshells against a fixture module root, so
# the repository's own bin/ is never touched.
set -u
. "$(dirname "$0")/lib.sh"

FAKE_ROOT="$TMP/fakeroot"
mkdir -p "$FAKE_ROOT/bin" "$TMP/emptybin"

# A fake tc that reports the TC_LIB_DIR it was run with.
cat > "$TMP/print-tc" <<'SH'
#!/bin/sh
printf 'TC_LIB_DIR=%s\n' "${TC_LIB_DIR:-unset}"
SH
chmod 0755 "$TMP/print-tc"

# Probe defaults. Each test overrides the ones it needs; PATH is kept
# empty of any real tc so a host tc can never leak into a probe.
PROBE_ENV_TC=""
PROBE_SYSTEM_TC=/nonexistent/system-tc
PROBE_BUSYBOX=/nonexistent/busybox
PROBE_PATH="$TMP/emptybin"
PROBE_TC_LIB_DIR=""
PROBE_SHA256SUM=""
PROBE_ROOT="$FAKE_ROOT"

probe_resolve() {
    (
        if [ -n "${PROBE_ENV_TC:-}" ]; then SCGKEG_TC="$PROBE_ENV_TC"; export SCGKEG_TC; else unset SCGKEG_TC; fi
        SCGKEG_ROOT="$PROBE_ROOT"
        SCGKEG_SYSTEM_TC="$PROBE_SYSTEM_TC"
        KSU_BUSYBOX="$PROBE_BUSYBOX"
        PATH="$PROBE_PATH"
        export SCGKEG_ROOT SCGKEG_SYSTEM_TC KSU_BUSYBOX PATH
        . "$PROJECT_ROOT/scripts/common.sh"
        if scgkeg_tc_resolve; then
            printf 'cmd=%s source=%s kind=%s\n' "$SCGKEG_TC_CMD" "$SCGKEG_TC_SOURCE" "$SCGKEG_TC_KIND"
        else
            printf 'FAILED\n'
        fi
    )
}

probe_tc_env() {
    (
        if [ -n "${PROBE_ENV_TC:-}" ]; then SCGKEG_TC="$PROBE_ENV_TC"; export SCGKEG_TC; else unset SCGKEG_TC; fi
        SCGKEG_ROOT="$PROBE_ROOT"
        SCGKEG_SYSTEM_TC="$PROBE_SYSTEM_TC"
        KSU_BUSYBOX="$PROBE_BUSYBOX"
        PATH="$PROBE_PATH"
        if [ -n "${PROBE_TC_LIB_DIR:-}" ]; then TC_LIB_DIR="$PROBE_TC_LIB_DIR"; export TC_LIB_DIR; else unset TC_LIB_DIR; fi
        export SCGKEG_ROOT SCGKEG_SYSTEM_TC KSU_BUSYBOX PATH
        . "$PROJECT_ROOT/scripts/common.sh"
        scgkeg_tc qdisc show
    )
}

probe_bundled_status() {
    (
        SCGKEG_ROOT="$PROBE_ROOT"
        if [ -n "${PROBE_SHA256SUM:-}" ]; then SCGKEG_SHA256SUM="$PROBE_SHA256SUM"; export SCGKEG_SHA256SUM; fi
        export SCGKEG_ROOT
        . "$PROJECT_ROOT/scripts/common.sh"
        scgkeg_bundled_tc_status
    )
}

# --- resolver order -------------------------------------------------------
cp "$TMP/print-tc" "$FAKE_ROOT/bin/tc"
chmod 0755 "$FAKE_ROOT/bin/tc"

# /system/bin/tc wins over the bundled binary.
PROBE_ENV_TC=""; PROBE_SYSTEM_TC="$TMP/print-tc"
out=$(probe_resolve)
assert_eq "$out" "cmd=$TMP/print-tc source=system kind=iproute2" "system tc is preferred over the bundled binary"

# With no system tc, the bundled binary is the fallback.
PROBE_ENV_TC=""; PROBE_SYSTEM_TC=/nonexistent/system-tc
out=$(probe_resolve)
assert_eq "$out" "cmd=$FAKE_ROOT/bin/tc source=bundled kind=iproute2" "bundled tc is the fallback when the system tc is absent"

# An explicit SCGKEG_TC override wins over both.
PROBE_ENV_TC="$BIN/tc"; PROBE_SYSTEM_TC="$TMP/print-tc"
out=$(probe_resolve)
assert_eq "$out" "cmd=$BIN/tc source=env kind=iproute2" "SCGKEG_TC override wins over system and bundled tc"

# Nothing available at all: resolution fails instead of inventing a tc.
rm -f "$FAKE_ROOT/bin/tc"
PROBE_ENV_TC=""; PROBE_SYSTEM_TC=/nonexistent/system-tc; PROBE_BUSYBOX=/nonexistent/busybox; PROBE_PATH="$TMP/emptybin"
out=$(probe_resolve)
assert_eq "$out" "FAILED" "resolution fails when no tc is available anywhere"

# A bundled tc without the exec bit is ignored, not executed.
cp "$TMP/print-tc" "$FAKE_ROOT/bin/tc"
chmod 0644 "$FAKE_ROOT/bin/tc"
out=$(probe_resolve)
assert_eq "$out" "FAILED" "a non-executable bin/tc is ignored"

# --- TC_LIB_DIR handoff ----------------------------------------------------
chmod 0755 "$FAKE_ROOT/bin/tc"
PROBE_ENV_TC=""; PROBE_SYSTEM_TC=/nonexistent/system-tc; PROBE_TC_LIB_DIR=""
out=$(probe_tc_env)
assert_eq "$out" "TC_LIB_DIR=$FAKE_ROOT/bin" "the bundled tc runs with TC_LIB_DIR pointing at bin/"

# An explicitly set TC_LIB_DIR is respected, not overwritten.
PROBE_TC_LIB_DIR=/custom/tc-lib
out=$(probe_tc_env)
assert_eq "$out" "TC_LIB_DIR=/custom/tc-lib" "an explicit TC_LIB_DIR is respected for the bundled tc"

# A non-bundled tc gets no TC_LIB_DIR injection.
PROBE_ENV_TC="$TMP/print-tc"; PROBE_SYSTEM_TC=/nonexistent/system-tc; PROBE_TC_LIB_DIR=""
rm -f "$FAKE_ROOT/bin/tc"
out=$(probe_tc_env)
assert_eq "$out" "TC_LIB_DIR=unset" "no TC_LIB_DIR is injected for a non-bundled tc"

# --- checksum states -------------------------------------------------------
# The fixture binary is a fixed file; its real digest is the record.
cp "$TMP/print-tc" "$FAKE_ROOT/bin/tc"
chmod 0755 "$FAKE_ROOT/bin/tc"
real_hash=$(sha256sum "$FAKE_ROOT/bin/tc" | cut -d' ' -f1)
PROBE_SHA256SUM=""

out=$(probe_bundled_status)
assert_eq "$out" "unverified" "a bundled binary without a checksum record is unverified"

printf '%s  bin/tc\n' "$real_hash" > "$FAKE_ROOT/bin/tc.sha256"
out=$(probe_bundled_status)
assert_eq "$out" "verified $real_hash" "a bundled binary matching its checksum record is verified"

printf '%s  bin/tc\n' "0000000000000000000000000000000000000000000000000000000000000000" > "$FAKE_ROOT/bin/tc.sha256"
out=$(probe_bundled_status)
assert_eq "$out" "mismatch $real_hash 0000000000000000000000000000000000000000000000000000000000000000" "a bundled binary that does not match its record is a mismatch"

printf 'not-a-checksum\n' > "$FAKE_ROOT/bin/tc.sha256"
out=$(probe_bundled_status)
assert_eq "$out" "unverified" "a malformed checksum record is unverified, not verified"

printf '%s  bin/tc\n' "$real_hash" > "$FAKE_ROOT/bin/tc.sha256"
PROBE_SHA256SUM=/nonexistent/sha256sum
out=$(probe_bundled_status)
assert_eq "$out" "unchecked" "a present record cannot be checked without a sha256sum tool"
PROBE_SHA256SUM=""

rm -f "$FAKE_ROOT/bin/tc" "$FAKE_ROOT/bin/tc.sha256"
out=$(probe_bundled_status)
assert_eq "$out" "absent" "a missing bundled binary is absent"

# --- doctor and capabilities ----------------------------------------------
# The shipped state is "absent": the doctor says so and does not fail.
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "bundled-tc" "doctor reports the bundled-tc slot"
assert_contains "$doc" "absent: no binary shipped" "doctor reports the bundled binary absent in the shipped state"
assert_contains "$doc" "source=env" "doctor names the resolved tc source"

out=$(run_script qos_engine.sh capabilities 2>&1)
assert_contains "$out" "tc_source=env" "capabilities prints the resolved tc source"
assert_contains "$out" "tc_bundled=absent" "capabilities prints the bundled tc status"

finish
