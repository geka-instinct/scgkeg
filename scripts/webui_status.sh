#!/system/bin/sh
# SCGKEG — WebUI startup bundle (read-only)
# Author: GEKA (@GEKA_EP)
# Channel: https://t.me/SCGKEG
#
# The WebUI's first paint used to cost one root exec per read, sixteen on a
# cold load. Each exec is a fresh su, and the bridge's exec() blocks the page's
# JavaScript while it runs, which is the long hang when the page opens. This
# script answers every startup read in ONE root call. It is read-only: no
# section applies, removes or writes anything.
#
# Framing contract (parsed by webroot/js/api.js, pinned by
# tests/test_webui_status.sh):
#
#   @@S <name> <status> <bytes>\n<payload bytes>\n
#
# The byte count is authoritative, so a payload may itself contain the marker
# text and the parse still holds. <status> is that section's own exit code; 3
# means skipped (the bundle budget ran out, or a read it depends on failed) and
# 124 means it overran its own budget. Nothing here aborts on a failing
# section: one broken read must cost one panel, never the page.
#
# Sections: meta, iface, capabilities, qos, devices, timers, kernel, offload,
# connectivity, settings.
#
# Budgets: SCGKEG_WEBUI_SECTION_TIMEOUT (default 6s per read) and
# SCGKEG_WEBUI_BUNDLE_TIMEOUT (default 20s for the whole bundle). The per-read
# budget is what keeps a hung read from taking the first paint with it; the
# bundle budget is what keeps the whole call from outlasting what the page
# could afford before.

set -u

