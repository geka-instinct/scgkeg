#!/system/bin/sh
# SCGKEG — async jobs for the WebUI
# Author: GEKA (@GEKA_EP)
# Channel: https://t.me/SCGKEG
#
# Commands:
#   start <id> <script> [args...]   start a backend command in the background
#   status <id>                      print status|exit-code, then its output
#   forget <id>                      remove a finished job
#   _run <jobdir> <script> [args...] (internal) run one job, record the result
#
# Why this exists: the KernelSU WebUI bridge runs a command and waits for it,
# and in its synchronous shape the whole page is frozen until the command
# returns. A limit apply is slow — the state lock (up to 20 s while the
# supervisor holds it), several tc calls, then a dashboard refresh that runs
# a full hotspot detect and a device-list refresh — so one tap froze the
# screen for 10-15 s. `start` returns in milliseconds: the command runs in
# the background (nohup, output to files, never the bridge pipe) and the
# WebUI polls `status`, which is one `cat` of a small file. The poll is
# cheap enough to run every second while a countdown keeps ticking.
#
# Jobs never take the state lock themselves; the backend command they run
# takes it exactly as it would from a hand-run shell. A job id is
# alphanumeric, dash and underscore only, so it can never escape its
# directory. The target script must be on the allowlist, the same list the
# WebUI client enforces; the check here is authoritative.

case "$0" in
    */*) MODDIR=${0%/*} ;;
    *) MODDIR=. ;;
esac
# ${MODDIR%/*} leaves a bare "scripts" unchanged when the script is invoked
# with a relative path, so handle both shapes explicitly.
case "$MODDIR" in
    */*) ROOTDIR=${MODDIR%/*} ;;
    *) ROOTDIR=. ;;
esac
[ -n "$ROOTDIR" ] || ROOTDIR=.
SCGKEG_ROOT="$ROOTDIR"
export SCGKEG_ROOT

COMMON="$ROOTDIR/scripts/common.sh"
if [ ! -f "$COMMON" ]; then
    printf 'webui_job.sh: common.sh is missing\n' >&2
    exit 1
fi
# shellcheck disable=SC1090
. "$COMMON" || exit 1
scgkeg_init_state || exit 1

JOBS_DIR="$SCGKEG_RUN_DIR/webui-jobs"
ALLOWED_SCRIPTS="backup.sh hotspot.sh qos_engine.sh device_manager.sh timers.sh proof.sh offload.sh analytics.sh database.sh doctor.sh diag_export.sh quotas.sh portal.sh groups.sh audit.sh schedules.sh schedule_tick.sh reports.sh transfer.sh coverage.sh fairshare.sh"

valid_id() {
    case "${1:-}" in
        '') return 1 ;;
        *[!A-Za-z0-9_-]*) return 1 ;;
    esac
    [ "${#1}" -le 32 ] || return 1
    return 0
}

script_allowed() {
    case " $ALLOWED_SCRIPTS " in
        *" ${1:-} "*) return 0 ;;
    esac
    return 1
}

# A script can be allowed and still not accept arbitrary arguments: the
# browser chooses them, so anything that changes state is checked by shape
# here rather than trusted. portal.sh is the first allowed script with a verb,
# so it is the first to need a validator. Adding a state-changing verb to it
# without adding it here makes the bridge refuse it, which is the safe
# direction to fail.
args_allowed() {
    _aa_script="${1:-}"
    shift || true
    case "$_aa_script" in
        portal.sh)
            case "${1:-}" in
                list | status | pending | trial-report | trial-evidence | method | reply) [ "$#" -eq 1 ] ;;
                enable | disable) [ "$#" -eq 1 ] ;;
                unregister | delete) [ "$#" -eq 2 ] && scgkeg_valid_mac "${2:-}" ;;
                trial)
                    [ "$#" -ge 2 ] && [ "$#" -le 3 ] && scgkeg_valid_mac "${2:-}" &&
                    case "${3:-redirect}" in
                        redirect | dnat-gateway | dnat-loopback | redirect-altport | redirect-all | probe | probe-ips | all-http-redirect) true ;;
                        *) false ;;
                    esac
                    ;;
                method-set)
                    [ "$#" -eq 2 ] &&
                    case "${2:-}" in
                        redirect | dnat-gateway | dnat-loopback | redirect-altport | redirect-all | probe | probe-ips | all-http-redirect) true ;;
                        *) false ;;
                    esac
                    ;;
                reply-set)
                    [ "$#" -eq 2 ] &&
                    case "${2:-}" in
                        200 | 302) true ;;
                        *) false ;;
                    esac
                    ;;
                trial-stop) [ "$#" -eq 1 ] ;;
                *) return 1 ;;
            esac
            ;;
        *) return 0 ;;
    esac
}

# Finished jobs older than an hour are dropped, so the run directory does not
# grow without bound. Only finished jobs are pruned, and a missing -mmin
# (some find builds) simply means nothing is pruned.
prune_jobs() {
    [ -d "$JOBS_DIR" ] || return 0
    for dir in "$JOBS_DIR"/*/; do
        [ -d "$dir" ] || continue
        [ -f "$dir/status" ] || continue
        [ "$(cat "$dir/status" 2>/dev/null)" = "done" ] || continue
        if [ -n "$(find "$dir" -maxdepth 0 -mmin +60 2>/dev/null)" ]; then
            "$SCGKEG_RM" -rf "$dir" 2>/dev/null || true
        fi
    done
    return 0
}

