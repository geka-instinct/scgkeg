#!/bin/sh
# Async jobs for the WebUI: start returns at once, status polls, forget removes.
set -u
. "$(dirname "$0")/lib.sh"
write_fixtures

# A fast deterministic job: hotspot.sh active reads one cached file.
mkdir -p "$STATE/run"
printf 'wlan1\n' > "$STATE/run/active_iface"

id=$(run_script webui_job.sh start j1 hotspot.sh active 2>/dev/null)
assert_eq "$id" "j1" "start prints the job id"

# The job runs in the background; poll until it reports done.
tries=0
out=""
while [ "$tries" -lt 20 ]; do
    out=$(run_script webui_job.sh status j1 2>/dev/null)
    case "$out" in
        "done|0"*) break ;;
    esac
    sleep 1
    tries=$((tries + 1))
done
assert_contains "$out" "done|0" "the job finishes"
assert_contains "$out" "wlan1" "the job output is the command output"

# A second job with the same id replaces the first.
id=$(run_script webui_job.sh start j1 hotspot.sh active 2>/dev/null)
assert_eq "$id" "j1" "a repeated id restarts the job"

run_script webui_job.sh forget j1 >/dev/null 2>&1
if run_script webui_job.sh status j1 >/dev/null 2>&1; then
    fail "a forgotten job is gone"
else
    pass "a forgotten job is gone"
fi

# The id can never escape its directory, and the target must be allowlisted.
if run_script webui_job.sh start '../escape' hotspot.sh active >/dev/null 2>&1; then
    fail "a job id with a slash is refused"
else
    pass "a job id with a slash is refused"
fi
if run_script webui_job.sh start j2 bogus.sh active >/dev/null 2>&1; then
    fail "a script outside the allowlist is refused"
else
    pass "a script outside the allowlist is refused"
fi
if run_script webui_job.sh status nope >/dev/null 2>&1; then
    fail "status of an unknown job fails"
else
    pass "status of an unknown job fails"
fi

# The background command keeps the exit code of a failing command.
id=$(run_script webui_job.sh start j3 hotspot.sh bogus-command 2>/dev/null)
tries=0
out=""
while [ "$tries" -lt 20 ]; do
    out=$(run_script webui_job.sh status j3 2>/dev/null)
    case "$out" in
        "done|"*) break ;;
    esac
    sleep 1
    tries=$((tries + 1))
done
case "$out" in
    "done|0"*) fail "a failing job reports a non-zero exit code (got: $out)" ;;
    "done|"*) pass "a failing job reports a non-zero exit code" ;;
    *) fail "a failing job never finished (got: $out)" ;;
esac

finish