case "$0" in
    */*) MODDIR=${0%/*} ;;
    *) MODDIR=. ;;
esac
case "$MODDIR" in
    */*) ROOTDIR=${MODDIR%/*} ;;
    *) ROOTDIR=. ;;
esac
[ -n "${ROOTDIR:-}" ] || ROOTDIR=.
SCRIPTS="$ROOTDIR/scripts"
# The shell the reads run under: the device's own by default, overridable so
# the suite can exercise this script on a host that has no /system/bin/sh.
SH=${SCGKEG_SH:-/system/bin/sh}

SECTION_TIMEOUT=${SCGKEG_WEBUI_SECTION_TIMEOUT:-6}
BUNDLE_TIMEOUT=${SCGKEG_WEBUI_BUNDLE_TIMEOUT:-20}
# The watchdog tick: a tenth of a second where the platform allows it, so a
# fast read costs nothing and a hung one is caught promptly. Counting is done
# in ticks so the budgets stay in whole seconds.
if sleep 0.2 2>/dev/null; then
    TICK=0.2
    PER_SEC=5
else
    TICK=1
    PER_SEC=1
fi
ELAPSED_TICKS=0

WORK=$(mktemp -d 2>/dev/null || true)
if [ -z "${WORK:-}" ]; then
    WORK="/data/local/tmp/scgkeg-webui-$$"
    mkdir -p "$WORK" 2>/dev/null || WORK=/data/local/tmp
fi
cleanup() { rm -rf "$WORK" 2>/dev/null; }
trap cleanup EXIT INT TERM

# The state root, resolved the same way the page and the shell side resolve it:
# the first manager root that has a service log, else the KernelSU default.
STATE_ROOT=""
for _root in /data/adb/ksu/scgkeg /data/adb/ap/scgkeg /data/adb/magisk/scgkeg; do
    if [ -f "$_root/log/service.log" ]; then
        STATE_ROOT="$_root"
        break
    fi
done
[ -n "$STATE_ROOT" ] || STATE_ROOT=/data/adb/ksu/scgkeg

case "$STATE_ROOT" in
    /data/adb/ap/*) MANAGER=APatch ;;
    /data/adb/magisk/*) MANAGER=Magisk ;;
    *) MANAGER=KernelSU ;;
esac

# emit <name> <status> <file>: one framed section.
emit() {
    _name=$1
    _status=$2
    _file=$3
    # wc pads its count with spaces; word splitting strips them without
    # needing a bare `tr` in a pipe (the portability suite forbids one).
    _bytes=$(wc -c < "$_file" 2>/dev/null)
    set -- $_bytes
    _bytes=${1:-0}
    printf '@@S %s %s %s\n' "$_name" "$_status" "$_bytes"
    cat "$_file" 2>/dev/null
    printf '\n'
}

# capture <name> <command...>: run one read into $WORK/<name>.out with its own
# budget, leaving its exit code in CAP_STATUS. A read that overruns is killed
# and reports 124; a read the bundle no longer has time for reports 3.
capture() {
    _name=$1
    shift
    _out="$WORK/$_name.out"
    : > "$_out"
    if [ "$ELAPSED_TICKS" -ge "$((BUNDLE_TIMEOUT * PER_SEC))" ]; then
        CAP_STATUS=3
        return 3
    fi
    "$@" > "$_out" 2>&1 &
    _pid=$!
    _waited=0
    while kill -0 "$_pid" 2>/dev/null; do
        if [ "$_waited" -ge "$((SECTION_TIMEOUT * PER_SEC))" ] || [ "$ELAPSED_TICKS" -ge "$((BUNDLE_TIMEOUT * PER_SEC))" ]; then
            kill "$_pid" 2>/dev/null
            wait "$_pid" 2>/dev/null
            ELAPSED_TICKS=$((ELAPSED_TICKS + _waited))
            CAP_STATUS=124
            return 124
        fi
        sleep "$TICK"
        _waited=$((_waited + 1))
    done
    wait "$_pid" 2>/dev/null
    CAP_STATUS=$?
    ELAPSED_TICKS=$((ELAPSED_TICKS + _waited))
    return "$CAP_STATUS"
}

# --- meta: what the page needs so it never probes for these again ----------
: > "$WORK/meta.out"
printf 'state_root=%s\n' "$STATE_ROOT" >> "$WORK/meta.out"
printf 'module_dir=%s\n' "$ROOTDIR" >> "$WORK/meta.out"
printf 'manager=%s\n' "$MANAGER" >> "$WORK/meta.out"
emit meta 0 "$WORK/meta.out"

# --- iface: the supervisor's cached interface, detect only as the fallback --
capture iface "$SH" "$SCRIPTS/hotspot.sh" active
if [ "$CAP_STATUS" -eq 0 ] && [ ! -s "$WORK/iface.out" ]; then
    capture iface "$SH" "$SCRIPTS/hotspot.sh" detect
fi
IFACE=$(sed -n '1{s/[[:space:]]//g;p;}' "$WORK/iface.out" 2>/dev/null)
emit iface "$CAP_STATUS" "$WORK/iface.out"

# --- the rest, in the order the page asks for them ------------------------
capture capabilities "$SH" "$SCRIPTS/qos_engine.sh" capabilities
emit capabilities "$CAP_STATUS" "$WORK/capabilities.out"

capture qos "$SH" "$SCRIPTS/qos_engine.sh" status
emit qos "$CAP_STATUS" "$WORK/qos.out"

capture devices "$SH" "$SCRIPTS/device_manager.sh" list
emit devices "$CAP_STATUS" "$WORK/devices.out"

# portal: the gate's state, who is registered, and who is connected but not
# registered. The last part is the one that matters when something looks
# wrong: a client held at the gate that never pressed the button is neither a
# failure nor a normal device, and the page has to be able to say so.
: > "$WORK/portal.out"
PORTAL_STATUS=0
capture "portal-state" "$SH" "$SCRIPTS/portal.sh" status
[ "$CAP_STATUS" -eq 0 ] || PORTAL_STATUS=$CAP_STATUS
if [ -s "$WORK/portal-state.out" ]; then
    cat "$WORK/portal-state.out" >> "$WORK/portal.out" 2>/dev/null || true
fi
capture "portal-registered" "$SH" "$SCRIPTS/portal.sh" list
[ "$CAP_STATUS" -eq 0 ] || PORTAL_STATUS=$CAP_STATUS
if [ -s "$WORK/portal-registered.out" ]; then
    awk -F'|' 'NF >= 5 { print "client|" tolower($1) "|" $2 "|" $3 "|" $4 "|" $5 }' \
        "$WORK/portal-registered.out" >> "$WORK/portal.out" 2>/dev/null || true
fi
capture "portal-pending" "$SH" "$SCRIPTS/portal.sh" pending
[ "$CAP_STATUS" -eq 0 ] || PORTAL_STATUS=$CAP_STATUS
if [ -s "$WORK/portal-pending.out" ]; then
    awk -F'|' 'NF >= 3 { print "pending|" tolower($1) "|" $2 "|" $3 }' \
        "$WORK/portal-pending.out" >> "$WORK/portal.out" 2>/dev/null || true
fi
emit portal "$PORTAL_STATUS" "$WORK/portal.out"

capture timers "$SH" "$SCRIPTS/timers.sh" list
emit timers "$CAP_STATUS" "$WORK/timers.out"

# kernel state is per interface: with no interface there is nothing to read,
# and saying so is not the same as failing.
if [ -n "$IFACE" ]; then
    capture kernel "$SH" "$SCRIPTS/qos_engine.sh" kernel-state "$IFACE"
    emit kernel "$CAP_STATUS" "$WORK/kernel.out"
else
    : > "$WORK/kernel.out"
    emit kernel 3 "$WORK/kernel.out"
fi

# offload answers with its exit code alone (0 = a restart is needed, 1 = not),
# so the status is the answer here, not an error.
capture offload "$SH" "$SCRIPTS/offload.sh" restart-needed
emit offload "$CAP_STATUS" "$WORK/offload.out"

capture connectivity "$SH" "$SCRIPTS/connectivity.sh" test
emit connectivity "$CAP_STATUS" "$WORK/connectivity.out"

# settings: all module settings exposed by the page, in one section. Reading
# the settings file once avoids six separate database shell startups. A
# missing key is empty, so the controller applies the documented default.
: > "$WORK/settings.out"
capture settings-database "$SH" "$SCRIPTS/database.sh" list settings
SETTINGS_STATUS=$CAP_STATUS
awk -F= '
    function value(    result) {
        result = substr($0, index($0, "=") + 1)
        sub(/\r$/, "", result)
        return result
    }
    $1 == "interval" && !seen["interval"] { interval = value(); seen["interval"] = 1 }
    $1 == "allow_replace_foreign" && !seen["allow_replace_foreign"] { allow_replace_foreign = value(); seen["allow_replace_foreign"] = 1 }
    $1 == "manage_offload" && !seen["manage_offload"] { manage_offload = value(); seen["manage_offload"] = 1 }
    $1 == "strict_dual_stack" && !seen["strict_dual_stack"] { strict_dual_stack = value(); seen["strict_dual_stack"] = 1 }
    $1 == "rollback_auto" && !seen["rollback_auto"] { rollback_auto = value(); seen["rollback_auto"] = 1 }
    $1 == "portal_registration_days" && !seen["portal_registration_days"] { portal_registration_days = value(); seen["portal_registration_days"] = 1 }
    END {
        printf "interval=%s\n", interval
        printf "allow_replace_foreign=%s\n", allow_replace_foreign
        printf "manage_offload=%s\n", manage_offload
        printf "strict_dual_stack=%s\n", strict_dual_stack
        printf "rollback_auto=%s\n", rollback_auto
        printf "portal_registration_days=%s\n", portal_registration_days
    }
' "$WORK/settings-database.out" > "$WORK/settings.out"
emit settings "$SETTINGS_STATUS" "$WORK/settings.out"

exit 0
