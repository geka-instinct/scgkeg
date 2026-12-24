# SCGKEG Architecture

**Project:** SCGKEG — Smart Hotspot Speed Controller
**Author:** GEKA (`@GEKA_EP`) · **Channel:** https://t.me/SCGKEG

## Goals

A privileged Android networking utility that never claims success it cannot
verify. Four rules drive every component:

1. **Ownership** — traffic control is shared kernel state. Touch only what is
   provably ours.
2. **Verification** — read the kernel back after every mutation.
3. **Idempotence** — re-applying an unchanged policy must be a no-op.
4. **Observability** — every refusal and failure names its cause and lands in a
   file the UI can show.

## Component map

```
KernelSU / KernelSU-Next
   post-fs-data.sh   state directories, schema marker, stale lock cleanup, stale PID/heartbeat cleanup,
                     boot permission repair (V2-I)
   service.sh        single supervisor, 30 s cycle, log rotation, PID + heartbeat
   uninstall.sh      stop, owned-rule cleanup, remove state, TERM then KILL, verified death
   action.sh         runs doctor.sh (module Action button)

scripts/common.sh         paths, logging, validation, rate parsing, tc resolution, supervisor liveness helpers
scripts/hotspot.sh        interface selection, neighbour snapshot
scripts/qos_engine.sh     the only component that runs tc
scripts/connectivity.sh   local reachability test (gateway + one client)
scripts/device_manager.sh device records, delegates policy to qos_engine
scripts/analytics.sh      interface counters, daily aggregates
scripts/database.sh       versioned KEY=value persistence, backup/repair
scripts/doctor.sh         on-device diagnostic

webroot/index.html        WebUI entry
webroot/js/api.js         KernelSU bridge, command allowlist, validation
webroot/js/ui.js          the shell: router, tab bar, More sheet, auto-refresh, notices
webroot/js/charts.js      canvas daily-traffic chart
webroot/js/core/          shared primitives: dom, widgets, format (pure helpers), store (cache), jobs, countdown, toast
webroot/js/pages/         one screen per module: overview, devices, device, portal, traffic, bandwidth, quotas, timers, diagnostics, settings, display
```

There is no `api.cgi`. KernelSU's WebUI is a static WebView served from
`https://mui.kernelsu.org` with an injected `ksu` bridge; there is no CGI
runner, so the previous CGI file could only ever fail. The bridge is the
supported path.

## Interface selection

Layered evidence, strongest first:

1. interfaces with a private IPv4 address (`10/8`, `172.16/12`, `192.168/16`)
   that are **not** the default-route device,
2. known OEM hotspot names (`wlan1`, `ap0`, `softap0`, `swlan0`, `tether0`,
   `br0`, `wlan2`) that exist and are not the default route,
3. any `wlan*`/`ap*`/`tether*` link that is not the default route.

Excluding the default-route interface is what stops the module from shaping the
station link (`wlan0`) instead of the access point (`wlan1`).

Clients come from `ip neigh show dev <iface>`, with `/proc/net/arp` as an IPv4
fallback when the neighbour table is empty. Entries without an `lladdr`, and
`FAILED`/`INCOMPLETE` states, are not clients. IPv6 entries are recorded with a
family marker so one phone with a v4 and a v6 neighbour entry stays one device
(the device layer keys on MAC).

## Traffic control

Single hierarchy, one code path:

```
root 1: htb default 10
  1:1     total ceiling      htb rate <global + Σ devices>kbit ceil <same>kbit
    1:10    global limit     htb rate <kbps>kbit ceil <kbps>kbit
              fq_codel 10:   leaf AQM under the default class
    1:1xx   per-device limits htb rate <kbps>kbit ceil <kbps>kbit
              fq_codel <xx>: leaf AQM under each device class
            filter parent 1: protocol ip prio <xx> u32 match ip dst <ip>/32 flowid 1:<xx>
            filter parent 1: protocol ipv6 prio <xx> u32 match ip6 dst <ipv6>/128 flowid 1:<xx>
```

The total class (`1:1`) is the sum of all configured caps: the global
rate plus every per-device download rate, capped at the unlimited value
(100000 kbit/s). The global cap lives on the default class (`1:10`), not
on `1:1`: HTB never lets a child exceed its parent's ceil, so a device
limit above a too-small total was silently capped at the global rate —
and the module used to verify only the leaf's own rate, so it reported
success. A per-device limit therefore dominates the global limit
regardless of the order they were applied in or which is larger. The
total is recomputed on every global apply, device apply, device removal
and reconcile cycle (`apply_total_class()` in `scripts/qos_engine.sh`),
and the status, proof and doctor outputs report each device's effective
rate — the recorded rate capped by the total class — with a WARNING when
the two differ.

The IPv6 sibling filter points at the same class and prio as the IPv4
filter, so IPv4+IPv6 download share one cap: the two protocols together
cannot exceed the device rate. Upload is different — see the ingress
section below: each protocol gets its own police node at the same rate,
so upload is capped per protocol.

Class minors are allocated from the device table (first free from 100), so two
addresses can never share a class. The old `100 + (last octet % 100)` scheme
collided.

When only BusyBox `tc` is available the engine installs a TBF root instead and
refuses per-device shaping with a message naming the missing capability. The
binary is resolved once per process by `scgkeg_tc_resolve()` (`scripts/common.sh`)
in this order: `SCGKEG_TC` override, `/system/bin/tc`, the bundled
`bin/tc`, KernelSU BusyBox `tc`, `PATH tc`. The ROM's tc is preferred when
present because a system binary kept current by the ROM must win over a
bundled copy that can go stale; the bundled binary is a fallback for phones
whose ROM ships no usable iproute2 `tc`. A fully static `tc` cannot work —
`tc` loads its qdisc/filter plugins (`q_htb.so`, `f_u32.so`, …) with
`dlopen` — so the bundled form is a dynamic build plus its plugins, and
the engine sets `TC_LIB_DIR` to the module's `bin/` when it runs the
bundled binary. A bundled binary is only trusted with a checksum record
(`bin/tc.sha256`); `scgkeg_bundled_tc_status()` reports `verified` /
`mismatch` / `unverified` / `unchecked` / `absent`, the doctor reports it
as `bundled-tc`, and `build.sh` refuses to package a binary whose checksum
is missing or mismatched. No verified bundled binary ships yet (V2-J
deferred the binary itself — see `bin/README.md` for the build assessment
and what is missing).

