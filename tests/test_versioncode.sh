#!/bin/sh
# versionCode arithmetic (scripts/versioncode.sh).
#
# Every case here is a case the workflow actually hits, plus the two ways the
# old inline YAML went wrong: a code the counter could never beat, and a code
# that only looks plausible. A failing case must exit non-zero with a message
# on stderr, never print a number.
set -u
. "$(dirname "$0")/lib.sh"

VC="$PROJECT_ROOT/scripts/versioncode.sh"

vc() {
    "$TEST_SH" "$VC" "$@" 2>/dev/null
}

# Prints "<stdout>|rc=<n>"; used where the answer is a refusal.
vc_full() {
    out=$("$TEST_SH" "$VC" "$@" 2>&1)
    rc=$?
    printf '%s|rc=%s' "$out" "$rc"
}

# --- releases ---------------------------------------------------------------
assert_eq "$(vc release 1.5.0)" "150001" "release v1.5.0 -> 150001"
assert_eq "$(vc release 1.5.1)" "151001" "release v1.5.1 -> 151001"
assert_eq "$(vc release 1.3.5)" "135001" "release v1.3.5 -> 135001"
assert_eq "$(vc release 2.0.0)" "200001" "release v2.0.0 -> 200001"

# --- main-branch artifacts (counter 1..899) ---------------------------------
assert_eq "$(vc main 1.5.0 1)" "150001" "main counter 1 -> 150001"
assert_eq "$(vc main 1.5.0 4)" "150004" "main counter 4 -> 150004"
assert_eq "$(vc main 1.5.1 2)" "151002" "main v1.5.1 counter 2 -> 151002"
assert_eq "$(vc main 1.5.0 899)" "150899" "main counter at the ceiling 899 -> 150899"

# --- the ceiling is real, one past it fails loudly ---------------------------
case "$(vc_full main 1.5.0 900)" in
    *'|rc=0') fail "main counter 900 must fail, it printed a code" ;;
    *899*) pass "main counter 900 fails and names the 899 ceiling" ;;
    *) fail "main counter 900 failed without naming the ceiling: $(vc_full main 1.5.0 900)" ;;
esac
case "$(vc_full main 1.5.0 0)" in
    *'|rc=0') fail "main counter 0 must fail" ;;
    *) pass "main counter 0 fails" ;;
esac
case "$(vc_full main 1.5.0 x)" in
    *'|rc=0') fail "a non-numeric counter must fail" ;;
    *) pass "a non-numeric counter fails" ;;
esac

# --- branch / PR artifacts (900-999 band) -----------------------------------
assert_eq "$(vc branch 1.5.0 1)" "150901" "branch run 1 -> 150901"
assert_eq "$(vc branch 1.5.0 268)" "150968" "branch run 268 -> 150968"
assert_eq "$(vc branch 1.5.0 269)" "150969" "branch run 269 -> 150969"
assert_eq "$(vc branch 1.5.0 99)" "150999" "branch run 99 -> 150999 (top of the band)"
assert_eq "$(vc branch 1.5.0 100)" "150900" "branch run 100 wraps -> 150900"
assert_eq "$(vc branch 1.5.0 1234)" "150934" "branch run 1234 -> 150934"
case "$(vc_full branch 1.5.0 0)" in
    *'|rc=0') fail "branch run 0 must fail" ;;
    *) pass "branch run 0 fails" ;;
esac

# --- the ordering the scheme exists to guarantee ----------------------------
# A branch build must sit above its own release and below the next one's first
# release, or a test build outranks an official update.
for v in 1.5.0 1.5.1 1.9.9; do
    rel=$(vc release "$v")
    top=$(vc branch "$v" 99)
    nxt=$((rel + 999 + 1)) # first release of the next VERNUM
    if [ "$rel" -lt "$top" ] && [ "$top" -lt "$nxt" ]; then
        pass "v$v: release $rel < branch band $top < next release $nxt"
    else
        fail "v$v: band out of order (release $rel, band top $top, next $nxt)"
    fi
done
# The old scheme's bug, stated as a test: for v1.5.0, run 268 stamped 150268,
# above that version's release 150001 and above every main code until counter
# 268, so a phone left on that test build was not offered the release. The new
# band keeps every main code for a version below every branch code, and every
# branch code below the next version's release.
maxmain=$(vc main 1.5.0 899)
minbranch=$(vc branch 1.5.0 1)
if [ "$maxmain" -lt "$minbranch" ]; then
    pass "v1.5.0: every main code (<= $maxmain) is below every branch code (>= $minbranch)"
else
    fail "v1.5.0: main code $maxmain reaches into the branch band (min $minbranch)"
fi
if [ "$(vc release 1.5.0)" -lt 150268 ]; then
    pass "the old concatenated branch code 150268 sat above release 150001 (the bug this band removes)"
else
    fail "the old branch code 150268 is not above release 150001; the premise of the fix is wrong"
fi

# --- malformed input --------------------------------------------------------
for bad in '' '1.5' '1' '1.5.0.1' 'v1.5.0' '1.5.x' '1..0' '.5.0'; do
    case "$(vc_full release "$bad")" in
        *'|rc=0') fail "version '$bad' must be refused, it printed a code" ;;
        *) pass "version '$bad' is refused" ;;
    esac
done
case "$(vc_full release 1.5.10)" in
    *'|rc=0') fail "patch 10 must be refused (it would collide with v1.6.0)" ;;
    *) pass "patch 10 is refused: the encoding has one digit" ;;
esac
case "$(vc_full release 1.10.0)" in
    *'|rc=0') fail "minor 10 must be refused (it would collide with v2.0.0)" ;;
    *) pass "minor 10 is refused: the encoding has one digit" ;;
esac
assert_eq "$(vc release 1.5.0)" "150001" "the version parser still works after the refusals"

finish
