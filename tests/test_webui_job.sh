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

# --- the argument allowlist ---------------------------------------------------
# The bridge never accepts a free-form command: a script on the list can still
# only be started with the verbs the validator knows. portal.sh is the first
# allowed script with one, so it is where that rule gets pinned.
if run_script webui_job.sh start j4 portal.sh unregister aa:bb:cc:dd:ee:01 >/dev/null 2>&1; then
    pass "revoking a device is accepted with a well-formed MAC"
else
    fail "revoking a device with a well-formed MAC was refused"
fi
for bad in "aa:bb:cc:dd:ee" "aa-bb-cc-dd-ee-01" "aa:bb:cc:dd:ee:01; rm -rf /" ""; do
    if run_script webui_job.sh start j5 portal.sh unregister "$bad" >/dev/null 2>&1; then
        fail "a malformed MAC was accepted: '$bad'"
    else
        pass "a malformed MAC is refused: '${bad:-<empty>}'"
    fi
done
for verb in arm down sweep "unregister aa:bb:cc:dd:ee:01 extra"; do
    # shellcheck disable=SC2086 # the verbs are split on purpose
    if run_script webui_job.sh start j6 portal.sh $verb >/dev/null 2>&1; then
        fail "portal.sh $verb was accepted by the bridge"
    else
        pass "portal.sh $verb is refused by the bridge"
    fi
done
if run_script webui_job.sh start j7 portal.sh list >/dev/null 2>&1; then
    pass "the read verbs are allowed"
else
    fail "portal.sh list was refused"
fi
# The panel reads the trial report through this bridge. When the verb was not
# in the validator the call exited 2, the panel hid its box, and the feature
# silently showed nothing.
for verb in trial-report trial-evidence; do
    if run_script webui_job.sh start "j8-$verb" portal.sh "$verb" >/dev/null 2>&1; then
        pass "portal.sh $verb is allowed through the bridge"
    else
        fail "portal.sh $verb was refused by the bridge, so the panel cannot read it"
    fi
done
for bad in "trial-report extra" "trial-evidence extra"; do
    # shellcheck disable=SC2086 # the verbs are split on purpose
    if run_script webui_job.sh start j9 portal.sh $bad >/dev/null 2>&1; then
        fail "portal.sh $bad was accepted by the bridge"
    else
        pass "portal.sh $bad is refused by the bridge"
    fi
done

# --- the two allowlists ------------------------------------------------------
# api.js guards the direct bridge call and webui_job.sh guards a detached job.
# They are deliberately not equal (webui_job.sh does not carry discovery.sh,
# connectivity.sh, quotas.sh or datapath_probe.sh), but the page must be able
# to start a job for every script the bridge accepts, or the button is dead
# while the bridge would have taken it. That one-way containment is the
# invariant; a name missing on either side breaks this assertion.
bridge_list=$(sed -n 's/^ALLOWED_SCRIPTS="\(.*\)"$/\1/p' "$PROJECT_ROOT/scripts/webui_job.sh" | tr ' ' '\n' | sort)
page_list=$(sed -n 's/.*const ALLOWED_SCRIPTS = new Set(\[\(.*\)\]);.*/\1/p' "$PROJECT_ROOT/webroot/js/api.js" | tr ',' '\n' | tr -d ' "' | sort)
missing=$(printf '%s\n' "$bridge_list" | while IFS= read -r name; do
    [ -n "$name" ] || continue
    printf '%s\n' "$page_list" | grep -qx "$name" || printf '%s ' "$name"
done)
assert_eq "$missing" "" "every script the job bridge accepts is one the page is allowed to call"
assert_contains "$page_list" "portal.sh" "the page's allowlist carries portal.sh"
assert_contains "$bridge_list" "portal.sh" "the bridge's allowlist carries portal.sh"

finish