### fq_codel leaf qdiscs (v2.0.0, V2-D)

Every HTB class carries a fq_codel leaf, so the queue that builds up under a
limit is managed by an AQM instead of growing unbounded (the v1.3.3-mv1
diagnostic showed ~182 KB HTB backlog / ~1.6 s queueing at 880 kbit/s with no
leaf). The old module attached fq_codel only to the default class, so only
unmatched traffic benefited; here the default class (`1:10`) and every
per-device class (`1:1xx`) get one. The total class (`1:1`) is an interior
class, not a leaf, so it gets none.

- **Install.** `tc qdisc replace dev <if> parent 1:<minor> handle <minor>:
  fq_codel`, right after the class is installed and verified. `replace`
  with an explicit handle installs or replaces in place, so a repeated
  apply leaves exactly one leaf per class — unlike a u32 `filter replace`
  without a handle, which stacks nodes.
- **Capability gate.** The leaf is best-effort and never fails the apply:
  on a kernel without fq_codel the class still shapes without one. The
  outcome of a leaf install attempt is recorded in `data/qos.fq_codel`
  (`supported=1|0` plus the probe epoch); a negative is trusted for a day
  (`SCGKEG_FQ_CODEL_REPROBE_SECONDS`, default 86400) and then re-probed,
  so a kernel that gains fq_codel later does not stay leaf-less forever.
  `doctor.sh` reports it (`fq-codel`), `qos_engine.sh status` prints the
  leaf count, and `capabilities` prints `tc_fq_codel=1|0|unknown`.
- **Verification.** The leaf is read back from `tc qdisc show`
  (`scgkeg_leaf_fq_codel_ok`); a failed install is logged, not reported
  as an error, because the class still works.
- **Reconcile.** A missing leaf is restored without rebuilding the tree:
  `reconcile` checks the leaf on the default class and on every device
  class whose class and filter are already correct.
- **Soft-block.** A 1 kbit/s soft-block class gets a leaf like any other:
  HTB still enforces the rate, the leaf only manages the queue inside it.
- **Tuning.** Leaf parameters are the kernel defaults (target 5 ms,
  interval 100 ms); nothing is tuned yet, and the latency-under-load
  improvement is unproven on device.

### Ownership model

`data/qos.owner` records `iface`, `root` handle and `kind`. A root qdisc is
ours only when the live kind and handle both match the record. Replacement is
allowed for kernel/Android defaults and for our own qdisc; anything else is
refused unless `config/settings.conf` sets `allow_replace_foreign=1`.

`clear-global`, `remove-device`, `cleanup` and uninstall only ever delete
recorded handles. No code path runs `tc qdisc del ... root` on an interface it
cannot prove it owns.

### Idempotent reconcile

`qos_engine.sh reconcile` compares the saved policy with the live state
(`tc class show`/`tc qdisc show` for the expected rate). Equal state means no
mutation at all. This replaced a 5 s loop that replaced the qdisc on every tick.

### Connection protection & automatic rollback (V2-N4)

Every user- or timer-initiated apply (the four `apply-*` commands) runs one
shared guarded sequence, holding the state lock throughout:

```
snapshot -> baseline connectivity test -> install -> kernel verification
         -> connectivity test -> commit, or rollback
```

**Snapshot.** `data/qos.snapshot` is written before any `tc` mutation,
including before `apply_global` deletes the root qdisc on a previous
interface. It holds the epoch, trigger, interface, requested rate, verbatim
copies of the seven policy files (`global.conf`, `qos.devices`,
`global.up.conf`, `qos.devices.up`, `qos.owner`, `qos.owner.up`,
`device.bind` — `ABSENT` when a file does not exist) and a capped live
kernel capture for diagnosis. Single-slot, atomic temp-file + rename,
mode 0600. `timers.conf` is deliberately not snapshotted or restored: timer
records are owned by `timers.sh`, and a rollback must never rewrite them.
The snapshot is engine state, not versioned config: `database.sh`
backup/repair never touches it, so a stale snapshot can never roll back a
newer policy. An apply whose snapshot cannot be written is refused.

**Kernel verification vs connectivity verification.** These are separate
stages with separate verdicts, and the separation is load-bearing. Kernel
verification is the existing read-back invariant (class rate, filter
presence, exactly-one-node counts) — unchanged. Connectivity verification
is `scripts/connectivity.sh test`, two local reachability checks: T1 pings
the upstream gateway (`hotspot.sh gateway`), T2 pings one REACHABLE client
from `data/clients.snapshot`. It proves local reachability only — never
"the client has internet", and never whether a limit holds. A limit
bypassed by IPA offload passes the connectivity test, correctly: bypass is
a shaping failure, and `proof.sh` stays the tool that judges it. The test
is bounded (`ping -c 2 -W 1` per target, one retry after 1 s, a watchdog
ceiling that kills a hung ping and reports `inconclusive`), because it runs
inside the 20 s state lock.

**The differential rule.** Rollback fires on (a) kernel-verification
failure after install, or (b) a connectivity failure when the identical
baseline passed. A failed baseline or an inconclusive test (no usable
ping, no gateway, no reachable client, a usage error, a hung ping) never
rolls back: the test cannot tell a broken apply from a broken upstream, so
the new policy stays and the warning is logged. `settings.conf:
rollback_auto=0` disables automatic rollback (warnings only, default 1).

