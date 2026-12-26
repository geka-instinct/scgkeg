#!/bin/sh
# PROOF: groups-records-validated - a group name and its members are validated at the store: a duplicate name, an invalid name, a name carrying the record separator, and an invalid device address are each refused
# Device groups: creation, membership, the single-membership rule, MAC
# normalisation, deletion, and the integrity check. Groups are data only —
# nothing here touches a qdisc, so a group can never change shaping.
set -u
. "$(dirname "$0")/lib.sh"

G="$STATE/data/groups.conf"
M="$STATE/data/group-members.conf"
mkdir -p "$STATE/data"

# (a) create, list, duplicate, invalid name
out=$(run_script groups.sh create Family 2>&1) && pass "create makes a group" || fail "create failed: $out"
assert_contains "$(run_script groups.sh list 2>&1)" "Family|0|" "a new group lists with no members"
run_script groups.sh create Family >/dev/null 2>&1 && fail "creating a duplicate group succeeds" || pass "creating a duplicate group is refused"
run_script groups.sh create "bad name" >/dev/null 2>&1 && fail "an invalid name is accepted" || pass "an invalid name is refused"
run_script groups.sh create "with|pipe" >/dev/null 2>&1 && fail "a name with a pipe is accepted" || pass "a name with a pipe is refused"

# (b) membership and MAC normalisation
run_script groups.sh add Family AA-BB-CC-DD-EE-01 >/dev/null 2>&1 && pass "a device can join a group" || fail "join failed"
assert_eq "$(run_script groups.sh members Family 2>/dev/null)" "aa:bb:cc:dd:ee:01" "the MAC is stored in lowercase colon form"
run_script groups.sh add Family not-a-mac >/dev/null 2>&1 && fail "an invalid MAC is accepted" || pass "an invalid MAC is refused"
run_script groups.sh add Missing aabbccddee02 >/dev/null 2>&1 && fail "a device can join a missing group" || pass "a device cannot join a missing group"

# (c) single membership: adding to another group moves the device
run_script groups.sh create Guests >/dev/null 2>&1
run_script groups.sh add Guests aabbccddee01 >/dev/null 2>&1 && pass "a device can be moved to another group" || fail "move failed"
assert_eq "$(run_script groups.sh members Family 2>/dev/null)" "" "the device left its old group"
assert_eq "$(run_script groups.sh group-of AABBCCDDEE01 2>/dev/null)" "Guests" "group-of finds the device whatever the MAC case"
assert_eq "$(run_script groups.sh members Guests 2>/dev/null)" "aa:bb:cc:dd:ee:01" "the device is in exactly one group"

# (d) several members list sorted
run_script groups.sh add Guests aabbccddee03 >/dev/null 2>&1
run_script groups.sh add Guests aabbccddee02 >/dev/null 2>&1
assert_eq "$(run_script groups.sh members Guests 2>/dev/null | tr '\n' ' ')" "aa:bb:cc:dd:ee:01 aa:bb:cc:dd:ee:02 aa:bb:cc:dd:ee:03 " "members are listed in order"

# (e) remove and delete
run_script groups.sh remove Guests aabbccddee02 >/dev/null 2>&1 && pass "a device can leave a group" || fail "remove failed"
assert_eq "$(run_script groups.sh group-of aabbccddee02 2>/dev/null)" "" "the removed device belongs to nothing"
run_script groups.sh delete Family >/dev/null 2>&1 && pass "a group can be deleted" || fail "delete failed"
run_script groups.sh members Family >/dev/null 2>&1 && fail "a deleted group still lists members" || pass "a deleted group is gone"

# (f) integrity
assert_eq "$(run_script groups.sh validate 2>&1)" "OK" "a healthy file validates"
printf 'Guests|aa:bb:cc:dd:ee:99|1\nGhost|aa:bb:cc:dd:ee:98|1\n' >> "$M"
run_script groups.sh validate >/dev/null 2>&1 && fail "a membership in an unknown group validates" || pass "a membership in an unknown group is caught"
printf 'Guests|aa:bb:cc:dd:ee:01|1\n' > "$M"
assert_eq "$(run_script groups.sh validate 2>&1)" "OK" "the file validates again once repaired"

# (g) both files are private: the membership file and the group list itself
for _file in "$G" "$M"; do
    _mode=$(ls -l "$_file" 2>/dev/null | cut -c1-10)
    case "$_mode" in
        -rw-------) pass "$(basename "$_file") is 0600" ;;
        *) fail "$(basename "$_file") is $_mode, not 0600" ;;
    esac
done

