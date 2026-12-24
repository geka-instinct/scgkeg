#!/bin/sh
# WebUI bridge normalisation tests (C-C9): the KernelSU / APatch-MMRL /
# bare-string return shapes, the runtime probe, the "still running"
# timeout state, the setsid detached start and the resolved state root.
# The behaviour is exercised by tests/webui_bridge_test.mjs under node;
# this file only wires it into the shell suite (CI has node) and keeps a
# few structural assertions that need no runtime at all.
set -u
. "$(dirname "$0")/lib.sh"

grep -q 'normalizeExecResult' "$PROJECT_ROOT/webroot/js/api.js" \
    && pass "api.js defines normalizeExecResult" \
    || fail "api.js has no normalizeExecResult"
grep -q 'probeBridge' "$PROJECT_ROOT/webroot/js/api.js" \
    && pass "api.js defines the runtime bridge probe" \
    || fail "api.js has no bridge probe"
grep -q 'setsid' "$PROJECT_ROOT/webroot/js/api.js" \
    && pass "api.js starts detached commands with setsid" \
    || fail "api.js has no setsid detached start"
grep -q 'timeZone: "UTC"' "$PROJECT_ROOT/webroot/js/ui.js" \
    && pass "the WebUI stamps refresh times in UTC" \
    || fail "ui.js does not stamp refresh times in UTC"
grep -q 'id="connChip"' "$PROJECT_ROOT/webroot/index.html" \
    && pass "index.html shows the connection chip filled from bridge info" \
    || fail "index.html has no connection chip element"
grep -q 'bridgeInfo' "$PROJECT_ROOT/webroot/js/ui.js" \
    && pass "ui.js displays the detected bridge" \
    || fail "ui.js never displays the bridge info"
if grep -q '/data/adb/ksu/scgkeg/log/service.log' "$PROJECT_ROOT/webroot/js/api.js"; then
    fail "api.js still hardcodes the KSU log path"
else
    pass "api.js resolves the log path from the detected state root"
fi
grep -q 'callback-wrong-order' "$PROJECT_ROOT/webroot/js/api.js" \
    && pass "api.js refuses a wrong-order callback bridge" \
    || fail "api.js does not detect a wrong-order callback bridge"
grep -q 'unknownBridge' "$PROJECT_ROOT/webroot/js/api.js" \
    && pass "api.js treats a missing exit marker as an unknown bridge" \
    || fail "api.js does not verify the exit marker"

grep -q 'export function serviceHealthState' "$PROJECT_ROOT/webroot/js/core/format.js" \
    && pass "core/format.js defines serviceHealthState" \
    || fail "core/format.js has no serviceHealthState"    
# The label moved into the dictionaries when the page gained a language
# switch; what ui.js must still do is map the stopped state to that key.
grep -q 'service.health.supervisorStopped' "$PROJECT_ROOT/webroot/js/core/format.js" \
    && pass "format.js labels a stopped supervisor through the dictionary" \
    || fail "format.js does not map a stopped supervisor to its label"
grep -q 'tc_available === "1"' "$PROJECT_ROOT/webroot/js/core/format.js" \
    && pass "format.js gates health on tc_available === \"1\"" \
    || fail "format.js has no tc_available === \"1\" health gate"
    
    if command -v node >/dev/null 2>&1; then
    # node --check only parses (it does not resolve imports), so copy the
    # .js files to .mjs first: the tree has no "type": "module".
    js_tmp="$TMP/jscheck"
    mkdir -p "$js_tmp"
    for js in api ui core/dom core/store core/toast core/jobs core/countdown core/widgets core/format pages/overview pages/devices pages/device pages/portal pages/quotas pages/traffic pages/bandwidth pages/timers pages/settings pages/display pages/diagnostics; do
        cp "$PROJECT_ROOT/webroot/js/$js.js" "$js_tmp/$(basename "$js").mjs"
        if node --check "$js_tmp/$(basename "$js").mjs" 2>/dev/null; then
            pass "webroot/js/$js.js parses as a module"
        else
            fail "webroot/js/$js.js has a syntax error"
        fi
    done
    node_out=$(node "$PROJECT_ROOT/tests/webui_bridge_test.mjs" "$PROJECT_ROOT" 2>&1)
    node_rc=$?
    printf '%s\n' "$node_out"
    if [ "$node_rc" -ne 0 ]; then
        fail "node bridge harness failed (exit $node_rc)"
    elif printf '%s\n' "$node_out" | grep -q '^FAIL:'; then
        fail "node bridge harness reported failures"
    else
        pass "node bridge harness passes (all return shapes, probe, timeout, setsid, state root)"
    fi
    # The cold-load cost: one root call answers every startup read, and a
    # failing section costs one panel rather than the first paint. The count in
    # this harness is where the before/after number comes from.
    startup_out=$(node "$PROJECT_ROOT/tests/webui_startup_test.mjs" "$PROJECT_ROOT" 2>&1)
    startup_rc=$?
    printf '%s\n' "$startup_out"
    if [ "$startup_rc" -ne 0 ]; then
        fail "node startup harness failed (exit $startup_rc)"
    elif printf '%s\n' "$startup_out" | grep -q '^FAIL:'; then
        fail "node startup harness reported failures"
    else
        pass "node startup harness passes (one root call, section isolation, framing)"
    fi
    # The join between the error marker and the sentence: ui.js runs against a
    # stub DOM here, because the marker and the dictionaries can both be right
    # while the page still prints a lead-in with nothing after it.
    notice_out=$(node "$PROJECT_ROOT/tests/webui_notice_test.mjs" "$PROJECT_ROOT" 2>&1)
    notice_rc=$?
    printf '%s\n' "$notice_out"
    if [ "$notice_rc" -ne 0 ]; then
        fail "node notice harness failed (exit $notice_rc)"
    elif printf '%s\n' "$notice_out" | grep -q '^FAIL:'; then
        fail "node notice harness reported failures"
    else
        pass "node notice harness passes (plain sentence, script line verbatim, both languages)"
    fi
else
    # A skip is only acceptable on a developer machine. In CI a missing node
    # must fail the build: a green run that tested nothing is the same failure
    # as having no CI at all, only quieter.
    case "${CI:-}" in
        true|1)
            fail "node is missing on a CI runner, so the WebUI harnesses did not run" ;;
        *)
            printf 'WARNING: node is missing; the WebUI harnesses did NOT run (local run only)\n' >&2
            pass "node is not available, JS tests skipped (local run only)" ;;
    esac
fi

finish
