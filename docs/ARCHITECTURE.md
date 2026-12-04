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
          filter parent 1: protocol ipv6 prio <xx> u32 match ip6 dst <ipv6>/128 flowid 1:<xx>
```

The IPv6 sibling filter points at the same class and prio as the IPv4
filter, so IPv4+IPv6 download share one cap: the two protocols together
cannot exceed the device rate. Upload is different — see the ingress
section below: each protocol gets its own police node at the same rate,
so upload is capped per protocol.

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
| `data/qos.error` | last failure message |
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
- Full IPv6 per-device shaping — shipped (see the IPv6 section below);
  what is still open is on-device verification of the capability probe
  and of the upload direction under the IPA-offload verdict.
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
