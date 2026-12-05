#!/bin/sh
# Timed limits, soft-block, and device limits that follow their device.
set -u
. "$(dirname "$0")/lib.sh"
write_fixtures

D="$STATE/data"
mkdir -p "$D"
snap() { printf '%s\n' "$@" > "$D/clients.snapshot"; }
snap '192.168.43.5|aa:bb:cc:dd:ee:01|REACHABLE|wlan1|ipv4' '192.168.43.6|aa:bb:cc:dd:ee:02|REACHABLE|wlan1|ipv4'
classes() { cat "$TC_STATE/classes.wlan1" 2>/dev/null; }

# --- the timer waker is stubbed for the whole file -------------------------
# A real waker would sleep for the timer's duration and then tick against
# this test's state, so every timed set below arms the mock instead: it
# records the exact command (and the lock flag it was spawned with) and
# spawns nothing. The end-to-end test further down re-enables the real
# nohup for one short timer.
WAKER_LOG="$TMP/waker.log"
export WAKER_LOG
cat > "$BIN/nohup" <<'EOF'
#!/bin/sh
# Mock nohup: record the command it would have detached, spawn nothing.
printf '%s\n' "$*" >> "${WAKER_LOG:-/dev/null}"
printf 'SCGKEG_LOCK_HELD=%s\n' "${SCGKEG_LOCK_HELD:-}" >> "${WAKER_LOG:-/dev/null}"
EOF
chmod 0755 "$BIN/nohup"
export SCGKEG_NOHUP="$BIN/nohup"

# --- durations --------------------------------------------------------------
. "$PROJECT_ROOT/scripts/common.sh"
assert_eq "$(scgkeg_duration_seconds 90s)" "90" "90s"
assert_eq "$(scgkeg_duration_seconds 15m)" "900" "15m"
assert_eq "$(scgkeg_duration_seconds 2h)" "7200" "2h"
assert_eq "$(scgkeg_duration_seconds 1d)" "86400" "1d"
assert_eq "$(scgkeg_duration_seconds 10)" "600" "a bare number is minutes"
scgkeg_duration_seconds 0 >/dev/null 2>&1 && fail "zero duration accepted" || pass "zero duration refused"
scgkeg_duration_seconds 31d >/dev/null 2>&1 && fail "31 days accepted" || pass "more than 30 days refused"
scgkeg_duration_seconds 5x >/dev/null 2>&1 && fail "bad unit accepted" || pass "bad unit refused"

# --- timed global limit: applied, then restored to what was there ------------
run_script qos_engine.sh apply-global 512 wlan1 >/dev/null 2>&1
out=$(run_script timers.sh global 256 10m 2>&1) && pass "timed global limit set" || fail "timed global failed: $out"
assert_contains "$(classes)" "256Kbit" "timed rate installed"
assert_contains "$(run_script timers.sh list)" "global|global|" "timer listed"
assert_contains "$(cat "$D/timers.conf")" "|restore|512" "previous limit (512) saved"
run_script timers.sh tick
assert_contains "$(classes)" "256Kbit" "timer still running: nothing expired"
# a second timed limit keeps the ORIGINAL previous limit
run_script timers.sh global 128 10m >/dev/null 2>&1
assert_contains "$(cat "$D/timers.conf")" "|restore|512" "re-timing keeps the original previous limit"
# expire by rewriting the absolute time
past=$(( $(date +%s) - 5 ))
sed -i "s/^global|global|[0-9]*|/global|global|$past|/" "$D/timers.conf"
run_script timers.sh tick
assert_contains "$(classes)" "512Kbit" "expired timer restored the previous global limit"
assert_not_contains "$(classes)" "128Kbit" "timed limit is gone"
[ -f "$D/timers.conf" ] && fail "expired record left behind" || pass "expired record removed"
run_script timers.sh tick
assert_contains "$(classes)" "512Kbit" "a second tick does not restore again or change anything"

# --- manual change cancels the timer ----------------------------------------
run_script timers.sh global 64 10m >/dev/null 2>&1
run_script qos_engine.sh apply-global 700 wlan1 >/dev/null 2>&1
[ -f "$D/timers.conf" ] && fail "manual change left the timer" || pass "a manual global change cancels the timer"
assert_contains "$(classes)" "700Kbit" "manual rate kept"

