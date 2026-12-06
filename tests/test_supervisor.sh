#!/bin/sh
# SCGKEG — supervisor lifecycle tests (audit 3.6 + 3.7, trap defects T1/T2)
#
# The supervisor (service.sh) owns a mkdir lock, a PID file and a heartbeat
# file; uninstall.sh must TERM it and verify it is dead before removing the
# state dir. These tests stage a module root with stub workers that exit at
# once, so every cycle is fast, and drive the real service.sh, uninstall.sh,
# doctor.sh and qos_engine.sh against throwaway state dirs.
#
# (a) PID + heartbeat written, lock held, fast stop via STOP_FILE.
# (b) Stale-PID recovery: a dead PID in the pid file plus a stale lock.
# (c) T2 regression: a second instance exits 0 and leaves the first alone.
# (d) T1 regression: TERM stops the supervisor (exit 143), lock released.
# (e) Uninstall kills a supervisor with interval=3600 and removes state.
# (f) Probe child: TERM on the supervisor kills the probe it started.
# (g) Doctor check_service matrix with a fake clock.
# (h) Mock-kill uninstall: a kill that always lies exits 1, state kept.
# (i) qos_engine.sh status shows the Supervisor line.

set -u
. "$(dirname "$0")/lib.sh"

# The supervisor checks root with the id mock and boot with the getprop
# mock, so both mocks must win over the host tools. run_sh and the
# exec-form probe launch use SCGKEG_SH, which must be a host shell.
export PATH="$BIN:$PATH"
export SCGKEG_SH=sh
WAIT_RC=""