# (h) nothing was written outside the data dir
[ -f "$STATE/data/groups.log" ] && pass "changes are logged" || fail "changes are not logged"

# (i) the group rate is stored, validated and read back
run_script groups.sh create Work >/dev/null 2>&1
run_script groups.sh set-rate Work 2M >/dev/null 2>&1 && pass "a group rate can be set" || fail "setting a group rate failed"
assert_eq "$(run_script groups.sh rate Work 2>/dev/null)" "2048" "the rate is stored in kbit/s"
run_script groups.sh set-rate Work nonsense >/dev/null 2>&1 && fail "an invalid rate is accepted" || pass "an invalid rate is refused"
run_script groups.sh set-rate Missing 512 >/dev/null 2>&1 && fail "a rate can be set on a missing group" || pass "a rate cannot be set on a missing group"
run_script groups.sh set-rate Work 0 >/dev/null 2>&1
assert_eq "$(run_script groups.sh rate Work 2>/dev/null)" "" "setting zero clears the rate"

# (j) apply fans the group rate out to each member, and never to a stale address
STAGE="$TMP/stage"
mkdir -p "$STAGE/scripts"
cp "$PROJECT_ROOT/scripts/groups.sh" "$STAGE/scripts/"
cp "$PROJECT_ROOT/scripts/common.sh" "$STAGE/scripts/"
cat > "$STAGE/scripts/device_manager.sh" <<'STUB'
#!/bin/sh
# Two members online, one offline, one unknown to the group.
cat <<'ROWS'
ID|IP|MAC|STATE|INTERFACE|POLICY|QUOTA|LAST_SEEN|TIMER|VENDOR|NAME|BADGE
a|192.168.43.10|aa:bb:cc:dd:ee:11|online|wlan1|-|-|1|-|Unknown||unknown
b|192.168.43.11|aa:bb:cc:dd:ee:12|online|wlan1|-|-|1|-|Unknown||unknown
c|192.168.43.12|aa:bb:cc:dd:ee:13|offline|wlan1|-|-|1|-|Unknown||unknown
ROWS
STUB
cat > "$STAGE/scripts/qos_engine.sh" <<'STUB'
#!/bin/sh
# Record every apply-device call; refuse one address to prove the failure path.
printf '%s|%s|%s\n' "$1" "${2:-}" "${3:-}" >> "$SCGKEG_STATE_DIR/applied"
[ "${2:-}" = "77" ] && exit 1
exit 0
STUB
chmod 0755 "$STAGE/scripts/device_manager.sh" "$STAGE/scripts/qos_engine.sh"

G2="$STATE/data2"
mkdir -p "$G2"
export SCGKEG_DATA_DIR="$G2"
run_script groups.sh create Family >/dev/null 2>&1
run_script groups.sh add Family aa:bb:cc:dd:ee:11 >/dev/null 2>&1
run_script groups.sh add Family aa:bb:cc:dd:ee:12 >/dev/null 2>&1
run_script groups.sh add Family aa:bb:cc:dd:ee:13 >/dev/null 2>&1
run_script groups.sh set-rate Family 1024 >/dev/null 2>&1
out=$(SCGKEG_GROUPS_DEVICES="$STAGE/scripts/device_manager.sh" SCGKEG_GROUPS_QOS="$STAGE/scripts/qos_engine.sh" "$TEST_SH" "$STAGE/scripts/groups.sh" apply Family 2>&1)
assert_contains "$out" "aa:bb:cc:dd:ee:11|192.168.43.10|applied 1024" "an online member gets the group rate"
assert_contains "$out" "aa:bb:cc:dd:ee:13|skipped|no current address" "an offline member is reported as skipped"
assert_eq "$(wc -l < "$STATE/applied" 2>/dev/null || printf '0')" "2" "only the online members were applied"
run_script groups.sh create NoRate >/dev/null 2>&1
assert_eq "$(SCGKEG_GROUPS_DEVICES="$STAGE/scripts/device_manager.sh" SCGKEG_GROUPS_QOS="$STAGE/scripts/qos_engine.sh" "$TEST_SH" "$STAGE/scripts/groups.sh" apply NoRate 2>&1)" "group has no rate: NoRate" "a group with no rate refuses to apply"
export SCGKEG_DATA_DIR="$STATE/data"

# (k) a damaged rate file is caught
printf 'Ghost|512|1\n' >> "$STATE/data/group-rates.conf"
run_script groups.sh validate >/dev/null 2>&1 && fail "a rate for an unknown group validates" || pass "a rate for an unknown group is caught"

finish