# --- a timed limit set after an expired one uses the LIVE limit ------------
# The old previous() reused the previous limit of a timer record that had
# already expired but had not been consumed by the tick yet: timer 1 (512
# for 60s, previous=256) expired without a restore, and a second timer set
# afterwards inherited previous=256 although the live limit was 512. Only
# a record that is still running lends its previous limit; an expired one
# is ignored and the live limit becomes the new previous.
run_script qos_engine.sh apply-global 256 wlan1 >/dev/null 2>&1
run_script timers.sh global 512 10m >/dev/null 2>&1
assert_contains "$(cat "$D/timers.conf")" "|restore|256" "first timer records the limit it replaces"
past=$(( $(date +%s) - 5 ))
sed -i "s/^global|global|[0-9]*|/global|global|$past|/" "$D/timers.conf"
run_script timers.sh global 128 10m >/dev/null 2>&1
assert_contains "$(cat "$D/timers.conf")" "|restore|512" "re-timing after expiry records the live limit, not the stale previous"
past=$(( $(date +%s) - 5 ))
sed -i "s/^global|global|[0-9]*|/global|global|$past|/" "$D/timers.conf"
run_script timers.sh tick
assert_contains "$(classes)" "512Kbit" "expiry of the re-timed limit restores the live limit"
[ -f "$D/timers.conf" ] && fail "expired record left behind" || pass "expired record removed after re-time"
# The same stale-previous rule applies to device timers: the live device
# limit at re-time is the expired timer's rate (100), not the limit from
# before the first timer (300).
run_script qos_engine.sh apply-device 192.168.43.5 300 wlan1 >/dev/null 2>&1
run_script timers.sh device 192.168.43.5 100 5m >/dev/null 2>&1
past=$(( $(date +%s) - 5 ))
sed -i "s/^device|192.168.43.5|[0-9]*|/device|192.168.43.5|$past|/" "$D/timers.conf"
run_script timers.sh device 192.168.43.5 80 5m >/dev/null 2>&1
assert_contains "$(cat "$D/timers.conf")" "|restore|100" "device re-timing after expiry records the live limit"
run_script timers.sh cancel 192.168.43.5 >/dev/null 2>&1

# --- the expiry restore is logged where the diagnostic bundle looks ------
# The tick runs in the supervisor, whose log (service.log) the bundle does
# not include; the restore is also written to the data log (scgkeg.log).
rm -f "$STATE/log/scgkeg.log"
run_script qos_engine.sh apply-global 256 wlan1 >/dev/null 2>&1
run_script timers.sh global 512 10m >/dev/null 2>&1
past=$(( $(date +%s) - 5 ))
sed -i "s/^global|global|[0-9]*|/global|global|$past|/" "$D/timers.conf"
run_script timers.sh tick
assert_contains "$(cat "$STATE/log/scgkeg.log" 2>/dev/null)" "timer expired: global limit restored to 256kbit/s" "the restore is logged to the data log"
assert_contains "$(cat "$STATE/log/test.log" 2>/dev/null)" "timer expired: global limit restored to 256kbit/s" "the restore is still logged to the main log"

# --- timed device limit with restore / remove -------------------------------
run_script qos_engine.sh apply-device 192.168.43.5 300 wlan1 >/dev/null 2>&1
run_script timers.sh device 192.168.43.5 100 5m >/dev/null 2>&1 && pass "timed device limit set" || fail "timed device failed"
assert_contains "$(classes)" "100Kbit" "timed device rate installed"
past=$(( $(date +%s) - 1 ))
sed -i "s/^device|192.168.43.5|[0-9]*|/device|192.168.43.5|$past|/" "$D/timers.conf"
run_script timers.sh tick
assert_contains "$(classes)" "300Kbit" "device restored to its previous limit"
assert_not_contains "$(classes)" "100Kbit" "timed device limit gone"