**Rollback.** Restores the policy files from the snapshot first, then the
kernel state by re-running the normal apply/clear functions with the
snapshotted rates (never raw `tc` replays), with `SCGKEG_TIMER_INTERNAL=1`
so no timer record is cancelled or rewritten, then sweeps what the failed
apply installed that the restore cannot reach (a root qdisc or police
filter on an interface the previous policy does not cover; a class/filter
for a device the snapshot has no record for — each deletion gated on proof
the apply put it there). The sweep's device-filter deletions match exactly:
`scgkeg_ingress_has_ip()` accepts the address as an exact field in either
`tc` print form, constrained to the prio and the police block with the match
offset checked, never by substring; steps 2 and 4 delete the whole pref,
both protocols, and step 2 never deletes a filter the restore has just
reinstalled from the snapshot. Fix #5's design assumed the sweep's step 4
already covered a failed per-device upload apply that left an unrecorded
filter; on-device that coverage did not exist, because the match was the
substring `src <dotted>`, which never appears in a real `tc` listing.
Files-first ordering matters: if the process dies
mid-rollback, the next tick's reconcile converges toward the restored
(previous) policy files, not the bad policy. A rollback that finds the
live state still matches the snapshot (the apply was refused before any
mutation, e.g. a foreign qdisc) does nothing and reports the refusal.
Reconcile's own repairs are not guarded: reconcile re-applies the saved
policy, which already passed verification when installed.

**Orphaned global rules (audit 3.5).** A global apply that fails after installing its kernel rule but before saving the owner record leaves an ownerless rule the next apply refuses as foreign: an upload police filter at pref 999 (the second verification, or the owner/policy save, returns without deleting it) or an htb root with no owner file. The apply itself is the primary defence: it deletes the filter (both protocols, looping until none remains, bounded at 3 attempts) or the root before returning on any failure after the install. The rollback sweep is the second chance, with two new steps gated on proof the failed apply added the rule: step 5 removes a pref-999 police filter when the snapshot has no global upload policy and the markers show the apply added a node; step 6 removes an htb root when the snapshot has no global policy, the root appeared across the apply, and no owner file exists. A foreign filter fails both gates (the guard refuses before mutating, so the markers do not move), so it is never touched. The markers and the live-check count both protocols, fail-open checks the 999 count even with no owner record (so it cannot claim the rules are cleared while an orphan still enforces), and the doctor reports an orphan as FAIL with the exact manual delete command. Orphans created before this fix, or by a crash, are recovered only by the sweep (when a guarded apply fails) or by the manual delete the doctor prints; reconcile never deletes an ownerless rule on its own, because it has no evidence the rule is the module's.

**If the restore itself fails.** The fallback is fail open to no-limit,
loudly: the owned kernel rules are cleared and verified gone, `qos.error`
says the rollback failed and the rules were cleared, and the policy files
keep describing the previous policy so the next supervisor tick retries
the restore. Fail-open verifies the pref-999 count on the fail-open interface even when no owner record exists, so it cannot report success while an orphaned police filter still enforces. This is PROVISIONAL — a safety trade-off (a half-installed
tree of unknown shape is worse than no shaping), pending the user's
explicit call.

**Records.** One structured line per rollback in `data/qos.rollback.log`
(last 50 kept):
`epoch|trigger|iface|requested_kbps|previous_kbps|reason|baseline|after|restore_ok`.
The same reason goes to `data/qos.error` (so the WebUI shows it) and to
`data/scgkeg.log`. `status` prints the last rollback line; `doctor.sh`
reports it as WARN (a rollback is the module working as designed, never a
FAIL), checks the connectivity test itself (`connectivity.sh probe`,
FAIL when ping cannot run), and warns on a snapshot older than the newest
policy file. The diag bundle includes the snapshot, the rollback log, and
one run of the connectivity test.

**Emergency cleanup.** `qos_engine.sh emergency-cleanup` (manual only —
CLI, plus a WebUI API method; the dashboard button waits for PR #4's async
job runner) is `cleanup()` exposed as a command: remove the module's own
rules and the policy files that describe them, then verify nothing owned
remains. It never touches a foreign qdisc or filter, never deletes a
shared clsact hook, and on failure keeps the state files so a later run
can retry. The policy files are cleared too: a cleanup the supervisor
silently re-installs within one tick would be worse than useless. A police
filter at a module prio that survives the cleanup is foreign and is
reported, not deleted.
### "Limit lost" events (V2-K)

A repair used to be visible only as a line in `service.log`, which the user
never sees. When reconcile finds a saved limit missing from the kernel and
repairs it — or tries and fails — it records a structured event in
`data/qos.events`, one line per loss:

```
2026-12-04 11:40:10|global|root-changed|iface=wlan1 rate=512kps|lost
```

