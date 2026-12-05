#!/bin/sh
# Tool resolution (C-C3, audit §13 / signal S-30): every external command
# the module calls goes through find_cmd, so a device missing one tool
# degrades instead of misbehaving silently.
set -u
. "$(dirname "$0")/lib.sh"
write_fixtures

# --- every newly resolved tool resolves to a usable command ---------------
resolved=$(env SCGKEG_ROOT="$PROJECT_ROOT" "$TEST_SH" -c \
    ". '$PROJECT_ROOT/scripts/common.sh'; printf '%s\n' \"\$SCGKEG_TR\" \"\$SCGKEG_HEAD\" \"\$SCGKEG_LS\" \"\$SCGKEG_CP\" \"\$SCGKEG_UNAME\" \"\$SCGKEG_GETPROP\" \"\$SCGKEG_DMESG\" \"\$SCGKEG_LOGCAT\" \"\$SCGKEG_SETTINGS\"" 2>&1)
i=1
for name in tr head ls cp uname getprop dmesg logcat settings; do
    cmd=$(printf '%s\n' "$resolved" | sed -n "${i}p")
    if [ -n "$cmd" ] && { [ -x "$cmd" ] || command -v "$cmd" >/dev/null 2>&1; }; then
        pass "$name resolves to a usable command ($cmd)"
    else
        fail "$name did not resolve to a usable command (got '$cmd')"
    fi
    i=$((i + 1))
done

# --- find_cmd probes /system/xbin and /vendor/bin before giving up -------
mkdir -p "$TMP/extra-xbin" "$TMP/extra-vendor"
cat > "$TMP/extra-xbin/zzxbin" <<'SH'
#!/bin/sh
echo "xbin-tool"
SH
cat > "$TMP/extra-vendor/zzvendor" <<'SH'
#!/bin/sh
echo "vendor-tool"
SH
chmod 0755 "$TMP/extra-xbin/zzxbin" "$TMP/extra-vendor/zzvendor"

out=$(env SCGKEG_ROOT="$PROJECT_ROOT" SCGKEG_TOOL_EXTRA_DIRS="$TMP/extra-xbin $TMP/extra-vendor" \
    SCGKEG_RUN_DIR="$TMP/run-x" "$TEST_SH" -c \
    ". '$PROJECT_ROOT/scripts/common.sh'; find_cmd zzxbin /nonexistent/zzxbin" 2>&1 | tail -1)
assert_eq "$out" "$TMP/extra-xbin/zzxbin" "a tool in an extra directory resolves there"

out=$(env SCGKEG_ROOT="$PROJECT_ROOT" SCGKEG_TOOL_EXTRA_DIRS="$TMP/extra-xbin $TMP/extra-vendor" \
    SCGKEG_RUN_DIR="$TMP/run-x" "$TEST_SH" -c \
    ". '$PROJECT_ROOT/scripts/common.sh'; find_cmd zzvendor /nonexistent/zzvendor" 2>&1 | tail -1)
assert_eq "$out" "$TMP/extra-vendor/zzvendor" "a tool only in the second extra directory resolves there"

cp "$TMP/extra-xbin/zzxbin" "$TMP/extra-vendor/zzxbin"
out=$(env SCGKEG_ROOT="$PROJECT_ROOT" SCGKEG_TOOL_EXTRA_DIRS="$TMP/extra-xbin $TMP/extra-vendor" \
    SCGKEG_RUN_DIR="$TMP/run-x" "$TEST_SH" -c \
    ". '$PROJECT_ROOT/scripts/common.sh'; find_cmd zzxbin /nonexistent/zzxbin" 2>&1 | tail -1)
assert_eq "$out" "$TMP/extra-xbin/zzxbin" "the first extra directory wins"

cp "$TMP/extra-xbin/zzxbin" "$BIN/zzxbin"
chmod 0755 "$BIN/zzxbin"
out=$(env PATH="$BIN:$PATH" SCGKEG_ROOT="$PROJECT_ROOT" \
    SCGKEG_TOOL_EXTRA_DIRS="$TMP/extra-xbin $TMP/extra-vendor" \
    SCGKEG_RUN_DIR="$TMP/run-x" "$TEST_SH" -c \
    ". '$PROJECT_ROOT/scripts/common.sh'; find_cmd zzxbin /nonexistent/zzxbin" 2>&1 | tail -1)