run_script timers.sh device 192.168.43.6 80 5m remove >/dev/null 2>&1
past=$(( $(date +%s) - 1 ))
sed -i "s/^device|192.168.43.6|[0-9]*|/device|192.168.43.6|$past|/" "$D/timers.conf"
run_script timers.sh tick
assert_not_contains "$(classes)" "80Kbit" "remove action drops the device limit"
assert_not_contains "$(cat "$D/qos.devices")" "192.168.43.6" "device record dropped"

# --- expiry that happens while the service was down --------------------------
run_script timers.sh device 192.168.43.6 90 5m >/dev/null 2>&1
printf 'device|192.168.43.6|%s|remove|none\n' "$(( $(date +%s) - 86400 ))" > "$D/timers.conf"
run_script timers.sh tick
assert_not_contains "$(cat "$D/qos.devices")" "192.168.43.6" "a timer that expired during downtime is expired at the first tick"
[ -f "$D/timers.conf" ] && fail "stale timer kept" || pass "no stale timer after downtime"

# --- soft-block --------------------------------------------------------------
run_script timers.sh block 192.168.43.6 >/dev/null 2>&1 && pass "soft-block applied" || fail "soft-block failed"
assert_contains "$(cat "$D/qos.devices")" "192.168.43.6|1|" "soft-block is a 1 kbit/s limit (device stays connected)"
run_script qos_engine.sh remove-device 192.168.43.6 >/dev/null 2>&1
assert_not_contains "$(cat "$D/qos.devices")" "192.168.43.6" "unblock removes it"
run_script timers.sh block 192.168.43.6 2m >/dev/null 2>&1
assert_contains "$(cat "$D/timers.conf")" "device|192.168.43.6|" "timed soft-block has a timer"
run_script timers.sh cancel 192.168.43.6
[ -f "$D/timers.conf" ] && fail "cancel left the timer" || pass "cancel removes the timer and keeps the current limit"
assert_contains "$(cat "$D/qos.devices")" "192.168.43.6|1|" "cancel keeps the limit"
run_script timers.sh global 64 bogus >/dev/null 2>&1 && fail "bad duration accepted" || pass "bad duration refused, nothing applied"

# --- device limit follows its MAC -------------------------------------------
run_script qos_engine.sh remove-device 192.168.43.6 >/dev/null 2>&1
run_script qos_engine.sh apply-device 192.168.43.5 256 wlan1 >/dev/null 2>&1
assert_contains "$(cat "$D/device.bind")" "down|aa:bb:cc:dd:ee:01|256|192.168.43.5" "limit bound to the MAC"
# same device, new address (DHCP change)
snap '192.168.43.5|aa:bb:cc:dd:ee:01|REACHABLE|wlan1|ipv4' '192.168.43.20|aa:bb:cc:dd:ee:01|REACHABLE|wlan1|ipv4'
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_contains "$(cat "$D/qos.devices")" "192.168.43.5|256" "two equally live addresses: the limit stays put (no flapping)"
snap '192.168.43.20|aa:bb:cc:dd:ee:01|REACHABLE|wlan1|ipv4' '192.168.43.5|aa:bb:cc:dd:ee:01|STALE|wlan1|ipv4'
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_contains "$(cat "$D/qos.devices")" "192.168.43.20|256" "limit moved to the new address"
assert_not_contains "$(cat "$D/qos.devices")" "192.168.43.5|" "old address released"
assert_contains "$(cat "$TC_STATE/filters.wlan1")" "c0a82b14/ffffffff" "filter now matches the new address (hex)"
assert_not_contains "$(cat "$TC_STATE/filters.wlan1")" "c0a82b05/ffffffff" "old filter removed"
assert_contains "$(cat "$D/device.bind")" "down|aa:bb:cc:dd:ee:01|256|192.168.43.20" "binding updated"

# a timer follows the device
run_script timers.sh device 192.168.43.20 100 30m >/dev/null 2>&1
snap '192.168.43.31|aa:bb:cc:dd:ee:01|REACHABLE|wlan1|ipv4'
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_contains "$(cat "$D/timers.conf")" "device|192.168.43.31|" "the timer moved with the device"
run_script timers.sh cancel 192.168.43.31

