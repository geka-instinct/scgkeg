#!/bin/sh
# WebUI translation and theme tests: the two dictionaries, the keys the
# markup and the controller actually use, the three theme token sets, and
# the direction-neutral stylesheet. The behaviour is exercised by
# tests/webui_i18n_test.mjs under node; this file wires it into the shell
# suite and keeps the structural assertions that need no runtime at all.
set -u
. "$(dirname "$0")/lib.sh"

for f in webroot/js/prefs.js webroot/js/i18n.js webroot/js/lang/en.js webroot/js/lang/ar.js; do
    [ -f "$PROJECT_ROOT/$f" ] \
        && pass "the WebUI ships ${f#webroot/}" \
        || fail "missing $f"
done

grep -q 'id: "prefLang"' "$PROJECT_ROOT/webroot/js/pages/display.js" \
    && pass "the display page has a language control" \
    || fail "the display page has no language control"

grep -q 'seg("data-theme-choice", \["dark", "light", "amoled"\]' "$PROJECT_ROOT/webroot/js/pages/display.js" \
    && pass "the display page offers all three themes" \
    || fail "the display page does not offer the three themes"

grep -q 'seg("data-effects-choice", \["full", "reduced"\]' "$PROJECT_ROOT/webroot/js/pages/display.js" \
    && pass "the display page offers reduced glass effects" \
    || fail "the display page has no reduced-effects control"

# The theme and the direction have to be on <html> before the stylesheet is
# applied, or the page paints the wrong theme and, in Arabic, the wrong way.
awk '/<head>/,/<\/head>/' "$PROJECT_ROOT/webroot/index.html" \
    | grep -n 'js/prefs.js\|css/style.css' > "$TMP/head-order.txt"
prefs_line=$(grep 'js/prefs.js' "$TMP/head-order.txt" | cut -d: -f1)
style_line=$(grep 'css/style.css' "$TMP/head-order.txt" | cut -d: -f1)
if [ -n "$prefs_line" ] && [ -n "$style_line" ] && [ "$prefs_line" -lt "$style_line" ]; then
    pass "the preference bootstrap runs before the stylesheet"
else
    fail "prefs.js must load before the stylesheet in <head>"
fi

grep -q 'setAttribute("dir"' "$PROJECT_ROOT/webroot/js/prefs.js" \
    && pass "the bootstrap sets the text direction" \
    || fail "prefs.js never sets dir"

if grep -rq 'service.health.supervisorStopped' "$PROJECT_ROOT/webroot/js"; then
    pass "the format helpers look up the stopped-supervisor label"
else
    fail "no module uses the service.health.supervisorStopped key"
fi
grep -q 'Supervisor not running' "$PROJECT_ROOT/webroot/js/lang/en.js" \
    && pass "the English dictionary labels a stopped supervisor" \
    || fail "no English label for a stopped supervisor"

if command -v node >/dev/null 2>&1; then
    node_out=$(node "$PROJECT_ROOT/tests/webui_i18n_test.mjs" "$PROJECT_ROOT" 2>&1)
    node_rc=$?
    printf '%s\n' "$node_out"
    if [ "$node_rc" -ne 0 ]; then
        fail "node i18n harness failed (exit $node_rc)"
    elif printf '%s\n' "$node_out" | grep -q '^FAIL:'; then
        fail "node i18n harness reported failures"
    else
        pass "node i18n harness passes (key parity, markup and code keys, three themes, RTL)"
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

# A section read that fails inside the startup bundle shows the page's own
# lead-in in the reader's language, with the script's message kept underneath.
# The Arabic lead-in must carry no Latin words: an English sentence on the
# Arabic page at the moment something has gone wrong is the defect this key
# exists to prevent.
en_line=$(grep -c '"notice.sectionUnread"' "$PROJECT_ROOT/webroot/js/lang/en.js")
ar_line=$(grep -c '"notice.sectionUnread"' "$PROJECT_ROOT/webroot/js/lang/ar.js")
assert_eq "$en_line" "1" "the startup-read failure lead-in is in the English dictionary"
assert_eq "$ar_line" "1" "the startup-read failure lead-in is in the Arabic dictionary"
ar_text=$(sed -n 's/.*"notice\.sectionUnread": "\(.*\)",$/\1/p' "$PROJECT_ROOT/webroot/js/lang/ar.js")
if printf '%s' "$ar_text" | grep -q '[A-Za-z]'; then
    fail "the Arabic startup-read lead-in carries Latin words: $ar_text"
else
    pass "the Arabic startup-read lead-in carries no Latin words"
fi


# A failure with no script message has nothing to introduce: the page must
# fall back to the plain sentence, not leave a colon with nothing after it.
en_plain=$(grep -c '"notice.sectionUnreadPlain"' "$PROJECT_ROOT/webroot/js/lang/en.js")
ar_plain=$(grep -c '"notice.sectionUnreadPlain"' "$PROJECT_ROOT/webroot/js/lang/ar.js")
assert_eq "$en_plain" "1" "the silent-failure sentence is in the English dictionary"
assert_eq "$ar_plain" "1" "the silent-failure sentence is in the Arabic dictionary"
ar_plain_text=$(sed -n 's/.*"notice\.sectionUnreadPlain": "\(.*\)",$/\1/p' "$PROJECT_ROOT/webroot/js/lang/ar.js")
if printf '%s' "$ar_plain_text" | grep -q '[A-Za-z]'; then
    fail "the Arabic silent-failure sentence carries Latin words: $ar_plain_text"
else
    pass "the Arabic silent-failure sentence carries no Latin words"
fi
if printf '%s' "$ar_plain_text" | grep -q ':$'; then
    fail "the silent-failure sentence ends on a colon with no message to follow"
else
    pass "the silent-failure sentence stands on its own"
fi

finish
