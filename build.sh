#!/bin/sh
# SCGKEG build — produces a flashable KernelSU zip at dist/.
#
#   ./build.sh                      build dist/scgkeg-<version>.zip
#   ./build.sh --zip-url URL        also write update.json for that download
#   ./build.sh --update-json URL    override the updateJson URL written to module.prop
#
# The zip is built with module.prop at the archive root, which is what the
# KernelSU installer requires (a wrapper folder makes the install fail with
# "module.prop not found").
set -eu

cd "$(dirname "$0")"

UPDATE_JSON=""
ZIP_URL=""
while [ $# -gt 0 ]; do
    case "$1" in
        --update-json) UPDATE_JSON="${2:-}"; shift 2 ;;
        --zip-url) ZIP_URL="${2:-}"; shift 2 ;;
        *) printf 'Unknown argument: %s\n' "$1" >&2; exit 2 ;;
    esac
done

VERSION=$(sed -n 's/^version=//p' module.prop | head -1)
VERSION_CODE=$(sed -n 's/^versionCode=//p' module.prop | head -1)
MODULE_ID=$(sed -n 's/^id=//p' module.prop | head -1)
[ -n "$VERSION" ] && [ -n "$MODULE_ID" ] || { printf 'module.prop is incomplete\n' >&2; exit 1; }
[ -f webroot/index.html ] || { printf 'webroot/index.html is missing\n' >&2; exit 1; }
# The captive portal tree ships with the module: without the page the server
# has nothing to serve and the arming self-test refuses, and without the CGI
# the register button cannot work. Fail the build rather than ship either.
for portal_file in webroot-portal/index.html webroot-portal/probe.html \
    webroot-portal/generate_204 webroot-portal/gen_204 \
    webroot-portal/hotspot-detect.html webroot-portal/ncsi.txt \
    webroot-portal/connecttest.txt webroot-portal/canonical.html \
    webroot-portal/success.txt webroot-portal/cgi-bin/register \
    webroot-portal/cgi-bin/ping; do
    [ -f "$portal_file" ] || { printf '%s is missing\n' "$portal_file" >&2; exit 1; }
done
for script in post-fs-data.sh service.sh uninstall.sh action.sh; do
    [ -f "$script" ] || { printf '%s is missing\n' "$script" >&2; exit 1; }
done

for script in post-fs-data.sh service.sh uninstall.sh action.sh scripts/*.sh tests/*.sh \
    webroot-portal/cgi-bin/*; do
    sh -n "$script" || { printf 'syntax error in %s\n' "$script" >&2; exit 1; }
done

OUT="dist/${MODULE_ID}-${VERSION}.zip"
STAGE="build/${MODULE_ID}"
rm -rf build
mkdir -p "$STAGE" dist

cp module.prop post-fs-data.sh service.sh uninstall.sh action.sh README.md CHANGELOG.md LICENSE "$STAGE"/
cp -r scripts webroot webroot-portal docs bin "$STAGE"/

if [ -n "$UPDATE_JSON" ]; then
    sed -i "/^updateJson=/d" "$STAGE/module.prop"
    printf 'updateJson=%s\n' "$UPDATE_JSON" >> "$STAGE/module.prop"
fi

find "$STAGE" -type f -name '*.sh' -exec chmod 0755 {} +
find "$STAGE" -type f ! -name '*.sh' -exec chmod 0644 {} +

# A bundled tc ships executable: the generic rule above leaves non-.sh
# files at 0644, which would make the fallback binary unusable (the
# resolver only accepts an executable bin/tc).
if [ -f "$STAGE/bin/tc" ]; then
    chmod 0755 "$STAGE/bin/tc"
fi

# The portal's CGI entry points are not .sh, so the generic rule leaves them
# at 0644 and busybox httpd refuses to run a CGI that is not executable. The
# boot repair would put it right on the next boot, but the portal has to work
# on the boot it was installed, and a zip whose CGI cannot run is a portal
# that fails its own arming self-test for a reason nobody can see.
if [ -d "$STAGE/webroot-portal/cgi-bin" ]; then
    find "$STAGE/webroot-portal/cgi-bin" -type f -exec chmod 0755 {} +
fi

# A bundled tc is only shippable with a checksum record (bin/tc.sha256),
# and the record must match the binary. The same rule is covered by
# tests/test_bundled_tc.sh; this gate stops a bad binary at packaging
# time. Without a sha256sum tool the binary cannot be verified here, so
# the build warns and continues — CI always has the tool, and its test
# step verifies the record.
if [ -f "$STAGE/bin/tc" ]; then
    if [ ! -f "$STAGE/bin/tc.sha256" ]; then
        printf 'bin/tc is present but bin/tc.sha256 is missing: refusing to ship an unverified binary\n' >&2
        exit 1
    fi
    if command -v sha256sum >/dev/null 2>&1; then
        recorded=$(cut -d' ' -f1 "$STAGE/bin/tc.sha256" 2>/dev/null || true)
        actual=$(sha256sum "$STAGE/bin/tc" | cut -d' ' -f1)
        if [ "$actual" != "$recorded" ]; then
            printf 'bin/tc does not match bin/tc.sha256: refusing to ship\n' >&2
            exit 1
        fi
    else
        printf 'warning: sha256sum is not available, bin/tc is not verified at build time\n' >&2
    fi
fi

rm -f "$OUT"
( cd "$STAGE" && zip -r -X -q "../../$OUT" . -x '.*' )

# In-module update checks: KernelSU reads updateJson from module.prop, which
# points at update.json in this repo. Writing it here keeps the version, the
# versionCode and the download URL in one place, so they cannot drift.
if [ -n "$ZIP_URL" ]; then
    cat > update.json <<EOF
{
  "version": "$VERSION",
  "versionCode": $VERSION_CODE,
  "zipUrl": "$ZIP_URL",
  "changelog": "https://raw.githubusercontent.com/geka-instinct/scgkeg/main/CHANGELOG.md"
}
EOF
    printf 'Wrote update.json for %s\n' "$ZIP_URL"
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import json,sys; json.load(open("update.json"))' || { printf 'update.json is not valid JSON\n' >&2; exit 1; }
    fi
fi

printf 'Built %s\n' "$OUT"
printf 'Size: %s bytes\n' "$(wc -c < "$OUT" | tr -d ' ')"
printf 'SHA-256: %s\n' "$(sha256sum "$OUT" | cut -d' ' -f1)"
printf '\nContents:\n'
unzip -l "$OUT" | sed -n '1,40p'