# device away, address reused by someone else: the stranger is not throttled
snap '192.168.43.31|aa:bb:cc:dd:ee:99|REACHABLE|wlan1|ipv4'
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_not_contains "$(cat "$D/qos.devices" 2>/dev/null)" "192.168.43.31" "limit removed from an address another device now uses"
assert_contains "$(cat "$D/device.bind")" "down|aa:bb:cc:dd:ee:01|100|-" "the limit stays on record, parked"
# and it comes back when the device returns
snap '192.168.43.44|aa:bb:cc:dd:ee:01|REACHABLE|wlan1|ipv4' '192.168.43.31|aa:bb:cc:dd:ee:99|REACHABLE|wlan1|ipv4'
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_contains "$(cat "$D/qos.devices")" "192.168.43.44|100" "the parked limit is applied when the device is back"

# removing the limit removes the binding
run_script qos_engine.sh remove-device 192.168.43.44 >/dev/null 2>&1
assert_not_contains "$(cat "$D/device.bind" 2>/dev/null)" "aa:bb:cc:dd:ee:01" "binding dropped with the limit"

# migration of a limit made before bindings existed
rm -f "$D/device.bind"
printf '192.168.43.5|256|1:100|wlan1|1\n' > "$D/qos.devices"
snap '192.168.43.5|aa:bb:cc:dd:ee:01|REACHABLE|wlan1|ipv4'
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_contains "$(cat "$D/device.bind" 2>/dev/null)" "down|aa:bb:cc:dd:ee:01|256|192.168.43.5" "an old limit gets bound on the next cycle"

# orphan limit: made before bindings, then the hotspot picked a new subnet
rm -f "$D/device.bind"
snap '10.28.208.217|aa:bb:cc:dd:ee:01|REACHABLE|wlan1|ipv4' '10.28.208.50|aa:bb:cc:dd:ee:77|REACHABLE|wlan1|ipv4'
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_contains "$(cat "$D/qos.devices")" "192.168.43.5|256" "orphan limit with two clients connected: not guessed"
snap '10.28.208.217|aa:bb:cc:dd:ee:01|REACHABLE|wlan1|ipv4' 'fe80::1|aa:bb:cc:dd:ee:01|STALE|wlan1|ipv6'
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_contains "$(cat "$D/qos.devices")" "10.28.208.217|256" "orphan limit follows the only connected client to the new subnet"
assert_not_contains "$(cat "$D/qos.devices")" "192.168.43.5|" "stale address released"
assert_contains "$(cat "$D/device.bind")" "down|aa:bb:cc:dd:ee:01|256|10.28.208.217" "orphan now bound to the MAC"
snap '192.168.43.5|aa:bb:cc:dd:ee:01|REACHABLE|wlan1|ipv4'
run_script qos_engine.sh reconcile >/dev/null 2>&1

# upload limit follows the MAC too
run_script qos_engine.sh apply-device-up 192.168.43.5 200 wlan1 >/dev/null 2>&1
assert_contains "$(cat "$D/device.bind")" "up|aa:bb:cc:dd:ee:01|200|192.168.43.5" "upload limit bound"
snap '192.168.43.60|aa:bb:cc:dd:ee:01|REACHABLE|wlan1|ipv4'
run_script qos_engine.sh reconcile >/dev/null 2>&1
assert_contains "$(cat "$D/qos.devices.up")" "192.168.43.60|200" "upload limit moved"
assert_contains "$(cat "$D/qos.devices")" "192.168.43.60|256" "download limit moved in the same cycle"
# --- v1.3.2 review fixes -------------------------------------------------
ymd() { ( . "$PROJECT_ROOT/scripts/common.sh" >/dev/null 2>&1; scgkeg_epoch_ymd "$1" ); }
assert_contains "$(ymd 0)" "1970-01-01" "epoch 0 -> 1970-01-01"
assert_contains "$(ymd 1796316503)" "2026-12-03" "epoch of the review diag -> 2026-12-03"
assert_contains "$(ymd 951782400)" "2000-02-29" "leap day"

