#!/bin/sh
# The module advertises its own updates through updateJson. The URL, the
# version and the versionCode must all come from module.prop, so this builds a
# copy of the repo and inspects what the build actually wrote.
set -u
. "$(dirname "$0")/lib.sh"

copy="$TMP/repo"
mkdir -p "$copy"
(cd "$PROJECT_ROOT" && tar cf - --exclude=dist --exclude=build --exclude=.git .) | (cd "$copy" && tar xf -) \
    || fail "could not copy the project"

url="https://example.test/scgkeg-test.zip"
out=$(cd "$copy" && "$TEST_SH" ./build.sh --zip-url "$url" 2>&1) && pass "build.sh ran" || fail "build.sh failed: $out"

json="$copy/update.json"
if [ -f "$json" ]; then pass "update.json written"; else fail "update.json missing"; fi

version=$(sed -n 's/^version=//p' "$PROJECT_ROOT/module.prop" | head -1)
code=$(sed -n 's/^versionCode=//p' "$PROJECT_ROOT/module.prop" | head -1)
assert_contains "$(cat "$json" 2>/dev/null)" "\"version\": \"$version\"" "update.json version matches module.prop"
assert_contains "$(cat "$json" 2>/dev/null)" "\"versionCode\": $code" "update.json versionCode matches module.prop"
assert_contains "$(cat "$json" 2>/dev/null)" "\"zipUrl\": \"$url\"" "update.json carries the download URL"

zip="$copy/dist/scgkeg-$version.zip"
[ -f "$zip" ] && pass "flashable zip built" || fail "flashable zip missing: $zip"
if [ -f "$zip" ]; then
    unzip -p "$zip" module.prop > "$TMP/module.prop" 2>/dev/null
    assert_contains "$(cat "$TMP/module.prop")" "updateJson=https://raw.githubusercontent.com/gekainstinct-lab/scgkeg/main/update.json" \
        "packaged module.prop points at the update file"
    assert_contains "$(unzip -l "$zip" 2>/dev/null)" "scripts/qos_engine.sh" "zip keeps the module layout"
fi

finish