assert_eq "$out" "$BIN/zzxbin" "a tool on PATH wins over the extra directories"

# --- a bundled bin/tc is validated before it is resolved ------------------
TCFIX="$TMP/tcroot"
mkdir -p "$TCFIX/bin"
printf 'id=scgkeg\nversion=v1.3.5\nversionCode=135\n' > "$TCFIX/module.prop"
cat > "$TCFIX/bin/tc" <<'SH'
#!/bin/sh
if [ "${1:-}" = "-V" ]; then printf 'iproute2-test\n'; exit 0; fi
printf 'fake tc: %s\n' "$*" >&2
exit 0
SH
chmod 0755 "$TCFIX/bin/tc"
out=$(env -u SCGKEG_TC SCGKEG_ROOT="$TCFIX" "$TEST_SH" -c \
    ". '$PROJECT_ROOT/scripts/common.sh'; scgkeg_tc_resolve; printf '%s\n' \"\$SCGKEG_TC_CMD\"" 2>&1 | tail -1)
assert_eq "$out" "$TCFIX/bin/tc" "a bundled tc that runs is resolved"

# A wrong-architecture binary fails to execute (exit 126 here): it must
# fall through to the next candidate instead of being "resolved" and then
# failing every call with "cannot execute binary file" (audit 7.11).
cat > "$TCFIX/bin/tc" <<'SH'
#!/bin/sh
exit 126
SH
chmod 0755 "$TCFIX/bin/tc"
out=$(env -u SCGKEG_TC SCGKEG_ROOT="$TCFIX" "$TEST_SH" -c \
    ". '$PROJECT_ROOT/scripts/common.sh'; scgkeg_tc_resolve || true; printf '%s\n' \"\$SCGKEG_TC_CMD\"" 2>&1 | tail -1)
case "$out" in
    "$TCFIX/bin/tc") fail "a bundled tc that cannot run was still resolved" ;;
    *) pass "a bundled tc that cannot run falls through to the next candidate (got '${out:-<none>}')" ;;
esac

# --- doctor's dep list is the real inventory, not a hardcoded subset ------
inv=$(env SCGKEG_ROOT="$PROJECT_ROOT" "$TEST_SH" -c \
    ". '$PROJECT_ROOT/scripts/common.sh'; printf '%s' \"\$SCGKEG_DEP_INVENTORY\"" 2>&1)
# Every inventory name has a case mapping (the eval replacement).
for dep in $inv; do
    cmd=$(env SCGKEG_ROOT="$PROJECT_ROOT" "$TEST_SH" -c \
        ". '$PROJECT_ROOT/scripts/common.sh'; scgkeg_dep_cmd '$dep'" 2>&1)
    [ -n "$cmd" ] && pass "scgkeg_dep_cmd maps $dep" || fail "scgkeg_dep_cmd has no mapping for $dep"
done
# An unknown name maps to nothing.
cmd=$(env SCGKEG_ROOT="$PROJECT_ROOT" "$TEST_SH" -c \
    ". '$PROJECT_ROOT/scripts/common.sh'; scgkeg_dep_cmd nosuchtool; printf 'rc=%s\n' \"\$?\"" 2>&1)
assert_contains "$cmd" "rc=1" "scgkeg_dep_cmd rejects an unknown tool"

mkdir -p "$TC_STATE"
printf 'qdisc clsact ffff: parent ffff:fff1\n' > "$TC_STATE/ingress.wlan1"
doc=$(run_script doctor.sh 2>&1 || true)
for dep in $inv; do
    assert_contains "$doc" "dep-$dep" "doctor checks dep-$dep from the inventory"
done
# And nothing outside the inventory (+ ip/iw, checked separately) is listed.
dep_names=$(printf '%s\n' "$doc" | sed -n 's/^\(OK   \|WARN \|FAIL \)dep-\([a-z]*\):.*/\2/p')
for name in $dep_names; do
    case " $inv ip iw " in
        *" $name "*) ;;
        *) fail "doctor checks dep-$name, which is not in the inventory" ;;
    esac
done
pass "every dep line doctor prints is in the inventory (or ip/iw)"

# The eval that read the resolved variables is gone (audit 13.9).
if grep -v '^[[:space:]]*#' "$PROJECT_ROOT/scripts/doctor.sh" | grep -qE '(^|[;&|][[:space:]]*)eval[[:space:]]'; then
    fail "doctor.sh still uses eval"