# doctor flags a limit on an address no client uses
printf '10.69.228.217|200|1:100|wlan1|1\n' > "$D/qos.devices"
snap '10.28.208.217|aa:bb:cc:dd:ee:01|REACHABLE|wlan1|ipv4'
doc=$(run_script doctor.sh 2>&1 || true)
assert_contains "$doc" "limit on an address no client uses" "doctor warns about a dead-address limit"
printf '10.28.208.217|200|1:100|wlan1|1\n' > "$D/qos.devices"
doc=$(run_script doctor.sh 2>&1 || true)
assert_not_contains "$doc" "limit on an address no client uses" "doctor is quiet when the address is live"

# cleanup removes timers and bindings
printf 'device|10.28.208.217|9999999999|remove|none\n' > "$D/timers.conf"
run_script qos_engine.sh cleanup >/dev/null 2>&1
[ -f "$D/timers.conf" ] && fail "cleanup left timers.conf" || pass "cleanup removes timers.conf"

# a refresh that only changes last_seen is not logged again
run_script device_manager.sh refresh >/dev/null 2>&1
n1=$(grep -c 'device database refreshed' "$SCGKEG_LOG_FILE" 2>/dev/null || echo 0)
sleep 2
run_script device_manager.sh refresh >/dev/null 2>&1
n2=$(grep -c 'device database refreshed' "$SCGKEG_LOG_FILE" 2>/dev/null || echo 0)
[ "$n1" = "$n2" ] && pass "unchanged device list is not logged again" || fail "refresh logged although only last_seen moved ($n1 -> $n2)"


# --- timers.sh takes the state lock ---------------------------------------
# A timed limit must leave no lock behind, a lock held by another process
# must refuse the mutating commands (but not the read-only list), and a
# process that inherits SCGKEG_LOCK_HELD=1 (a qos() child) must not deadlock
# with itself or release a lock it did not take.
run_script timers.sh global 64 10m >/dev/null 2>&1
[ -d "$STATE/run/state.lock" ] && fail "timers.sh left the state lock behind" || pass "timers.sh releases the state lock"
run_script timers.sh cancel global >/dev/null 2>&1

mkdir -p "$STATE/run/state.lock"
printf '%s\n' "$$" > "$STATE/run/state.lock/pid"
export SCGKEG_LOCK_TIMEOUT=0
run_script timers.sh list >/dev/null 2>&1 && pass "list does not block on a held lock" || fail "list blocked on a held lock"
out=$(run_script timers.sh global 64 10m 2>&1) && fail "timed limit applied while another process held the lock" || pass "mutating command refuses while the lock is held"
assert_contains "$out" "state lock" "refusal names the lock"
[ -f "$D/timers.conf" ] && fail "timer stored while the lock was held" || pass "no timer stored while the lock was held"
unset SCGKEG_LOCK_TIMEOUT
export SCGKEG_LOCK_HELD=1
run_script timers.sh global 64 10m >/dev/null 2>&1 && pass "a process inheriting the lock does not deadlock with itself" || fail "inherited lock deadlocked"
assert_contains "$(cat "$D/timers.conf")" "global|global|" "timer stored under an inherited lock"
[ -d "$STATE/run/state.lock" ] && pass "an inherited lock is not released by the child" || fail "child released a lock it did not take"
unset SCGKEG_LOCK_HELD
rm -rf "$STATE/run/state.lock"
run_script timers.sh cancel global >/dev/null 2>&1
[ -f "$D/timers.conf" ] && fail "cancel left the timer" || pass "cancel after the lock tests removes the timer"

# --- the timer rate is stored as a sixth field (V2-B interlock) ---------
# timers.conf rows are scope|key|expires|action|previous|rate: the rate is
# what a quota restore consults when a timer is still running.
run_script qos_engine.sh apply-device 192.168.43.5 512 >/dev/null 2>&1
run_script timers.sh device 192.168.43.5 256 10m >/dev/null 2>&1
assert_contains "$(cat "$D/timers.conf")" "device|192.168.43.5|" "device timer stored"
assert_contains "$(cat "$D/timers.conf")" "|restore|512|256" "timer rate stored as the sixth field"
assert_contains "$(run_script timers.sh list)" "device|192.168.43.5|" "a six-field timer is listed"
past=$(( $(date +%s) - 5 ))
sed -i "s/^device|192.168.43.5|[0-9]*|/device|192.168.43.5|$past|/" "$D/timers.conf"
run_script timers.sh tick
assert_contains "$(classes)" "512Kbit" "a six-field timer still expires and restores"
[ -f "$D/timers.conf" ] && fail "expired six-field timer left behind" || pass "expired six-field timer removed"
# --- the one-shot waker restores on time -----------------------------------
# The supervisor only ticks once per INTERVAL (30 s), so a restore could
# fire up to ~30 s after expiry. store() arms a detached waker that sleeps
# until the expiry and then ticks once; the supervisor tick stays the
# backstop. Everything below runs against the mock nohup above (no real
# waker spawns) except the end-to-end test, which uses the real nohup.
: > "$WAKER_LOG"