# --- staged module root -----------------------------------------------
STAGE="$TMP/modroot"
mkdir -p "$STAGE/scripts"
cp "$PROJECT_ROOT/service.sh" "$PROJECT_ROOT/uninstall.sh" "$STAGE/"
cp "$PROJECT_ROOT"/scripts/*.sh "$STAGE/scripts/"
printf 'sys.boot_completed=1\n' > "$FIXTURE/getprop"

# Stub workers: exit at once. The hotspot stub must exit 0 or no other
# worker runs.
for _worker in hotspot device_manager timers qos_engine offload analytics quotas; do
  cat > "$STAGE/scripts/$_worker.sh" <<'EOF'
#!/bin/sh
exit 0
EOF
  chmod 0755 "$STAGE/scripts/$_worker.sh"
done

# Stub datapath probe: records its PID, then either exits at once or, when
# SCGKEG_TEST_PROBE_SLEEP=1, sleeps in 1 s slices (so a trapped TERM is
# noticed promptly) and leaves a marker when it is killed.
cat > "$STAGE/scripts/datapath_probe.sh" <<'EOF'
#!/bin/sh
printf '%s\n' "$$" > "$SCGKEG_STATE_DIR/probe.pid"
if [ "$SCGKEG_TEST_PROBE_SLEEP" = "1" ]; then
  trap 'printf "killed\n" > "$SCGKEG_STATE_DIR/probe.killed"; exit 0' TERM
  _slept=0
  while [ "$_slept" -lt 120 ]; do sleep 1; _slept=$((_slept + 1)); done
fi
exit 0
EOF
chmod 0755 "$STAGE/scripts/datapath_probe.sh"

# wait_for_path PATH SECONDS: true once PATH exists.
wait_for_path() {
  _waited=0
  while [ ! -e "$1" ] && [ "$_waited" -lt "$2" ]; do
    sleep 1
    _waited=$((_waited + 1))
  done
  [ -e "$1" ]
}

# wait_exit PID SECONDS: true once PID is gone; WAIT_RC holds its status.
wait_exit() {
  _waited=0
  while kill -0 "$1" 2>/dev/null && [ "$_waited" -lt "$2" ]; do
    sleep 1
    _waited=$((_waited + 1))
  done
  if kill -0 "$1" 2>/dev/null; then
    return 1
  fi
  wait "$1" 2>/dev/null
  WAIT_RC=$?
  return 0
}

# start_supervisor STATE_DIR: start service.sh against STATE_DIR with
# interval=10; the PID lands in SUP_PID.
start_supervisor() {
  mkdir -p "$1/config" "$1/run" "$1/log" "$1/data"
  printf 'interval=10\n' > "$1/config/settings.conf"
  SCGKEG_STATE_DIR="$1" "$TEST_SH" "$STAGE/service.sh" >>"$TMP/sup.log" 2>&1 &
  SUP_PID=$!
}

# (a) PID + heartbeat written, lock held, fast stop via STOP_FILE.
S1="$TMP/s1"
start_supervisor "$S1"
sup1="$SUP_PID"
if wait_for_path "$S1/run/service.pid" 5; then
  pass "supervisor writes a pid file"
else
  fail "supervisor writes a pid file"
fi
assert_eq "$(cat "$S1/run/service.pid" 2>/dev/null || true)" "$sup1" "pid file names the supervisor"
if [ -f "$S1/run/service.heartbeat" ]; then
  pass "supervisor writes a heartbeat file"
else
  fail "supervisor writes a heartbeat file"
fi
_hb=$(cat "$S1/run/service.heartbeat" 2>/dev/null || true)
case "$_hb" in
  ''|*[!0-9]*) fail "heartbeat is a numeric epoch" ;;
  *)
    pass "heartbeat is a numeric epoch"
    _hb_now=$(date +%s)
    _hb_age=$((_hb_now - _hb))
    if [ "$_hb_age" -ge 0 ] && [ "$_hb_age" -lt 10 ]; then
      pass "heartbeat is fresh"
    else
      fail "heartbeat is fresh (age ${_hb_age}s)"
    fi
    ;;
esac
if [ -d "$S1/run/service.lock" ]; then
  pass "supervisor holds the lock"
else
  fail "supervisor holds the lock"
fi
: > "$S1/run/stop"
if wait_exit "$sup1" 8; then
  pass "supervisor stops via STOP_FILE within 8 s"
else
  fail "supervisor stops via STOP_FILE within 8 s"
fi
assert_eq "$WAIT_RC" "0" "supervisor exits 0 on STOP_FILE"
if [ ! -d "$S1/run/service.lock" ]; then
  pass "lock is gone after stop"
else
  fail "lock is gone after stop"
fi
if [ ! -f "$S1/run/service.pid" ]; then
  pass "pid file is gone after stop"
else
  fail "pid file is gone after stop"
fi
if [ ! -f "$S1/run/service.heartbeat" ]; then
  pass "heartbeat file is gone after stop"
else
  fail "heartbeat file is gone after stop"
fi

# (b) Stale-PID recovery: a dead PID in the pid file plus a stale lock.
S2="$TMP/s2"
mkdir -p "$S2/config" "$S2/run" "$S2/log" "$S2/data"
printf 'interval=10\n' > "$S2/config/settings.conf"
sh -c 'exit 0' &
_dead=$!
wait "$_dead" 2>/dev/null || true
mkdir "$S2/run/service.lock"
printf '%s\n' "$_dead" > "$S2/run/service.pid"
printf '1\n' > "$S2/run/service.heartbeat"
start_supervisor "$S2"
sup2="$SUP_PID"
_waited=0
  while [ "$(cat "$S2/run/service.pid" 2>/dev/null || true)" != "$sup2" ] && [ "$_waited" -lt 5 ]; do
    sleep 1
      _waited=$((_waited + 1))
      done
      if [ "$(cat "$S2/run/service.pid" 2>/dev/null || true)" = "$sup2" ]; then
        pass "supervisor recovers a stale lock"
else
  fail "supervisor recovers a stale lock"
fi
assert_eq "$(cat "$S2/run/service.pid" 2>/dev/null || true)" "$sup2" "pid file is updated after stale recovery"
if grep -q "removing stale service lock (pid $_dead)" "$S2/log/service.log" 2>/dev/null; then
  pass "stale recovery is logged"
else
  fail "stale recovery is logged"
fi
if [ -d "$S2/run/service.lock" ]; then
  pass "supervisor holds the lock after recovery"
else
  fail "supervisor holds the lock after recovery"
fi
: > "$S2/run/stop"
if wait_exit "$sup2" 8; then
  pass "recovered supervisor stops via STOP_FILE"
else
  fail "recovered supervisor stops via STOP_FILE"
fi
assert_eq "$WAIT_RC" "0" "recovered supervisor exits 0"

# (c) T2 regression: a second instance exits 0 and leaves the first alone.
S3="$TMP/s3"
start_supervisor "$S3"
sup3="$SUP_PID"
wait_for_path "$S3/run/service.pid" 5 || true
SCGKEG_STATE_DIR="$S3" "$TEST_SH" "$STAGE/service.sh" >>"$TMP/sup3b.log" 2>&1 &
sup3b=$!
if wait_exit "$sup3b" 5; then
  pass "second instance exits"
else
  fail "second instance exits"
fi
assert_eq "$WAIT_RC" "0" "second instance exits 0"
if grep -q "another service supervisor is already running (pid $sup3)" "$S3/log/service.log" 2>/dev/null; then
  pass "second instance reports the running supervisor"
else
  fail "second instance reports the running supervisor"
fi
if [ -d "$S3/run/service.lock" ]; then
  pass "first supervisor keeps its lock"
else
  fail "first supervisor keeps its lock"
fi
if kill -0 "$sup3" 2>/dev/null; then
  pass "first supervisor is still alive"
else
  fail "first supervisor is still alive"
fi
assert_eq "$(cat "$S3/run/service.pid" 2>/dev/null || true)" "$sup3" "pid file still names the first supervisor"
kill "$sup3b" 2>/dev/null || true
: > "$S3/run/stop"
wait_exit "$sup3" 8 || true

# (d) T1 regression: TERM stops the supervisor (exit 143), lock released.
S4="$TMP/s4"
start_supervisor "$S4"
sup4="$SUP_PID"
wait_for_path "$S4/run/service.pid" 5 || true
kill -TERM "$sup4"
if wait_exit "$sup4" 3; then
  pass "TERM stops the supervisor within 3 s"
else
  fail "TERM stops the supervisor within 3 s"
fi
assert_eq "$WAIT_RC" "143" "TERM exits 143"
if [ ! -d "$S4/run/service.lock" ]; then
  pass "lock is gone after TERM"
else
  fail "lock is gone after TERM"
fi
if [ ! -f "$S4/run/service.pid" ]; then
  pass "pid file is gone after TERM"
else
  fail "pid file is gone after TERM"
fi

# (e) Uninstall kills a supervisor with interval=3600 and removes state.
S5="$TMP/s5"
mkdir -p "$S5/config" "$S5/run" "$S5/log" "$S5/data"
printf 'interval=3600\n' > "$S5/config/settings.conf"
SCGKEG_STATE_DIR="$S5" "$TEST_SH" "$STAGE/service.sh" >>"$TMP/sup5.log" 2>&1 &
sup5=$!
wait_for_path "$S5/run/service.pid" 5 || true
_t0=$(date +%s)
SCGKEG_STATE_DIR="$S5" "$TEST_SH" "$STAGE/uninstall.sh" >>"$TMP/uninstall5.log" 2>&1
_un_rc=$?
_t1=$(date +%s)
assert_eq "$_un_rc" "0" "uninstall exits 0 with interval=3600"
if [ ! -d "$S5" ]; then
  pass "uninstall removes the state dir"
else
  fail "uninstall removes the state dir"
fi
if kill -0 "$sup5" 2>/dev/null; then
  fail "supervisor is dead after uninstall"
else
  pass "supervisor is dead after uninstall"
fi
_elapsed=$((_t1 - _t0))
if [ "$_elapsed" -lt 120 ]; then
  pass "uninstall finishes well under 3600 s"
else
  fail "uninstall finishes well under 3600 s (took ${_elapsed}s)"
fi

# (f) Probe child: TERM on the supervisor kills the probe it started.
S6="$TMP/s6"
export SCGKEG_TEST_PROBE_SLEEP=1
start_supervisor "$S6"
sup6="$SUP_PID"
unset SCGKEG_TEST_PROBE_SLEEP
if wait_for_path "$S6/probe.pid" 10; then
  pass "probe records its pid"
else
  fail "probe records its pid"
fi
_probe_pid=$(cat "$S6/probe.pid" 2>/dev/null || true)
if kill -0 "$_probe_pid" 2>/dev/null; then
  pass "probe is alive before TERM"
else
  fail "probe is alive before TERM"
fi
kill -TERM "$sup6"
if wait_exit "$sup6" 3; then
  pass "supervisor exits on TERM"
else
  fail "supervisor exits on TERM"
fi
if wait_for_path "$S6/probe.killed" 3; then
  pass "probe leaves a killed marker"
else
  fail "probe leaves a killed marker"
fi
if kill -0 "$_probe_pid" 2>/dev/null; then
  fail "probe is dead after supervisor exit"
else
  pass "probe is dead after supervisor exit"
fi

# (g) Doctor check_service matrix with a fake clock (as in test_timebase.sh).
cat > "$BIN/date" <<'EOF'
#!/bin/sh
STATE="${FAKE_DATE_STATE:-/tmp/fake-date-state}"
n=0
[ -f "$STATE" ] && n=$(cat "$STATE" 2>/dev/null || printf '0')
case "$n" in ''|*[!0-9]*) n=0 ;; esac
n=$((n + 1))
printf '%s\n' "$n" > "$STATE" 2>/dev/null || true
epoch=$((1768516200 + n - 1))
case "$*" in
  '-u +%Y-%m-%d %H:%M:%S') printf '%s\n' '2026-01-15 22:30:00' ;;
  '-u +%Y-%m-%d') printf '%s\n' '2026-01-15' ;;
  '+%s') printf '%s\n' "$epoch" ;;
  '+%Y-%m-%d %H:%M:%S') printf '%s\n' '2026-01-16 00:30:00' ;;
  '+%Y-%m-%d') printf '%s\n' '2026-01-16' ;;
  *) printf 'fake-date: unexpected args: %s\n' "$*" >&2; exit 1 ;;
esac
EOF
chmod 0755 "$BIN/date"
export FAKE_DATE_STATE="$TMP/fake-date-state"
export SCGKEG_DATE="$BIN/date"

# staged_doctor STATE_DIR: run the staged doctor.sh against STATE_DIR.
staged_doctor() {
  SCGKEG_STATE_DIR="$1" SCGKEG_CONFIG_DIR="$1/config" SCGKEG_DATA_DIR="$1/data" \
    SCGKEG_RUN_DIR="$1/run" SCGKEG_LOG_DIR="$1/log" \
    SCGKEG_LOG_FILE="$1/log/service.log" \
    "$TEST_SH" "$STAGE/scripts/doctor.sh" 2>&1
}

S7="$TMP/s7"
mkdir -p "$S7/config" "$S7/run" "$S7/log" "$S7/data"
printf 'interval=10\n' > "$S7/config/settings.conf"
mkdir -p "$TMP/fakesvc"
cat > "$TMP/fakesvc/service.sh" <<'EOF'
#!/bin/sh
# Fake supervisor: sleeps so its /proc/<pid>/cmdline names service.sh.
sleep 60
EOF
"$TEST_SH" "$TMP/fakesvc/service.sh" >>"$TMP/fakesvc.log" 2>&1 &
_fakesvc=$!

# Live PID + fresh heartbeat -> OK.
printf '%s\n' "$_fakesvc" > "$S7/run/service.pid"
printf '%s\n' "$("$BIN/date" '+%s')" > "$S7/run/service.heartbeat"
_doctor_out=$(staged_doctor "$S7" || true)
assert_contains "$_doctor_out" "OK   service: running (pid $_fakesvc, heartbeat " "doctor reports a live supervisor as OK"

# Live PID + stale heartbeat -> FAIL.
_now=$("$BIN/date" '+%s')
printf '%s\n' $((_now - 1000)) > "$S7/run/service.heartbeat"
_doctor_out=$(staged_doctor "$S7" || true)
assert_contains "$_doctor_out" "FAIL service: pid $_fakesvc alive but heartbeat stale (" "doctor reports a stale heartbeat as FAIL"

# Live PID + missing heartbeat -> WARN.
rm -f "$S7/run/service.heartbeat"
_doctor_out=$(staged_doctor "$S7" || true)
assert_contains "$_doctor_out" "WARN service: running but no heartbeat yet (pid $_fakesvc)" "doctor reports a missing heartbeat as WARN"

# No pid file + fresh heartbeat -> WARN.
rm -f "$S7/run/service.pid"
printf '%s\n' "$("$BIN/date" '+%s')" > "$S7/run/service.heartbeat"
_doctor_out=$(staged_doctor "$S7" || true)
assert_contains "$_doctor_out" "WARN service: heartbeat is fresh but no pid file; cannot verify which process is the supervisor" "doctor reports a fresh heartbeat without a pid file as WARN"

# No pid file + no lock + no heartbeat -> WARN.
rm -f "$S7/run/service.heartbeat"
rm -rf "$S7/run/service.lock"
_doctor_out=$(staged_doctor "$S7" || true)
assert_contains "$_doctor_out" "WARN service: not running (no pid file, no lock)" "doctor reports a missing supervisor as WARN"
kill "$_fakesvc" 2>/dev/null || true

# (h) Mock-kill uninstall: a kill that always lies exits 1, state kept.
# The supervisor still exits on its own via STOP_FILE, but uninstall.sh
# cannot see that through its lying kill, so it must refuse.
S8="$TMP/s8"
start_supervisor "$S8"
sup8="$SUP_PID"
wait_for_path "$S8/run/service.pid" 5 || true
MOCKKILL="$TMP/mockkill"
mkdir -p "$MOCKKILL"
cat > "$MOCKKILL/kill" <<'EOF'
#!/bin/sh
# Mock kill: always claims the PID is alive and never signals anything.
exit 0
EOF
chmod 0755 "$MOCKKILL/kill"
SCGKEG_STATE_DIR="$S8" SCGKEG_UNINSTALL_DEADLINE_SECS=5 \
  PATH="$MOCKKILL:$PATH" "$TEST_SH" "$STAGE/uninstall.sh" >>"$TMP/uninstall-mock.log" 2>&1
_mock_rc=$?
assert_eq "$_mock_rc" "1" "uninstall with a lying kill exits 1"
if [ -d "$S8" ]; then
  pass "uninstall with a lying kill keeps the state dir"
else
  fail "uninstall with a lying kill keeps the state dir"
fi
if grep -q "refusing to remove state" "$TMP/uninstall-mock.log" "$S8/log/uninstall.log" 2>/dev/null; then
  pass "uninstall with a lying kill logs its refusal"
else
  fail "uninstall with a lying kill logs its refusal"
fi
if kill -0 "$sup8" 2>/dev/null; then
  fail "supervisor is dead after a lying-kill uninstall"
else
  pass "supervisor is dead after a lying-kill uninstall"
fi

# (i) qos_engine.sh status shows the Supervisor line.
S9="$TMP/s9"
mkdir -p "$S9/config" "$S9/run" "$S9/log" "$S9/data"
printf 'interval=10\n' > "$S9/config/settings.conf"
"$TEST_SH" "$TMP/fakesvc/service.sh" >>"$TMP/fakesvc9.log" 2>&1 &
_fakesvc9=$!
printf '%s\n' "$_fakesvc9" > "$S9/run/service.pid"
printf '%s\n' "$("$BIN/date" '+%s')" > "$S9/run/service.heartbeat"
_status_out=$(SCGKEG_STATE_DIR="$S9" SCGKEG_CONFIG_DIR="$S9/config" SCGKEG_DATA_DIR="$S9/data" SCGKEG_RUN_DIR="$S9/run" SCGKEG_LOG_DIR="$S9/log" SCGKEG_LOG_FILE="$S9/log/service.log" "$TEST_SH" "$PROJECT_ROOT/scripts/qos_engine.sh" status 2>&1 || true)
assert_contains "$_status_out" "Supervisor:" "status shows a Supervisor line"
assert_contains "$_status_out" "Supervisor: running (heartbeat " "status reports the supervisor as running"
kill "$_fakesvc9" 2>/dev/null || true

finish