`scope` is `global`, `device`, `upload` or `upload-ipv6`; `reason` is
`root-missing` (no root qdisc at all), `root-changed` (a different root is
installed), `rate-mismatch` (the root is ours but the rate drifted),
`device-policy-lost`, `upload-policy-lost`, `upload-ipv6-lost` (the IPv6
catch-all is missing while IPv4 is in place, so IPv6 upload is open), or
`repair-failed` (the re-apply itself was refused). The IPv6 catch-all has its
own scope because the IPv4 upload check is what clears `upload`: one shared
scope would mark an IPv6 gap restored on a tick where only IPv4 was verified.
`state` is `lost` until reconcile verifies the limit back in place, then
`restored`; removing the limit deliberately clears its open events too.
An open loss is recorded once, not once per supervisor tick, and the file
is bounded to the last 20 events (pruned like analytics). `status()` shows
the count, the unresolved count and the latest event — the WebUI dashboard
displays that status output, so the event is visible there with no WebUI
change — and the diagnostic bundle includes the events file as its own
section. A dismiss action in the WebUI is a follow-up for after the WebUI
responsiveness work (PR #4) merges.

### Timer restore promptness

The supervisor only runs `timers.sh tick` once per cycle (default INTERVAL
30 s), so a restore could fire up to ~30 s after expiry. The tick cadence
is deliberately not shortened (battery/CPU on a phone). Instead, storing a
timed limit arms a detached one-shot waker (`timers.sh _wake`) that sleeps
until that timer's absolute expiry and then ticks once, so the restore
fires within a second or two. The tick stays the authority and the backstop:
if the waker dies (reboot, kill) or the state lock is busy when it wakes,
the tick still expires the timer on its next cycle. The waker takes the
lock only after its sleep, never across it, and is spawned with the
inherited `SCGKEG_LOCK_HELD` flag cleared so its tick runs under a lock it
took itself. A waker whose timer was removed early, or re-timed to a later
expiry, finds nothing due and is a no-op; it never re-arms itself.

## Persistence

`/data/adb/ksu/scgkeg`, `0700` directories and `0600` files:

| Path | Content |
|---|---|
| `config/schema.version` | schema marker (1) |
| `config/settings.conf` | `interval`, `allow_replace_foreign`, `strict_dual_stack` |
| `data/global.conf` | `LIMIT_KPS`, `LIMIT_KBIT`, `IFACE`, `MODE`, `TS` |
| `data/devices.conf` | `id\|ip\|mac\|state\|iface\|policy\|quota\|last_seen` |
| `data/qos.devices` | `ip\|kbps\|classid\|iface\|ts` |
| `data/qos.devices.v6` | `addr\|kbps\|classid\|iface\|mac\|ts` |
| `data/qos.devices.up.v6` | `addr\|kbps\|prio\|iface\|mac\|ts` |
| `data/devices.v6` | `mac\|addr\|last_seen` |
| `data/qos.owner` | `iface`, `root`, `kind` |
| `data/qos.fq_codel` | `supported`, `ts` of the last leaf-probe outcome |
| `data/qos.error` | last failure message |
| `data/qos.snapshot` | pre-apply snapshot (V2-N4): epoch, trigger, iface, requested rate, verbatim policy files, kernel capture |
| `data/qos.rollback.log` | one line per rollback / emergency cleanup, last 50 (V2-N4) |
| `data/qos.events` | `timestamp\|scope\|reason\|detail\|state`, last 20 limit-loss events (V2-K) |
| `data/clients.snapshot` | `ip\|mac\|state\|iface\|family` |
| `data/analytics.samples` | `ts\|iface\|rx\|tx`, 24 h retention |
| `data/analytics.daily` | `day\|iface\|rx_bytes\|tx_bytes`, 30 d retention |
| `data/quotas.conf` | `mac\|period\|down_bytes\|up_bytes\|action\|throttle_kbps\|cycle_start_day` |
| `data/quotas.state` | `mac\|down_active\|up_active\|previous_down\|base_down\|warn80_down\|warn90_down\|warn80_up\|warn90_up\|warn100_up\|granted_down\|granted_up\|counting_down\|counting_up\|last_period` |
| `data/analytics.devices` | `day\|mac\|down_bytes\|up_bytes\|up_drops`, 30 d retention (V2-A) |
| `run/` | `active_iface`, `service.lock`, `stop`, `analytics.last`, `analytics.devices.last` (V2-A) |
| `log/` | `service.log`, `boot.log`, `uninstall.log`, rotated at 512 KiB |

Writes go through a temp file plus rename. Values are read by key with `sed`,
never `eval`ed.

## Analytics

`analytics.sh sample` reads `/sys/class/net/<iface>/statistics/{rx,tx}_bytes`,
appends a raw sample, folds the delta into today's row for that interface, and
prunes at most once an hour. Interface totals are never presented as per-device
usage.

`analytics.sh history devices-weekly [mac]` (V2-C) aggregates the retained
per-device daily rows (`data/analytics.devices`, written by the V2-A
accounting) into one row per Monday-start week and MAC:
`week_start|mac|down_bytes|up_bytes|up_drops|days`, where `week_start` is the
Monday of the week and `days` is the number of daily rows folded in, so a
partial week is visible as such. It is a window over the retained rows, not
a separate store: only rows inside the same 62-day retention window `prune`
applies are counted, and a device that changes MAC appears as a new device.
Weeks are computed by pure awk date arithmetic (the inverse of
`scgkeg_epoch_ymd`), since Android's toybox `date` has no portable
day-of-week option.
## Time base

All timestamps are UTC; all day boundaries are UTC.

Quota periods follow the same UTC day: `quotas.sh quota_today()`, the
seconds-since-midnight used for the on-time/catch-up verdict, and the
doctor's quota usage-row check all use `date -u`, so the day a quota window
is computed over is the day its analytics rows are filed under. A daily
quota therefore resets at UTC midnight (02:00 on a UTC+2 phone). The
module has no timezone handling, so local time cannot be read reliably on
every device; the diagnostic bundle's file stamp and "Generated:" line are
UTC as well.

Log lines (`scgkeg_log`, the lifecycle scripts' `log()`, the timer expiry
log), `analytics.sh today()`, the doctor's log-error check and `fmt_epoch`
all use the same UTC day, defined once by `scgkeg_epoch_ymd()` (UTC by
arithmetic — toybox `date` has no portable epoch-to-day option). Before this
unification the logs used local time while the day boundaries were UTC, so
near midnight the components disagreed: an event at 00:30 local (UTC+2) was
logged under the local date but belonged to the previous UTC day, and
analytics folded it into the wrong day. There is no timezone configuration
option; on the reference device (UTC+2) log timestamps now read two hours
earlier than before, which is the fix, not a regression.
## Quotas (V2-B, unreleased)

Daily quotas per device, MAC-keyed (`data/quotas.conf` + `data/quotas.state`;
the `devices.conf` quota column is not a safe store — `device_manager.sh
refresh()` writes `"-"` into it for every live device). Periods are local
calendar periods: daily (midnight), weekly (Monday 00:00), monthly
(`cycle_start_day` 00:00, clamped to the last day of shorter months). There
is no wake mechanism: the reset happens on the first supervisor tick after
the boundary, and the log says on-time (within one supervisor interval) or
catch-up (with the elapsed seconds after midnight for daily, or the
period-start date for weekly/monthly).

**Download enforces; upload is accounting-only.** A quota fires at 100% of
the effective allowance (usage + grants) with warnings at 80%/90%/100% once
per cycle, per direction. The action is `throttle` (to a configured rate)
or `soft-block` (1 kbit/s); there is no hard-block primitive, so `block` is
refused. The action rate is written into the recorded policy in
`qos.devices`, so `reconcile()` does not undo it, and the pre-action rate
lives in `quotas.state` (`previous_down` = the live recorded rate at fire
time, `base_down` = the timer's previous when a timer was running, else the
same). While an action is active and usage stays at or above 100%, the tick
re-asserts the action rate if the recorded rate drifted and no timer is
running. Upload usage is a lower bound labelled "policed traffic only": the
ingress police counters under-count real upload while the IPA hardware
offload bypasses the filter, so no upload action is wired until the offload
fix lands. Quotas are IPv4-only.

**Counting.** A device with no limit gets a counting class (download) and/or
counting police filter (upload, only when an upload allowance exists) at the
unlimited ceiling (100000 kbit/s), installed via `apply-device` /
`apply-device-up` and retried silently each tick until it succeeds; `clear`
removes them only when the recorded rate is exactly the ceiling, no timer is
running, and the counting flag is set. Usage is read from the folded rows of
`data/analytics.devices` (the V2-A contract) — never from live counters, so
a counter reset cannot trigger a quota.

**Timer precedence.** The more restrictive rate wins, and each restore path
consults the other's state: `timers.conf` rows gained a sixth field `rate`
(the timer's own rate). When a timer is set while a quota action is active,
its `previous` is the quota base and its rate is applied only when more
restrictive than the quota rate. When a timer expires while a quota action
is active, the class stays at the quota rate. When a quota period rolls over
while a timer is running, the quota restores to the timer's rate; when the
timer later expires it restores the timer's previous (the quota base). Each
subsystem owns its own state file and only reads the other's (via
`quotas.sh active-rate` / `base-rate`).

**Grants and rollover.** `grant` adds bytes to the effective allowance for
the current cycle only; a grant below 100% lifts an active action at once.
At rollover the active action is restored (or parked in `device.bind` with
ip `"-"` when the device is away, so a returning device gets the base rate,
not the expired action rate), markers and grants are cleared, and no new
quota or timer record is created. On a restore failure the device limit is
removed rather than leaving the device throttled by an expired quota; if
even the removal fails, the recorded policy is rewritten to the base rate so
`reconcile()` repairs it next cycle.

**Merge conditions.** This chunk merges after PR #5 (V2-A): it consumes the
`analytics.devices` contract and `device-counters` without vendoring them.
Monthly windows need `analytics.devices` retention of at least a full
month, and `prune` now keeps 62 days: the longest monthly quota window is 31
days (cycle day 1 through the 31st), so at the old 30 days the oldest day of
the window had already been pruned and a monthly usage total could read low.
`tests/test_analytics.sh` fails if that retention ever drops back below the
longest window. The WebUI exposes the quota API (`api.js` only); the
device-table display follows after the WebUI rework (PR #4) merges.
On-device verification is pending.
### Per-device accounting (V2-A)

The same sample also calls `qos_engine.sh device-counters`, which reads the
kernel counters the module owns — one `tc -s class show` for download (HTB
class Sent bytes, device minors 100-999) and one `tc -s filter show … ingress`
for upload (police Sent bytes, slots 10-99) — and resolves each row to a MAC:
class → IP via `qos.devices`, prio → IP via `qos.devices.up` (the filter's
own `match ip src` is authoritative when the record disagrees), then IP → MAC
via `device.bind` with `clients.snapshot` as fallback. The sampler keys on
MAC, not IP, so a device that moved to a new address (hotspot subnet change)
keeps its history; rows that cannot be resolved to a MAC are skipped and
counted on stderr, never attributed to anyone.

Deltas are folded into `data/analytics.devices` (`day|mac|down_bytes|
up_bytes|up_drops`, 62-day retention, same atomic-write + backup discipline
as the other state files) against the last sample in
`run/analytics.devices.last` (`mac|dl_class|dl_bytes|up_prio|up_bytes|
up_drops`). A download counter that went backwards — a qdisc rebuild zeroes the
counters — or a class/prio that changed re-baselines that direction instead
of counting as negative usage or a huge jump. The computed upload bytes are
different: the let-through estimate is not monotonic, so a nonzero dip in
`up_bytes` at the same prio keeps the old baseline (delta 0) instead of
re-baselining — only a prio change or a reset of `up_bytes` to zero
re-baselines the upload direction. `up_drops` is the packet count
the police dropped. Sent bytes are the bytes the police saw (the offered upload), not the bytes it let through — confirmed on-device 2026-12-07 by the loopback police test (fix #4 design §3). `up_bytes` is therefore the estimated delivered bytes: Sent minus dropped packets at the mean packet size, clamped to [0, Sent]. The estimate is biased slightly up on the assumption that dropped packets skew larger than passed ones, so the subtraction is too small; that is the safe direction for a quota (it can only over-count usage slightly, never under-count it). `up_drops` is the packet count the police dropped, reported separately and never added to usage.
The catch-all upload slot (pref 999) and netd's BPF slots (pref 2/3) are
outside the per-device range and never produce a row. With only BusyBox tc
there are no class counters, so `device-counters` prints a warning and no
rows instead of pretending.

Engine-side data surface: `analytics.sh devices` prints today's rows and
`analytics.sh history devices` prints all retained rows; `status` adds a
separate "Per-device today" section. The WebUI reads these later; it does
not parse `tc` output itself.

## WebUI contract

`api.js` resolves the module directory (`/data/adb/modules/scgkeg`, falling back
to `/data/adb/modules_update/scgkeg`), detects which bridge shape the manager
exposes (callback `exec(cmd, options, cb)` or synchronous `exec(cmd)`), and runs
an allowlisted script with quoted arguments. In synchronous mode the command is
wrapped so exit status and stderr survive; the UI therefore shows real failures
instead of an empty success.

`ui.js` is the only file that binds the shell (tab bar, More sheet, refresh, auto-refresh timer, notices) and routes to one page module at a time. Each page module exports `{ id, titleKey, open(ctx) }`; `ctx` carries the mount root, the route params, an `alive()` guard and a `refresh()` that re-reads only that page's data. Shared DOM builders live in `core/dom.js` and `core/widgets.js`; formatting and parsing are pure functions in `core/format.js` so they are tested directly under node. Data goes in through `textContent` only; a page paints from its last cached read (`core/store.js`) and then refreshes, and the auto-refresh timer stops while the tab is hidden.

Long actions never run on the bridge call itself: `ui.js` starts them with
`webui_job.sh start` (which returns in milliseconds) and polls `status` once a
second until the job reports done. The poll is one `cat` of a small job file,
so the page stays responsive — including the countdowns — while an apply waits
on the state lock or runs its tc calls. The dashboard reads the cached
interface (`hotspot.sh active`) instead of re-running detect on every refresh,
and `device_manager.sh list` is a pure read: the supervisor refreshes the
records every cycle and the Refresh button refreshes explicitly.

Timer countdowns tick live: the page stores the expiry epoch from
`timers.sh list` and re-renders the remaining time once a second. When a
countdown reaches zero it re-fetches the state, and once more after 15 s, to
cover the supervisor tick that restores the previous limit up to a cycle later.

## Device identity

`device_manager.sh list` appends VENDOR, NAME and BADGE to every row. VENDOR
comes from the MAC OUI (`scripts/oui.txt`, curated from the IEEE registry,
handset/mobile vendors only); a locally-administered (randomized) MAC is
reported as "Random MAC" and never looked up, and a prefix outside the table
is "Unknown", never a guess. NAME is the DHCP hostname from the dnsmasq
leases file, cleaned up — a guess at the model, never the codename. BADGE is
the confidence in the identification: confirmed (real MAC, OUI hit), likely
(a DHCP name, but no certain vendor), unknown (neither).

## Failure handling

Missing binary, no interface, non-root execution, foreign qdisc, unsupported
capability, tc rejection, verification mismatch and corrupt state all produce a
non-zero exit, a message on stderr, a line in `data/qos.error` and a UI notice.
The supervisor contains worker failures by running each worker as a separate
process.

The supervisor records its identity in the run directory: its PID in
`run/service.pid` and a heartbeat epoch in `run/service.heartbeat`,
rewritten at the top of every cycle. The sleep between cycles is
1-second slices that re-check the stop file, so a stop is noticed
within about a second at any interval. Signal traps exit — `trap cleanup
EXIT` plus `trap 'cleanup; exit 143' INT TERM HUP` — and `cleanup` is
ownership-checked and idempotent, removing the lock, PID, heartbeat and
stop file only for the process that owns them, so a failed second start
can never delete the running supervisor's lock. Uninstall gives the
supervisor `INTERVAL + 30` seconds to die after TERM, then sends KILL and
waits up to 10 seconds more; if the supervisor is still alive or its lock
is still present, uninstall exits non-zero and leaves the state directory
in place. `doctor.sh check_service` and the WebUI read the same PID and
heartbeat through the `common.sh` liveness helpers: a live PID with a
fresh heartbeat is healthy, a live PID with a stale heartbeat is a
failure, and no PID, heartbeat or lock at all is only a warning, because
a fresh install has no supervisor before first boot.

## File modes (v2.0.0 V2-I)

A stripped exec bit is silent until something tries to run the file: the
connector stripped the bit from `diag_export.sh` (found at 644 on device
2026-12-04) and nothing caught it, because `doctor.sh check_files` only
tested presence. Two halves now cover it:

- `doctor.sh` checks modes as content, not presence. `file-modes` expects
  0755 for every file the module must execute (module-root scripts,
  `scripts/*.sh`, `bin/tc` when present, and `build.sh` / `tests/mocks/*`
  when present — the last two are not shipped in the zip, so an installed
  module never fails on them). `state-modes` expects 0700 for the state
  directories and 0600 for the state files the module itself guarantees
  (`schema.version`, `settings.conf`, `global.conf`, `devices.conf`,
  `qos.devices`, `device.bind`, `timers.conf`, `global.up.conf`,
  `qos.devices.up`, `run/module_root`, the log file). A wrong mode is a
  failure naming the file and both modes; a mode that cannot be read at all
  (no usable `stat` or `ls`) is a warning. Modes are read by
  `scgkeg_file_mode` in `common.sh` (`stat -c %a`, with `ls -ld` parsing as
  the fallback).
- `post-fs-data.sh` repairs modes once per boot: 0755 on the module's
  executables, 0600 on the known state files, 0700 on the state directories.
  It is a bounded boot action, not a background service — nothing re-runs,
  nothing outside the module dir and the state dir is touched, and `chmod`
  is idempotent, so a second run changes nothing. The repair is logged to
  `boot.log`.

State files stay 0600 on every write path: `database.sh` chmods its temp
file before the rename in `set`, `delete` and `repair`, and the schema
rewrite in `migrate`; `qos_engine.sh`, `timers.sh` and `offload.sh` run
under `umask 077`; `post-fs-data.sh` and `scgkeg_init_state` force 0700 /
0600 at creation.

Testing note: git stores every file at 644 and `build.sh` sets 0755 at
package time, so a source checkout genuinely has the wrong modes. The test
harness sets `SCGKEG_DOCTOR_CHECK_MODES=0` so the doctor can run against the
checkout; `tests/test_file_modes.sh` stages a fake installed module root
and runs the checks there with the checks enabled.

## Extension points
- Per-device byte accounting: parse `tc -s class show` counters, or use
  nftables sets; never relabel interface totals.
- Quotas (V2-B, unreleased): daily/weekly/monthly per-device allowances in
  `quotas.conf`, download enforced (throttle / soft-block), upload
  accounting-only until the upload offload fix. The WebUI API is ready
  (`quotas.sh`); the device-table display follows after the WebUI rework.
  - Full IPv6 per-device shaping — shipped (see the IPv6 section below);
  what is still open is on-device verification of the capability probe
  and of the upload direction under the IPA-offload verdict.
- Per-device byte accounting: done in V2-A (`analytics.devices`, keyed by
  MAC). Quotas (V2-B) and weekly history (V2-C) build on those counters;
  never relabel interface totals as per-device usage.
- Quota enforcement on top of the accounting counters (the device table already
  has a `quota` column).
- Native netlink backend to drop the `tc` binary dependency.
- Signed release artifacts and an `update.json` update channel.

## Upload limits: ingress policing (v1.2.0)

The download path is a classful qdisc on the hotspot interface's egress. Upload
from a connected device arrives on that same interface's **ingress**, and the
kernel has no queueing discipline for inbound traffic: there is nothing to
schedule. The only honest options are policing (drop above a rate) or an IFB
device (redirect ingress to a virtual interface and shape there).

v1.2.0 implements policing, because it needs no extra kernel modules. How
the ingress hook is addressed depends on what owns it (v1.3.4): Android
attaches a shared clsact qdisc to the hotspot interface, and on clsact the
filters take the bare `ingress` selector — `parent ffff:` is rejected with
EINVAL there (verified on-device: Redmi Note 12 Pro 4G, kernel 4.14.357).
A plain ingress qdisc the module installed itself keeps `parent ffff:`:

```
tc qdisc add dev <if> handle ffff: ingress          # only when no hook exists
tc filter add dev <if> ingress protocol ip prio 999 u32 match u32 0 0 \
    police rate <kbps>kbit burst <bytes> drop       # shared clsact hook
tc filter add dev <if> ingress protocol ipv6 prio 999 u32 match u32 0 0 \
    police rate <kbps>kbit burst <bytes> drop       # IPv6 catch-all, same prio
tc filter add dev <if> ingress protocol ip prio <10..99> u32 \
    match ip src <device>/32 police rate <kbps>kbit burst <bytes> drop
tc filter add dev <if> ingress protocol ipv6 prio <10..99> u32 \
    match ip6 src <ipv6>/128 police rate <kbps>kbit burst <bytes> drop
```

Upload is capped per protocol, not per device: the IPv4 and IPv6 police
nodes at one prio each enforce the policy rate independently, so a device
using both protocols can upload up to twice the rate in total. The
download side has no such asymmetry — both protocols share one HTB class.

`scgkeg_set_ingress_parent()` resolves the selector per interface, and every
ingress filter command (install, verify, delete, status, doctor probe,
diagnostic export) routes through it. Deletes use the matching form:
`filter del dev <if> ingress pref N` on clsact, `parent ffff: prio N u32`
on a plain ingress qdisc.

Decisions that follow from it:

- **Slot numbering.** The catch-all filter uses prio 999 so per-device filters
  (10-99) are always evaluated first; a device's own cap wins over the global
  one. Slots are allocated from `data/qos.devices.up` and never collide.
- **Ownership.** The ingress qdisc has a fixed kernel handle (`ffff:`), so it
  cannot be told apart by handle. Ownership is the recorded interface in
  `data/qos.owner.up`; `clear-global-up` removes the qdisc only for that
  interface, and `cleanup` removes it as part of the module's own state.
- **Verification.** After every change the filter list is read back and must
  show both the slot and the rate, exactly like the egress side.
- **Capability gate.** The `police` action and `u32` match exist only in
  iproute2. On a device with BusyBox `tc` the engine refuses with a diagnostic
  naming the missing capability instead of installing nothing.
- **Reconcile.** Upload policy is reconciled independently of the download
  policy, because a user may cap only one direction. Reconcile only acts on
  drift, so a matching policy costs no `tc` calls and no flash writes.
- **Drops are counted by the kernel.** `tc -s filter show dev <if> ingress`
  reports dropped packets per slot (there is no dropped-bytes field — only a dropped-packet count), which is the raw material for
  per-device upload accounting in a later version.

**Probe verdict.** `scripts/datapath_probe.sh` judges whether the installed upload police actually sees the client upload, by comparing police Sent bytes against hotspot interface RX bytes over a window: `enforced` (police sees ≥80%), `bypassed` (<50%), `partial` (50–80%), or `inconclusive` (idle traffic or a counter reset). The fraction is the share of the upload the police SAW, not the share it let through — confirmed on-device 2026-12-07 (Branch S, fix #4). An `enforced` verdict carries a reason: `rate-limited` when the dropped-packet count shows the police is actively limiting, else `not-exceeded`. When IPv6 clients exist but no IPv6 police node is installed at the pref, a `bypassed` reading is withheld to `partial`, because the interface RX counter mixes IPv6 traffic no police node sees. The probe sums the Sent counters of every police node at the pref: IPv4 always, plus the IPv6 sibling node when one is installed there (duplicate nodes are summed, not read as the first block only).

IFB-based shaping is the upgrade path if drop-on-excess turns out to be too
harsh on a device: it needs `modprobe ifb` (or a built-in `ifb` driver) and a
redirect filter, and it would reuse the same slot allocation and ownership
records.

## Hardware offload: what software can and cannot confirm (v1.3.3-mv1)

`scripts/offload.sh` sets `Settings.Global tether_offload_disabled=1` while
a limit exists, but that is a request to the tethering service, not proof:
the Qualcomm WLAN/IPA driver can still switch the offload path on when the
hotspot starts, and no Android API reports whether traffic actually takes
that path. So nothing in this module ever says offload is "confirmed off".

What it does say, in `offload.sh status`, in `doctor.sh` and in `proof.sh`:

- `Confirmed: no — software cannot confirm; run proof.sh`.
- When the setting was changed (`data/offload.changed`: epoch, the value
  that was set, plus the dmesg timestamp of the last IPA enable line at
  that moment) and when the hotspot last started (`run/hotspot_started`,
  written by `hotspot.sh reconcile` on a new interface).
- A `restart hotspot` warning when an IPA `enable=1` line appears in dmesg
  after the guard was set (`offload.sh restart-needed`, exit 0). With no
  change record — set before v1.3.3-mv1, or set by hand — any IPA line in
  the log triggers the same warning, because the setting only takes effect
  when the hotspot next starts.

The guard is re-asserted by `qos_engine.sh reconcile` on every supervisor
cycle, so a hotspot restart is covered within one cycle while limits exist
(`ensure` is silent while the setting is already 1). When `ensure` cannot
set the value it logs what the `settings` command actually said — the
observed value, the put exit status and output, and the read-back result —
instead of one bare warning.

The Measure verdict (`proof.sh`) is the only confirmation that a limit
holds: packets counted in the class at or below the limit. A "holding"
verdict with a stale IPA line and no restart warning is still only as good
as the window it measured.

## IPv6: dual-stack shaping (V2-F, Unreleased)

Limits are dual-stack. Every device limit installs an IPv6 sibling filter
next to its IPv4 filter, in both directions:

- **Download:** one IPv6 filter per known global IPv6 address of the
  device, `protocol ipv6 prio <xx> u32 match ip6 dst <addr>/128`, at the
  same prio and pointing at the same HTB class as the IPv4 filter. IPv4
  and IPv6 download therefore share one cap: the two protocols together
  cannot exceed the device rate. The global download limit needs no extra
  work — the HTB default class already caps IPv6 download in aggregate.
- **Upload:** one police node per protocol at the same prio (10–99), each
  at the policy rate, plus a second catch-all police filter
  `protocol ipv6 prio 999 u32 match u32 0 0` at the global rate. Upload is
  therefore capped **per protocol**: a device using both protocols can
  upload up to twice the rate in total. This is inherent to police nodes
  (there is no shared queue to police against) and is reported honestly,
  not split `R/2` per protocol.

Discovery follows the address **set** per MAC, not one address: the
neighbour snapshot (`clients.snapshot`, family marker) is the source of
truth, `device_manager.sh refresh` records the current set in
`data/devices.v6` (`mac|addr|last_seen`), and `reconcile()` follows it
like IPv4 MAC→IP rebinding — a rotated privacy address gets a filter,
a rotated-away one loses it, and the IPv4 filter is never touched by a
v6 change. Device identity stays the MAC; IPv4 remains the primary key
for timers and `devices.conf`. A privacy-address rotation leaves up to
one supervisor tick plus neighbour-table detection lag of unshaped IPv6;
the tick is not shortened for this.

Only global unicast addresses count (`2000::/3`). Link-local `fe80::/10`,
`::1`, ULA `fc00::/7` and multicast `ff00::/8` are excluded by one
predicate (`scgkeg_ipv6_global()`), used by detection, shaping and the
doctor alike. All addresses are stored and compared in fully expanded
lowercase form, so one address written two ways is never two addresses.

**Capability gate.** Whether `tc` ss171113 / kernel 4.14.357 accepts
`match ip6 dst/src` at all is unestablished on the reference device, so
every IPv6 install is gated by a live probe (`scgkeg_tc_ipv6()`):
it installs a throwaway `protocol ipv6` filter matching only the
documentation address `2001:db8::1` (RFC 3849, never real traffic),
verifies it, and deletes it, recording the exact `tc` stderr on failure.
On probe failure IPv4 proceeds untouched, IPv6 filters are never
attempted, and the state is reported as `ipv6-unsupported` — distinct
from `ipv6-unshaped` (an address exists with no filter). The probe runs
only when a device actually has a global IPv6 address, so IPv4-only
applies make no extra `tc` calls.

**Coverage is computed live**, from the snapshot plus a kernel read-back,
never from a stored claim. `status()` prints a per-device coverage line
(`full` / `PARTIAL` / `unsupported` / `unknown`); the doctor reports
`ipv6-shaped`, `ipv6-unshaped` or `ipv6-unsupported` as three distinct
states; `proof.sh` names an uncovered address as an IPv6 bypass the
class counters cannot see (download class counters aggregate both
protocols, so a "holding" download verdict says nothing about an
uncovered address).

Real `tc` output is multi-line: one filter block has three header lines, then the match line(s), a police line and a ref line, so verification tracks filter-block state across lines instead of matching a single line. An IPv6 address matches in either of two forms — the pretty `match ip6 src|dst <addr>/128` form, or the hex four-word form `match <word>/ffffffff at <off>` with source offsets 8/12/16/20 and destination offsets 24/28/32/36. The device prints the hex form.

**Strict Dual-Stack Enforcement** (`strict_dual_stack=1` in
`settings.conf`, default off) is reporting and admission, not a
fail-closed apply: a device is reported fully limited only when every
protocol it uses is shaped, the doctor promotes `ipv6-unshaped` to a
failure, and a partial apply never prints a bare "Applied" success.
A failed IPv6 address leaves its verified siblings installed and
recorded; only the failed address is uncovered and retried by reconcile,
and the IPv4 limit is never touched by an IPv6 failure.

**Open, still unverified on device** (device testing is paused): whether
the hotspot assigns global IPv6 at all; the exact `tc filter show`
rendering of an `ip6` match; whether a pref-scoped `filter del` without
a protocol removes one protocol or both (the engine always deletes with
protocol + match, so it does not depend on the answer); whether the
kernel actually matches `ip6` (install success is not proof); and IPv6
upload enforcement, which waits for the IPA-offload verdict — the same
bypass that defeats IPv4 upload policing would defeat IPv6 upload
policing.
