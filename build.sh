#!/bin/sh
# SCGKEG build — produces a flashable KernelSU zip at dist/.
#
#   ./build.sh                      build dist/scgkeg-<version>.zip
#   ./build.sh --update-json URL    also set module.prop updateJson to URL
#
# The zip is built with module.prop at the archive root, which is what the
# KernelSU installer requires (a wrapper folder makes the install fail with
# "module.prop not found").
set -eu

cd "$(dirname "$0")"

UPDATE_JSON=""
while [ $# -gt 0 ]; do
    case "$1" in
        --update-json) UPDATE_JSON="${2:-}"; shift 2 ;;
        *) printf 'Unknown argument: %s\n' "$1" >&2; exit 2 ;;
    esac
done

VERSION=$(sed -n 's/^version=//p' module.prop | head -1)
MODULE_ID=$(sed -n 's/^id=//p' module.prop | head -1)
[ -n "$VERSION" ] && [ -n "$MODULE_ID" ] || { printf 'module.prop is incomplete\n' >&2; exit 1; }
[ -f webroot/index.html ] || { printf 'webroot/index.html is missing\n' >&2; exit 1; }
for script in post-fs-data.sh service.sh uninstall.sh action.sh; do
    [ -f "$script" ] || { printf '%s is missing\n' "$script" >&2; exit 1; }
done

for script in post-fs-data.sh service.sh uninstall.sh action.sh scripts/*.sh tests/*.sh; do
    sh -n "$script" || { printf 'syntax error in %s\n' "$script" >&2; exit 1; }
done

OUT="dist/${MODULE_ID}-${VERSION}.zip"
STAGE="build/${MODULE_ID}"
rm -rf build
mkdir -p "$STAGE" dist

cp module.prop post-fs-data.sh service.sh uninstall.sh action.sh README.md CHANGELOG.md LICENSE "$STAGE"/
cp -r scripts webroot docs bin "$STAGE"/

if [ -n "$UPDATE_JSON" ]; then
    sed -i "/^updateJson=/d" "$STAGE/module.prop"
    printf 'updateJson=%s\n' "$UPDATE_JSON" >> "$STAGE/module.prop"
fi

find "$STAGE" -type f -name '*.sh' -exec chmod 0755 {} +
find "$STAGE" -type f ! -name '*.sh' -exec chmod 0644 {} +

rm -f "$OUT"
( cd "$STAGE" && zip -r -X -q "../../$OUT" . -x '.*' )

printf 'Built %s\n' "$OUT"
printf 'Size: %s bytes\n' "$(wc -c < "$OUT" | tr -d ' ')"
printf 'SHA-256: %s\n' "$(sha256sum "$OUT" | cut -d' ' -f1)"
printf '\nContents:\n'
unzip -l "$OUT" | sed -n '1,40p'
