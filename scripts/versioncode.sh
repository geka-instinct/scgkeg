#!/system/bin/sh
# SCGKEG — versionCode arithmetic, in one place so it can be tested.
#
# The numbering has one job: a phone must always be offered the next official
# build. KernelSU only offers an update whose versionCode is higher than the
# one installed, so the order has to hold by construction, not by care.
#
#   VERNUM = major*100 + minor*10 + patch        (v1.5.1 -> 151)
#
#   release <version>             VERNUM*1000 + 1              code a bump commits
#   main    <version> <counter>   VERNUM*1000 + counter        main-branch artifact
#   branch  <version> <run>       VERNUM*1000 + 900 + run%100  branch/PR artifact
#
# The branch band (900-999) sits above that version's own release and below the
# next version's first release, (VERNUM+1)*1000 + 1, so a test build can never
# outrank an official one.
#
# The scheme this replaced concatenated the version with the run number
# ("150" + 268 = 150268). That outranked every code the counter could produce
# until v15.0.3, so a phone left on a test build would never be offered an
# official update again. It reached a real device before anyone noticed, which
# is why this lives in a script with a test instead of inside the workflow YAML.
#
# Exit 0 prints the code on stdout. Any bad input exits 1 with a message on
# stderr: a wrong code that looks plausible is worse than a failed build.

set -u

die() {
    printf 'versioncode.sh: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat >&2 <<'EOF'
usage:
  versioncode.sh release <version>             code a release bump commits
  versioncode.sh main    <version> <counter>   main-branch artifact code
  versioncode.sh branch  <version> <run>       branch/PR artifact code
EOF
    exit 2
}

# digits only, non-empty
is_uint() {
    case "${1:-}" in
        '' | *[!0-9]*) return 1 ;;
    esac
    return 0
}

vernum() {
    _v="${1:-}"
    case "$_v" in
        '' | *[!0-9.]*) die "version '$_v' is not three numeric fields (expected X.Y.Z)" ;;
    esac
    _major=${_v%%.*}
    _rest=${_v#*.}
    [ "$_rest" != "$_v" ] || die "version '$_v' is not three numeric fields (expected X.Y.Z)"
    _minor=${_rest%%.*}
    _patch=${_rest#*.}
    [ "$_patch" != "$_rest" ] || die "version '$_v' is not three numeric fields (expected X.Y.Z)"
    case "$_patch" in
        *.*) die "version '$_v' is not three numeric fields (expected X.Y.Z)" ;;
    esac
    is_uint "$_major" || die "version '$_v' has a non-numeric major"
    is_uint "$_minor" || die "version '$_v' has a non-numeric minor"
    is_uint "$_patch" || die "version '$_v' has a non-numeric patch"
    # The encoding gives minor and patch one decimal digit each; a two-digit
    # field would silently collide with the next one up (v1.5.10 == v1.6.0).
    [ "$_minor" -le 9 ] || die "minor '$_minor' needs two digits: the VERNUM encoding has room for one"
    [ "$_patch" -le 9 ] || die "patch '$_patch' needs two digits: the VERNUM encoding has room for one"
    printf '%s\n' "$((_major * 100 + _minor * 10 + _patch))"
}

cmd="${1:-}"
[ "$#" -ge 1 ] || usage
shift || true

case "$cmd" in
    release)
        [ "$#" -eq 1 ] || usage
        V=$(vernum "$1") || exit 1
        printf '%s\n' "$((V * 1000 + 1))"
        ;;
    main)
        [ "$#" -eq 2 ] || usage
        V=$(vernum "$1") || exit 1
        is_uint "$2" || die "counter '$2' is not a number"
        [ "$2" -ge 1 ] || die "counter must start at 1"
        [ "$2" -le 899 ] || die "artifact counter $2 exceeds 899: the 900-999 band is reserved for non-main builds"
        printf '%s\n' "$((V * 1000 + $2))"
        ;;
    branch)
        [ "$#" -eq 2 ] || usage
        V=$(vernum "$1") || exit 1
        is_uint "$2" || die "run number '$2' is not a number"
        [ "$2" -ge 1 ] || die "run number must be at least 1"
        printf '%s\n' "$((V * 1000 + 900 + ($2 % 100)))"
        ;;
    -h | --help | help)
        usage
        ;;
    *)
        usage
        ;;
esac
