#!/bin/sh
# Renaming a device from its page: the field starts empty, the current name is
# only a placeholder, and saving re-reads the row instead of assuming it worked.
set -u
. "$(dirname "$0")/lib.sh"

UI="$PROJECT_ROOT/webroot/js/ui.js"
API="$PROJECT_ROOT/webroot/js/api.js"

for control in deviceNameInput deviceNameSave deviceNameClear; do
    grep -q "$control" "$UI" \
        && pass "the device page builds $control" || fail "the device page has no $control"
done

grep -q 'api.deviceName(record.mac, value)' "$UI" \
    && pass "saving calls the backend with the device's MAC" \
    || fail "saving does not call the backend with the MAC"
grep -q 'async deviceName(mac, name)' "$API" \
    && pass "the bridge has a deviceName call" || fail "the bridge has no deviceName call"
grep -q '"device_manager.sh", \["name", assertMAC(mac)' "$API" \
    && pass "the bridge validates the MAC before naming" || fail "the bridge sends the MAC unvalidated"

# Pre-filling the field would turn one tap on Save into storing the DHCP
# hostname as if the owner had chosen it. The current name is a placeholder.
grep -q 'nameInput.placeholder = record.name' "$UI" \
    && pass "the current name is a placeholder, not a value" || fail "the current name is not shown as a placeholder"
grep -q 'nameInput.value = record.name' "$UI" \
    && fail "the field is pre-filled with the current name" || pass "the field starts empty"

# Saving re-reads the row: the page must show what the backend stored, not
# what was typed.
line=$(grep -n 'const rename = async (value)' "$UI" | head -1 | cut -d: -f1)
if [ -n "$line" ]; then
    slice=$(sed -n "${line},$((line + 16))p" "$UI")
    printf '%s\n' "$slice" | grep -q 'await refreshDeviceDetail()' \
        && pass "a saved name is read back from the backend" || fail "the page does not re-read after saving"
    printf '%s\n' "$slice" | grep -q 'dataset.armed' \
        && fail "renaming arms like a limit change" || pass "renaming does not arm, because it changes no limit"
else
    fail "the rename handler is missing"
fi

# Clearing sends an empty name, which is what the backend reads as "clear".
grep -q 'rename("")' "$UI" \
    && pass "clearing sends an empty name" || fail "clearing does not send an empty name"

for lang in en ar; do
    for key in device.nameLabel device.namePlaceholder device.nameSave device.nameClear \
               device.nameHint device.nameSaved; do
        grep -q "\"$key\"" "$PROJECT_ROOT/webroot/js/lang/$lang.js" \
            && pass "$lang carries $key" || fail "$lang has no $key"
    done
done

# The hint must say where the name lives, because that is the promise the
# script keeps: a refresh cannot take it away.
grep -q 'beside the device record' "$PROJECT_ROOT/webroot/js/lang/en.js" \
    && pass "the hint says where the name is kept" || fail "the hint does not say where the name lives"

finish