# Runs inside the background launcher: execute the command, record its exit
# code, then mark the job done. Output goes to files, never to the bridge.
run_job() {
    job="$1"
    script="$2"
    shift 2
    trap '' HUP
    # Everything launched from the WebUI is tagged in the audit trail, so a
    # change made by a tap is distinguishable from one made on the command
    # line at the same second.
    SCGKEG_AUDIT_SOURCE=webui "$SCGKEG_SH" "$script" "$@" >"$job/out" 2>"$job/err" < /dev/null
    code=$?
    printf '%s\n' "$code" > "$job/code" 2>/dev/null || true
    printf 'done\n' > "$job/status" 2>/dev/null || true
    return 0
}

start_job() {
    id="$1"
    script="$2"
    shift 2
    valid_id "$id" || { printf 'webui_job.sh: invalid job id\n' >&2; return 2; }
    script_allowed "$script" || { printf 'webui_job.sh: unsupported backend script: %s\n' "$script" >&2; return 2; }
    args_allowed "$script" "$@" || { printf 'webui_job.sh: unsupported arguments for %s\n' "$script" >&2; return 2; }
    "$SCGKEG_MKDIR" -p "$JOBS_DIR" 2>/dev/null || return 1
    job="$JOBS_DIR/$id"
    "$SCGKEG_RM" -rf "$job" 2>/dev/null || true
    "$SCGKEG_MKDIR" -p "$job" 2>/dev/null || return 1
    printf 'running\n' > "$job/status" 2>/dev/null || return 1
    printf '0\n' > "$job/code" 2>/dev/null || true
    : > "$job/out" 2>/dev/null || true
    : > "$job/err" 2>/dev/null || true
    prune_jobs || true
    # nohup keeps the job alive when the bridge exec that started it returns
    # (and its parent is reaped); without it the plain background subshell
    # still survives as long as its fds stay off the bridge pipe, which the
    # redirections above guarantee.
    self="$ROOTDIR/scripts/webui_job.sh"
    if command -v nohup >/dev/null 2>&1; then
        nohup "$SCGKEG_SH" "$self" _run "$job" "$ROOTDIR/scripts/$script" "$@" >/dev/null 2>&1 < /dev/null &
    else
        "$SCGKEG_SH" "$self" _run "$job" "$ROOTDIR/scripts/$script" "$@" >/dev/null 2>&1 < /dev/null &
    fi
    printf '%s\n' "$id"
    return 0
}

status_job() {
    id="${1:-}"
    valid_id "$id" || { printf 'unknown job\n' >&2; return 2; }
    job="$JOBS_DIR/$id"
    [ -f "$job/status" ] || { printf 'unknown job\n' >&2; return 2; }
    st=$("$SCGKEG_CAT" "$job/status" 2>/dev/null || printf 'running')
    code=$("$SCGKEG_CAT" "$job/code" 2>/dev/null || printf '0')
    printf '%s|%s\n' "$st" "$code"
    "$SCGKEG_CAT" "$job/out" 2>/dev/null || true
    if [ -s "$job/err" ]; then
        printf -- '--- stderr ---\n'
        "$SCGKEG_CAT" "$job/err" 2>/dev/null || true
    fi
    return 0
}

forget_job() {
    id="${1:-}"
    valid_id "$id" || { printf 'unknown job\n' >&2; return 2; }
    "$SCGKEG_RM" -rf "$JOBS_DIR/$id" 2>/dev/null || true
    return 0
}

case "${1:-}" in
    start) shift; start_job "$@" ;;
    status) status_job "${2:-}" ;;
    forget) forget_job "${2:-}" ;;
    _run) shift; run_job "$@" ;;
    *)
        printf 'Usage: %s {start ID SCRIPT [ARGS...]|status ID|forget ID}\n' "$0" >&2
        exit 2
        ;;
esac