# setting a timed limit arms a waker for its expiry
run_script qos_engine.sh apply-global 256 wlan1 >/dev/null 2>&1
set_at=$(date +%s)
run_script timers.sh global 512 10m >/dev/null 2>&1
wake_line=$(grep '_wake' "$WAKER_LOG" 2>/dev/null | tail -n 1)
assert_contains "$wake_line" "_wake" "setting a timed limit arms a waker"
wake_epoch=$(printf '%s' "$wake_line" | sed -n 's/.*_wake \([0-9][0-9]*\).*/\1/p')
[ -n "$wake_epoch" ] && [ "$wake_epoch" -ge $((set_at + 590)) ] && [ "$wake_epoch" -le $((set_at + 610)) ] \
    && pass "waker is armed for the timer expiry (10m)" \
    || fail "waker armed for the wrong epoch: '$wake_epoch' (expected $((set_at + 600)))"
assert_contains "$(cat "$D/timers.conf")" "|restore|256" "the timer itself is stored normally"

# the waker does not inherit the state lock from the process that set the timer
( export SCGKEG_LOCK_HELD=1; run_script timers.sh global 128 10m >/dev/null 2>&1 )
assert_not_contains "$(cat "$WAKER_LOG" 2>/dev/null)" "SCGKEG_LOCK_HELD=1" "the waker is spawned with the lock flag cleared"

# _wake after expiry restores the previous limit, exactly like a tick
past=$(( $(date +%s) - 5 ))
sed -i "s/^global|global|[0-9]*|/global|global|$past|/" "$D/timers.conf"
run_script timers.sh _wake "$past" >/dev/null 2>&1
assert_contains "$(classes)" "256Kbit" "a waker tick after expiry restores the previous limit"
assert_not_contains "$(classes)" "128Kbit" "timed limit is gone after the waker tick"
[ -f "$D/timers.conf" ] && fail "waker left the record behind" || pass "waker removed the record"
assert_contains "$(cat "$STATE/log/scgkeg.log" 2>/dev/null)" "timer expired: global limit restored to 256kbit/s" "the waker restore is logged to the data log"
run_script timers.sh _wake "$past" >/dev/null 2>&1
assert_contains "$(classes)" "256Kbit" "a second waker tick is a no-op"

# _wake before expiry waits (mocked sleep) and then does nothing
run_script timers.sh global 512 10m >/dev/null 2>&1
SLEEP_LOG="$TMP/sleep.log"
export SLEEP_LOG
cat > "$BIN/sleep-instant" <<'EOF'
#!/bin/sh
# Mock sleep: record the requested delay, return at once.
printf '%s\n' "$*" >> "${SLEEP_LOG:-/dev/null}"
EOF
chmod 0755 "$BIN/sleep-instant"
: > "$SLEEP_LOG"
future=$(( $(date +%s) + 600 ))
( export SCGKEG_SLEEP="$BIN/sleep-instant"; run_script timers.sh _wake "$future" >/dev/null 2>&1 )
delay=$(tail -n 1 "$SLEEP_LOG" 2>/dev/null)
[ -n "$delay" ] && [ "$delay" -ge 580 ] && [ "$delay" -le 600 ] \
    && pass "the waker sleeps until the expiry (delay ${delay}s)" \
    || fail "the waker slept for the wrong delay: '$delay' (expected ~600)"
assert_contains "$(classes)" "512Kbit" "a waker tick before expiry changes nothing"
[ -f "$D/timers.conf" ] && pass "the timer is still stored" || fail "a waker tick before expiry dropped the timer"