else
    pass "doctor.sh no longer uses eval"
fi

# --- logging survives a missing tr (audit 13.2) ---------------------------
env SCGKEG_ROOT="$PROJECT_ROOT" SCGKEG_TR=/nonexistent/tr SCGKEG_LOG_FILE="$TMP/notr.log" \
    "$TEST_SH" -c ". '$PROJECT_ROOT/scripts/common.sh'; scgkeg_log 'first line'; scgkeg_log 'second line'" 2>&1
rc=$?
assert_eq "$rc" "0" "logging does not fail when tr is missing"
logbody=$(cat "$TMP/notr.log" 2>/dev/null)
assert_contains "$logbody" "first line" "first log line written with tr missing"
assert_contains "$logbody" "second line" "second log line written with tr missing"

# --- lifecycle scripts: no bare date, explicit no-date marker -------------
# The three scripts run before common.sh is available, so they resolve
# `date` themselves. The resolver + boot_stamp snippet must be identical
# in all three, and no bare `date`/`getprop` call may remain.
s1=$(sed -n '/^# Resolve `date` the way common.sh does/,/^}$/p' "$PROJECT_ROOT/service.sh")
s2=$(sed -n '/^# Resolve `date` the way common.sh does/,/^}$/p' "$PROJECT_ROOT/post-fs-data.sh")
s3=$(sed -n '/^# Resolve `date` the way common.sh does/,/^}$/p' "$PROJECT_ROOT/uninstall.sh")
[ -n "$s1" ] && [ "$s1" = "$s2" ] && [ "$s2" = "$s3" ] \
    && pass "the date resolver is identical in all three lifecycle scripts" \
    || fail "the date resolver differs (or is missing) in a lifecycle script"
for f in service.sh post-fs-data.sh uninstall.sh; do
    grep -q 'boot_stamp' "$PROJECT_ROOT/$f" \
        && pass "$f timestamps come from boot_stamp" \
        || fail "$f does not use boot_stamp"
    grep -q 'no-date' "$PROJECT_ROOT/$f" \
        && pass "$f marks a missing date explicitly" \
        || fail "$f has no explicit no-date marker"
done

# The shipped snippet, run with a fake date on PATH, stamps with it; with
# no date anywhere it stamps "no-date" instead of an empty string.
mkdir -p "$TMP/fakebin"
cat > "$TMP/fakebin/date" <<'SH'
#!/bin/sh
printf 'FAKE-DATE\n'
SH
chmod 0755 "$TMP/fakebin/date"
stamp=$(env PATH="$TMP/fakebin:/usr/bin:/bin" KSU_BUSYBOX=/nonexistent "$TEST_SH" -c "$s2; boot_stamp" 2>&1)
assert_eq "$stamp" "FAKE-DATE" "the lifecycle date resolver uses the date on PATH"
stamp=$(env PATH="/nonexistent" KSU_BUSYBOX=/nonexistent "$TEST_SH" -c "$s2; boot_stamp" 2>&1)
assert_eq "$stamp" "no-date" "a missing date stamps no-date instead of an empty string"

# --- no bare tool calls remain in the module scripts -----------------------
bare=0
for f in "$PROJECT_ROOT"/scripts/*.sh; do
    if grep -v '^[[:space:]]*#' "$f" | grep -qE '(\|\s*|\$\()\s*(tr|head|ls|cp|uname|getprop|date)\b'; then
        fail "bare tool use in a pipe or command substitution in ${f#$PROJECT_ROOT/}"
        bare=1
    fi
    if grep -v '^[[:space:]]*#' "$f" | grep -qE '(^|[;&][[:space:]]*)(cp|ls|rm|tr|head|uname|getprop|date)[[:space:]]'; then
        fail "bare tool at statement position in ${f#$PROJECT_ROOT/}"
        bare=1
    fi
done
for f in "$PROJECT_ROOT"/service.sh "$PROJECT_ROOT"/post-fs-data.sh "$PROJECT_ROOT"/uninstall.sh; do
    if grep -v '^[[:space:]]*#' "$f" | grep -qE '(\|\s*|\$\()\s*(date|getprop)\b'; then
        fail "bare date/getprop in ${f#$PROJECT_ROOT/}"
        bare=1
    fi
done
[ "$bare" -eq 0 ] && pass "no bare tr/head/ls/cp/uname/getprop/date in the module scripts"

finish
