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
   post-fs-data.sh   state directories, schema marker, stale lock cleanup
   service.sh        single supervisor, 30 s cycle, log rotation
   uninstall.sh      stop, owned-rule cleanup, remove state
   action.sh         runs doctor.sh (module Action button)

scripts/common.sh         paths, logging, validation, rate parsing, tc resolution
scripts/hotspot.sh        interface selection, neighbour snapshot
scripts/qos_engine.sh     the only component that runs tc
scripts/connectivity.sh   local reachability test (gateway + one client)
scripts/device_manager.sh device records, delegates policy to qos_engine
scripts/analytics.sh      interface counters, daily aggregates
scripts/database.sh       versioned KEY=value persistence, backup/repair
scripts/doctor.sh         on-device diagnostic

webroot/index.html        WebUI entry
webroot/js/api.js         KernelSU bridge, command allowlist, validation
webroot/js/ui.js          the only event binder
webroot/js/charts.js      canvas daily-traffic chart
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
  1:10    global limit       htb rate <kbps>kbit ceil <kbps>kbit
  1:1xx   per-device limits  htb rate <kbps>kbit ceil <kbps>kbit
          filter parent 1: protocol ip prio <xx> u32 match ip dst <ip>/32 flowid 1:<xx>
```

Class minors are allocated from the device table (first free from 100), so two
addresses can never share a class. The old `100 + (last octet % 100)` scheme
collided.

When only BusyBox `tc` is available the engine installs a TBF root instead and
refuses per-device shaping with a message naming the missing capability. A
static iproute2 binary in `bin/tc` takes precedence over `/system/bin/tc`.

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
the apply put it there). Files-first ordering matters: if the process dies
mid-rollback, the next tick's reconcile converges toward the restored
(previous) policy files, not the bad policy. A rollback that finds the
live state still matches the snapshot (the apply was refused before any
mutation, e.g. a foreign qdisc) does nothing and reports the refusal.
Reconcile's own repairs are not guarded: reconcile re-applies the saved
policy, which already passed verification when installed.

**If the restore itself fails.** The fallback is fail open to no-limit,
loudly: the owned kernel rules are cleared and verified gone, `qos.error`
says the rollback failed and the rules were cleared, and the policy files
keep describing the previous policy so the next supervisor tick retries
the restore. This is PROVISIONAL — a safety trade-off (a half-installed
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

## Persistence

`/data/adb/ksu/scgkeg`, `0700` directories and `0600` files:

| Path | Content |
|---|---|
| `config/schema.version` | schema marker (1) |
| `config/settings.conf` | `interval`, `allow_replace_foreign` |
| `data/global.conf` | `LIMIT_KPS`, `LIMIT_KBIT`, `IFACE`, `MODE`, `TS` |
| `data/devices.conf` | `id\|ip\|mac\|state\|iface\|policy\|quota\|last_seen` |
| `data/qos.devices` | `ip\|kbps\|classid\|iface\|ts` |
| `data/qos.owner` | `iface`, `root`, `kind` |
| `data/qos.error` | last failure message |
| `data/qos.snapshot` | pre-apply snapshot (V2-N4): epoch, trigger, iface, requested rate, verbatim policy files, kernel capture |
| `data/qos.rollback.log` | one line per rollback / emergency cleanup, last 50 (V2-N4) |
| `data/clients.snapshot` | `ip\|mac\|state\|iface\|family` |
| `data/analytics.samples` | `ts\|iface\|rx\|tx`, 24 h retention |
| `data/analytics.daily` | `day\|iface\|rx_bytes\|tx_bytes`, 30 d retention |
| `run/` | `active_iface`, `service.lock`, `stop`, `analytics.last` |
| `log/` | `service.log`, `boot.log`, `uninstall.log`, rotated at 512 KiB |

Writes go through a temp file plus rename. Values are read by key with `sed`,
never `eval`ed.

## Analytics

`analytics.sh sample` reads `/sys/class/net/<iface>/statistics/{rx,tx}_bytes`,
appends a raw sample, folds the delta into today's row for that interface, and
prunes at most once an hour. Interface totals are never presented as per-device
usage.

## WebUI contract

`api.js` resolves the module directory (`/data/adb/modules/scgkeg`, falling back
to `/data/adb/modules_update/scgkeg`), detects which bridge shape the manager
exposes (callback `exec(cmd, options, cb)` or synchronous `exec(cmd)`), and runs
an allowlisted script with quoted arguments. In synchronous mode the command is
wrapped so exit status and stderr survive; the UI therefore shows real failures
instead of an empty success.

`ui.js` is the only file that binds events, and `index.html` loads it as a
module with an external stylesheet, so there is exactly one handler per control.

## Failure handling

Missing binary, no interface, non-root execution, foreign qdisc, unsupported
capability, tc rejection, verification mismatch and corrupt state all produce a
non-zero exit, a message on stderr, a line in `data/qos.error` and a UI notice.
The supervisor contains worker failures by running each worker as a separate
process.

## Extension points

- Per-device byte accounting: parse `tc -s class show` counters, or use
  nftables sets; never relabel interface totals.
- Full IPv6 per-device shaping (`protocol ipv6`, `match ip6 dst`) — see the
  IPv6 section below; detection and warning only in v1.3.3-mv1.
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
tc filter add dev <if> ingress protocol ip prio <10..99> u32 \
    match ip src <device>/32 police rate <kbps>kbit burst <bytes> drop
```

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
  reports dropped packets and bytes per slot, which is the raw material for
  per-device upload accounting in a later version.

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
- When the setting was changed (`data/offload.changed`: epoch plus the
  dmesg timestamp of the last IPA enable line at that moment) and when the
  hotspot last started (`run/hotspot_started`, written by `hotspot.sh
  reconcile` on a new interface).
- A `restart hotspot` warning when an IPA `enable=1` line appears in dmesg
  after the guard was set (`offload.sh restart-needed`, exit 0). With no
  change record — set before v1.3.3-mv1, or set by hand — any IPA line in
  the log triggers the same warning, because the setting only takes effect
  when the hotspot next starts.

The Measure verdict (`proof.sh`) is the only confirmation that a limit
holds: packets counted in the class at or below the limit. A "holding"
verdict with a stale IPA line and no restart warning is still only as good
as the window it measured.

## IPv6: detected and warned about, not shaped (v1.3.3-mv1)

Every limit this module installs matches IPv4 only (`protocol ip`,
`match ip dst` / `match ip src`). A client with a global IPv6 address can
therefore bypass its limit entirely, and nothing in the UI may pretend
otherwise.

What v1.3.3-mv1 does instead:

- `hotspot.sh` already records IPv6 neighbours in `clients.snapshot` with
  a family marker; `scgkeg_ipv6_unshaped()` (common.sh) lists the global
  ones — link-local `fe80::/10` and `::1` are excluded, they cannot carry
  internet traffic.
- `doctor.sh` warns `ipv6-unshaped` when such a client is connected, and
  `qos_engine.sh status` prints the same warning with the addresses.
- The WebUI devices hint says IPv6 traffic is not shaped.

What it does not do, deliberately: install an opt-in IPv6 filter. The `tc`
test double prints every filter as `protocol ip` and cannot distinguish an
`ip6` match, so a `protocol ipv6` filter would ship with no mock coverage
and could break the IPv4 path it shares. Full IPv6 shaping needs a mock
that models `ip6` filters (and a real-device check that the phone's `tc`
accepts `match ip6 dst`), and stays open.
