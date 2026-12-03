#!/bin/sh
# Dependencies: a missing system tool falls back to KernelSU's BusyBox applet.
set -u
. "$(dirname "$0")/lib.sh"

# A fake BusyBox that lists one applet and runs it.
BB="$TMP/fakebusybox"
cat > "$BB" <<'SH'
#!/bin/sh
if [ "${1:-}" = "--list" ]; then printf 'zzdeptool\nawk\n'; exit 0; fi
tool=$1; shift
printf 'bb:%s:%s\n' "$tool" "$*"
SH
chmod 0755 "$BB"

out=$(env KSU_BUSYBOX="$BB" SCGKEG_RUN_DIR="$TMP/run2" SCGKEG_STATE_DIR="$TMP/st2" \
    "$TEST_SH" -c ". '$PROJECT_ROOT/scripts/common.sh'; find_cmd zzdeptool /nonexistent/zzdeptool" 2>&1)
assert_contains "$out" "/shim/zzdeptool" "a tool missing from the system resolves to a BusyBox shim path"
shim=$(printf '%s\n' "$out" | tail -1)
[ -x "$shim" ] && pass "the shim is an executable file" || fail "the shim is not executable: $shim"
assert_eq "$("$shim" a b)" "bb:zzdeptool:a b" "the shim runs the BusyBox applet with the arguments"

out=$(env KSU_BUSYBOX="$TMP/nope" SCGKEG_RUN_DIR="$TMP/run3" \
    "$TEST_SH" -c ". '$PROJECT_ROOT/scripts/common.sh'; find_cmd zzmissing /nonexistent/zzmissing" 2>&1 | tail -1)
assert_eq "$out" "/nonexistent/zzmissing" "with no system tool and no BusyBox the old fallback path is returned"

doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "dep-awk" "the doctor lists the awk dependency"
assert_contains "$doc" "dep-iw" "the doctor lists the optional iw dependency"

finish