# _wake after an early cancel does nothing: the timer is gone, the limit stays
run_script timers.sh cancel global >/dev/null 2>&1
run_script timers.sh _wake "$past" >/dev/null 2>&1
assert_contains "$(classes)" "512Kbit" "a waker tick after cancel keeps the current limit"

# a sleeping waker must not hold the state lock: it would block every other
# operation for the timer's whole duration
cat > "$BIN/sleep-block" <<'EOF'
#!/bin/sh
# Mock sleep: record the delay, then block until the test releases it.
printf '%s\n' "$*" >> "${SLEEP_LOG:-/dev/null}"
i=0
while [ ! -f "${SLEEP_FLAG:-/nonexistent}" ] && [ "$i" -lt 150 ]; do
    /bin/sleep 0.2
    i=$((i + 1))
done
EOF
chmod 0755 "$BIN/sleep-block"
SLEEP_FLAG="$TMP/sleep-release"
export SLEEP_FLAG
run_script timers.sh global 512 10m >/dev/null 2>&1
: > "$SLEEP_LOG"
rm -f "$SLEEP_FLAG"
future=$(( $(date +%s) + 600 ))
( export SCGKEG_SLEEP="$BIN/sleep-block"; run_script timers.sh _wake "$future" ) &
waker_pid=$!
i=0
while [ ! -s "$SLEEP_LOG" ] && [ "$i" -lt 50 ]; do /bin/sleep 0.2; i=$((i + 1)); done
[ -s "$SLEEP_LOG" ] && pass "the waker sleeps first" || fail "the waker never reached its sleep"
[ -d "$STATE/run/state.lock" ] && fail "the waker holds the state lock while sleeping" || pass "the waker holds no lock while sleeping"
start=$(date +%s)
run_script timers.sh global 256 10m >/dev/null 2>&1
elapsed=$(( $(date +%s) - start ))
[ "$elapsed" -lt 5 ] && pass "a concurrent apply is not blocked by a sleeping waker (${elapsed}s)" || fail "a sleeping waker blocked the apply for ${elapsed}s"
touch "$SLEEP_FLAG"
wait "$waker_pid" && pass "the waker exits after one tick" || fail "the waker exited with an error"
assert_contains "$(classes)" "256Kbit" "the waker tick after release changes nothing due"

# end to end: a real detached waker restores the limit on time, with no
# supervisor tick involved at all
run_script timers.sh cancel global >/dev/null 2>&1
run_script qos_engine.sh apply-global 256 wlan1 >/dev/null 2>&1
(
    SCGKEG_NOHUP=$(command -v nohup)
    export SCGKEG_NOHUP
    run_script timers.sh global 512 3s >/dev/null 2>&1
)
assert_contains "$(classes)" "512Kbit" "short timed limit installed"
i=0
restored=0
while [ "$i" -lt 10 ]; do
    case "$(classes)" in *256Kbit*) restored=1; break ;; esac
    sleep 1
    i=$((i + 1))
done
[ "$restored" = "1" ] && pass "a real waker restores the limit within ~2 s of expiry (no tick)" || fail "the real waker did not restore the limit in time"
# The waker restores first and drops the record a moment later (tick():
# expire_one() then scgkeg_timer_drop), so on a slow runner the single
# check can land between the two. Poll for the removal the same way the
# restore is polled above; the record must still be gone.
i=0
removed=0
while [ "$i" -lt 10 ]; do
    [ -f "$D/timers.conf" ] || { removed=1; break; }
        sleep 1
            i=$((i + 1))
            done
            [ "$removed" = "1" ] && pass "waker removed the record" || fail "waker left the record behind"

# --- efficiency (v1.3.3-mv1) ----------------------------------------------
# scgkeg_epoch_ymd must use $SCGKEG_AWK, not a bare awk: with a broken awk
# configured it must fail instead of silently using the system one.
_ymd_out=$( ( export SCGKEG_AWK=/bin/false; . "$PROJECT_ROOT/scripts/common.sh" >/dev/null 2>&1; scgkeg_epoch_ymd 0 ) 2>/dev/null)
assert_eq "$_ymd_out" "" "epoch_ymd honours SCGKEG_AWK (no bare awk)"

finish
