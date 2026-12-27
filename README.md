# SCGKEG

**Smart hotspot bandwidth control for rooted Android.** A KernelSU / KernelSU-Next
module that discovers the hotspot interface, shapes its traffic with `tc`, keeps
per-device limits, records interface analytics, and shows all of it in a WebUI
inside KernelSU Manager.

**Author:** GEKA (`@GEKA_EP`) · **Channel:** https://t.me/SCGKEG

> SCGKEG is a privileged networking tool. A wrong traffic-control rule can cut
> hotspot connectivity. Keep a root shell and a recovery path available.

## Status

The checked-out `main` tree declares v1.5.0 in `module.prop`. `CHANGELOG.md` also contains unreleased portal-trial work; do not assume that work is present in a published ZIP until it is tagged.

**What it does today.**

- Download is shaped: one HTB root, the global rate on the default class, one class per device at its own rate, an `fq_codel` leaf under every class, and a total class recomputed from the global rate plus the device rates, so a device limit above the global one still applies in full. That last property has a consequence worth stating plainly: a device with its own limit can exceed the global one, because the two are siblings under the total class rather than a cap over a set of children.
- Upload is policed on the ingress hook: a hotspot-wide catch-all cap, a per-device cap matched on source address, and the IPv6 siblings of both. Policing drops the excess instead of queueing it.
- Device limits are dual-stack: one filter per global IPv6 address, followed from the neighbour table, so a rotated privacy address gets a filter and the old one loses it. Download shares the device class across both protocols; upload is policed per protocol.
- Timed limits and soft-blocks (`timers.sh`): a rate, or a 1 kbit/s block, that expires after 90 s to 30 days, restores whatever was in force before it, and is never extended by a reboot.
- Per-device quotas (`quotas.sh`): daily, weekly or monthly byte windows per MAC, download throttled or soft-blocked with warnings at 80/90/100% and a reset at the cycle boundary, upload counted but reported only as a labelled lower bound.
- Every change is read back from kernel state before it is reported as applied. A change that cannot be verified is a failure written to `data/qos.error`, never a success.
- Ownership: the engine records the interface, root handle and qdisc kind it installed, replaces only kernel/Android default qdiscs, refuses a foreign one, and attaches to Android's existing `clsact` rather than adding a second ingress hook.
- Connection protection and rollback: snapshot, connectivity test, apply, kernel read-back, connectivity test again. A verification failure, or a post-apply failure after a passing baseline, restores policy files and kernel state together; a failed baseline never rolls back.
- The upload capability probe (`datapath_probe.sh`): police Sent bytes against the hotspot interface RX bytes over 30 s, recorded as `enforced`, `bypassed`, `partial` or `inconclusive`, so a limit the kernel never sees reads `NOT enforced` in status, doctor and the WebUI.
- The offload guard (`offload.sh`): while a limit exists it sets Android's `tether_offload_disabled` switch, which asks the tethering service to stop putting hotspot traffic on the hardware path, logs the observed value, the put result and the read-back, and gives the setting back when the last limit goes. The switch is a request, not a confirmation: the IPA driver can still turn the offload path on when the hotspot starts, and software cannot see whether it did, which is why `offload.sh status` prints `Confirmed: no` and why the traffic probe (`proof.sh`) is the only confirmation that a limit holds.
- Runtime environment detection: SDK, SoC, kernel and GKI, root manager, `tc` and `ip` versions and the state root, recorded once in `data/environment` for reporting, gating nothing.
- A device database (`device_manager.sh`): neighbour and DHCP-lease discovery, MAC as identity, names from the lease, and a refresh every cycle that only logs a real change.
- Analytics (`analytics.sh`): interface totals plus per-device byte counts from the class and police counters, keyed by MAC, as daily rows with 62-day retention, and `history devices-weekly` folding them into Monday-start weeks. The retention covers a whole monthly quota window, so a monthly usage total is exact rather than a sum of the days that happen to survive.
- Reporting: `doctor.sh` prints OK/WARN/FAIL per check, `proof.sh` measures whether a limit actually holds, and `status` gives each device's effective rate and its IPv6 coverage as `full`, `PARTIAL` or `unsupported`.
- One diagnostic bundle, from the KernelSU Action button, a WebUI button or the shell: interfaces and routes, qdisc/class/filter state in both directions, counters, capabilities, status, doctor output, analytics, the log and filtered `logcat`/`dmesg`.
- A WebUI inside KernelSU Manager that normalises every root manager's exec shape, refuses an unverifiable bridge loudly, names the manager it found, and never accepts a free-form command from the browser.
- `update.json` is regenerated by the release workflow from `module.prop` and the tag's download URL and committed back to main, so the version, the versionCode and the URL cannot drift apart.

**Next validation.**

- Validate the one-device captive-portal trial on a supported rooted phone before treating interception as ready for general use or release. Record registration, traffic exemption, trial expiry, and cleanup outcomes; the unreleased changelog explicitly says the full gate remains off until device proof.
- Keep read-back and regression tests for both pretty and hexadecimal `tc` filter output. Those checks exercise parsing and reconciliation, but do not prove that a vendor kernel enforces the IPv6 match.
- Address the detection and offload-restart warnings described under **Limits and what remains unverified**.
- Keep the published status and roadmap synchronized with `module.prop`, `CHANGELOG.md`, and the current tests; the older issue list below this section had fallen behind fixes already in the tree.

**Limits and what remains unverified.**

- The code and mock tests cover IPv6 filter matching/read-back and preserve the IPv6 upload catch-all failure details. Quota-day and diagnostic-export timestamps use UTC. These are software-level checks, not proof of on-device IPv6 or quota accuracy; see `CHANGELOG.md` and the relevant tests for the fixes.
- Upload is policed per protocol, so a dual-stack device can upload up to twice its configured rate in total. Download has no such asymmetry.
- The global limits bound traffic that has no device limit of its own, not the whole hotspot. On upload the global catch-all police filter sits at prio 999 and a device's own police filter at 10-99, and a u32 filter with an action is terminal, so device upload traffic never reaches the catch-all and its counter stays at zero for that traffic. A hotspot whose devices all carry their own limits can carry more than the global rate in total. Making the global limit bind over the device limits means putting the device classes under the global cap class and moving the global police ahead of the device filters: a change to the hierarchy, not a setting, and it is not in this tree.
- Hardware tethering offload can bypass upload policing on some devices. The offload guard requests Android to disable offload, but does not confirm the hardware path; consult the datapath probe and `proof.sh` rather than assuming enforcement.
- With only BusyBox `tc`, the engine supports a global limit but not per-device control.
- After the hotspot-detection grace cycles, `hotspot.sh reconcile` still emits "no hotspot interface detected" on each supervisor tick (30 seconds by default); `service.sh` suppresses only its own separate waiting log. The offload restart warning can also remain after restart: `scripts/offload.sh` compares the latest IPA log timestamp to the fixed timestamp recorded when the guard was set, and does not advance that baseline after a restart.
- Hardware validation remains limited: the Xiaomi 2209116AG (Redmi Note 12 Pro 4G), Android 17, kernel 4.14.357-reforge established hotspot/qdisc details and ran v1.3.4 IPv4 ingress commands. That test did not establish current-release portal behavior, IPv6 enforcement, quota accuracy, or that any cap holds under real load. Vendor kernels, SELinux contexts, and Android tethering qdiscs may differ. Run `doctor` first and keep a recovery path available.

## Requirements

| Requirement | Why |
|---|---|
| Root + KernelSU or KernelSU-Next | module lifecycle, WebUI bridge |
| `/system/bin/ip` | interface and neighbour discovery (present on Android) |
| iproute2 `tc` | traffic control. `/system/bin/tc` if your ROM ships it, a static `tc` in `bin/tc`, or BusyBox `tc` for global limits only |
| Android 9+ | the scripts only use toybox/BusyBox utilities |

BusyBox's `tc` applet implements a subset: `qdisc ... tbf` works, but `class ...
htb` and `filter ... u32` do not (checked against BusyBox `networking/tc.c`).
With only BusyBox tc you get the global limit and an honest error for
per-device limits. Drop a static iproute2 `tc` into `bin/tc` to enable the rest.

## Install

1. Download `the latest scgkeg-vX.Y.Z.zip` from Releases (or build it: `./build.sh`).
2. KernelSU Manager → Modules → Install from storage → pick the zip.
3. Reboot.
4. Open the module's WebUI from the module card, or run the diagnostic first:

```sh
su -c 'sh /data/adb/modules/scgkeg/scripts/doctor.sh'
```

Do **not** download the repository as a ZIP and install that: GitHub wraps the
files in a folder, and KernelSU refuses a module without `module.prop` at the
archive root. Use the release artifact or `./build.sh`.

## Quick start

```sh
# what does this phone support?
su -c 'sh /data/adb/modules/scgkeg/scripts/qos_engine.sh capabilities'

# 1 Mbit/s for the whole hotspot
su -c 'sh /data/adb/modules/scgkeg/scripts/qos_engine.sh apply-global 1M'

# 256 kbit/s for one client
su -c 'sh /data/adb/modules/scgkeg/scripts/device_manager.sh apply 192.168.43.5 256'

# 512 kbit/s of upload for the whole hotspot, and 128 kbit/s for one client
su -c 'sh /data/adb/modules/scgkeg/scripts/qos_engine.sh apply-global-up 512'
su -c 'sh /data/adb/modules/scgkeg/scripts/qos_engine.sh apply-device-up 192.168.43.5 128'

# what is actually installed right now
su -c 'sh /data/adb/modules/scgkeg/scripts/qos_engine.sh status'

# remove everything this module owns
su -c 'sh /data/adb/modules/scgkeg/scripts/qos_engine.sh cleanup'
```

Rates: a plain number or `K`/`k` means kbit/s, `M`/`m` means 1024 kbit/s, and
decimals are allowed (`1.5M` = 1536 kbit/s).

## Commands

| Script | Commands |
|---|---|
| `hotspot.sh` | `detect`, `gateway`, `list`, `reconcile`, `status` |
| `qos_engine.sh` | `capabilities`, `apply-global RATE [IFACE]`, `clear-global`, `apply-global-up RATE [IFACE]`, `clear-global-up`, `apply-device IP RATE [IFACE]`, `remove-device IP`, `apply-device-up IP RATE [IFACE]`, `remove-device-up IP`, `reconcile`, `cleanup`, `emergency-cleanup`, `status`, `device-counters [IFACE]` |
| `connectivity.sh` | `test [GATEWAY] [CLIENT-IP]`, `probe` |
| `device_manager.sh` | `refresh`, `list`, `apply IP RATE [IFACE]`, `remove IP`, `clear`, `status` |
| `analytics.sh` | `sample`, `status`, `devices`, `history raw\|daily\|devices`, `prune` |
| `database.sh` | `init`, `get FILE KEY`, `set FILE KEY VALUE`, `delete FILE KEY`, `list FILE`, `backup`, `repair`, `migrate` |
| `doctor.sh` | no arguments: full diagnostic, exit 1 if a check failed |
| `diag_export.sh` | `[OUTDIR]`: write one diagnostic bundle (default `/sdcard/Download`) |

## How it works

```
root qdisc 1: htb default 10
  class 1:10        global limit (traffic without its own class)
    fq_codel 10:    leaf AQM under the default class
  class 1:1xx       per-device limit, matched by u32 on destination IPv4
    fq_codel <xx>:  leaf AQM under each device class
```

Every operation follows the same shape: validate, check ownership, change,
then read the kernel state back. A change that cannot be verified is reported
as a failure and written to `data/qos.error`.

**Ownership.** The engine records the interface, root handle and qdisc kind it
installed. Before touching a root qdisc it checks whether that qdisc is a
kernel/Android default (`noqueue`, `pfifo_fast`, `fq_codel`, `fq`, `pfifo`,
`mq`, `mqprio`) or its own. Anything else is refused rather than overwritten,
because replacing another tool's qdisc can break it silently.

**Interface choice.** The hotspot interface is the one the phone's own traffic
does *not* leave through. Android keeps no default route in the main table, so
detection asks the kernel directly (`ip route get 1.1.1.1`, then
`ip route show table all`), then scores the remaining candidates on kernel
evidence (`iw` link type, hostapd socket, associated stations, the gateway's
subnet). Nothing is configured: no interface name is stored as an input, and the
choice is made again on every cycle.

**Multiqueue roots.** Wi-Fi interfaces usually carry an `mq` root qdisc, which
the kernel refuses to modify in place (`Exclusivity flag on, cannot modify`).
The engine deletes it, installs its own root, and verifies the result. Android's
`clsact` qdisc already owns handle `ffff:`, so upload policing attaches to that
existing hook instead of adding an `ingress` qdisc, and it is never deleted.

**Reconciliation.** The service loop wakes every 30 s, refreshes discovery,
re-applies the saved policy only if the live state drifted, and samples
analytics. Nothing is re-applied while the kernel already matches, so the qdisc
is not churned and flash is not rewritten every cycle. The loop only writes a
log line when something actually changed.

**Connection protection & automatic rollback.** Before an apply changes
anything, the engine snapshots the policy in force (`data/qos.snapshot`),
then runs a connectivity test (upstream gateway + one reachable client,
`scripts/connectivity.sh`), applies the policy, verifies the kernel rules by
read-back, and runs the connectivity test again. If the kernel verification
fails, or the connectivity test fails when the identical baseline passed,
the previous policy is restored — policy files and kernel state together,
under the same lock — and the reason is logged to `data/qos.rollback.log`
and `data/qos.error`. A failed baseline or an inconclusive test never rolls
back: the test cannot tell a broken apply from a broken upstream, so the new
policy stays and the warning is logged. The test proves local reachability
only, never "the client has internet", and never judges whether a limit
holds — that is `proof.sh`. `settings.conf: rollback_auto=0` disables
automatic rollback (warnings only). If restoring the previous policy itself
fails, the fallback is fail open to no-limit, loudly, and the policy files
keep describing the previous policy so the next tick retries the restore.
`qos_engine.sh emergency-cleanup` (manual only) removes the module's own
rules and the policy files that describe them, and never touches a foreign
qdisc or filter.
**Leaf queueing.** Every HTB class carries a `fq_codel` leaf qdisc, so the
queue under a limit is managed by an AQM instead of growing unbounded (the
v1.3.3-mv1 diagnostic showed ~182 KB backlog / ~1.6 s queueing at 880 kbit/s
with no leaf). The leaf is capability-gated: on a kernel without fq_codel the
class still shapes without one, the apply never fails, and `doctor.sh`
reports it (`fq-codel`). A missing leaf is restored by the reconcile cycle
without rebuilding the tree.

## WebUI

A Refresh button in the header re-reads the current view on demand, and the
line beside it says when the data on screen was fetched (`Updated 15:42:07`),
so you never have to guess whether what you see is current.

Dashboard (interface, limit, mode, devices, ownership), Devices (per-client
rate controls), Analytics (daily traffic chart), Administration (doctor,
capabilities, QoS state, log, settings, backup, diagnostic export). The page talks to the scripts
through the KernelSU WebUI bridge and never accepts a free-form shell command
from the browser.

## Diagnostics

When something misbehaves, export a bundle and send that file:

- KernelSU manager → module → **Action** button, or
- WebUI → **Administration** → *Export diagnostic bundle*, or
- `su -c 'sh /data/adb/modules/scgkeg/scripts/diag_export.sh'`

The bundle is one text file at `/sdcard/Download/scgkeg-diag-<timestamp>.txt`
with the device and kernel build, root manager and module version, the module
state tree and config, interfaces and routes, `tc` qdisc/class/filter state for
every interface in both directions, `tc -s` counters, engine `capabilities` and
`status`, the client list, full `doctor.sh` output, analytics, the module log,
and `logcat`/`dmesg` lines filtered to tc, qdisc, wlan and hotspot.

It contains the **IP and MAC addresses of hotspot clients**. That is what makes
it useful for diagnosis, and it is why you should look at it before sending it
to anyone you do not trust. Secrets are never included: the WebUI token file
and any file whose name looks like a token, password or key is skipped (and
marked as skipped). Each section is capped at 400 lines (`SCGKEG_DIAG_LINES`).
The export only reads; it never changes tc state.

## Troubleshooting

Start with `doctor.sh`. It prints `OK` / `WARN` / `FAIL` per check, and the
diagnostic bundle above contains its full output.

| Symptom | Cause | Fix |
|---|---|---|
| `no traffic-control binary found` | no iproute2 `tc` and no BusyBox `tc` applet | put a static `tc` in `bin/tc` |
| `ip is missing or not executable` | the module could not resolve an absolute `ip` | `command -v ip`; put a static `ip` in `bin/` if it is genuinely absent |
| `Exclusivity flag on, cannot modify` | an `mq` root qdisc is in the way | update to v1.2.2 or later; the engine now clears it first |
| Limit applied to the wrong Wi-Fi interface | name/address-order guess | v1.2.3 scores candidates on evidence; run `sh scripts/hotspot.sh explain` or read the diagnostic bundle |
| Limit disappeared after a Wi-Fi reset | live qdisc no longer matched the record | v1.2.3 re-checks the live state every cycle and restores it |
| `File exists` when adding an ingress qdisc | netd already put a `clsact` qdisc on the interface | same: v1.2.2 attaches to the existing `clsact` instead |
| the phone's own Wi-Fi slows down instead of the clients | detection picked the station interface | `hotspot.sh explain` shows every candidate and why it was kept or dropped; send the diagnostic bundle |
| `per-device shaping needs iproute2 tc` | BusyBox tc only | same |
| `refusing to replace foreign root qdisc` | another tool owns the root qdisc | inspect with `tc qdisc show dev <iface>`; set `allow_replace_foreign=1` in `config/settings.conf` only if you know it is safe |
| limit shows as applied but speed is unchanged | shaped the wrong interface, or the traffic egresses elsewhere | `hotspot.sh status`, then check `qos_engine.sh status` shows the same interface |
| nothing at all happens | module disabled or service not running | check `log/service.log`, then `ls /data/adb/ksu/scgkeg/run` |

## State and logs

Everything lives under `/data/adb/ksu/scgkeg`:

```
config/schema.version   config/settings.conf
data/global.conf        data/devices.conf      data/qos.devices
data/qos.owner          data/qos.error         data/clients.snapshot
data/analytics.samples  data/analytics.daily
run/active_iface        run/service.lock       run/stop
log/service.log         log/boot.log           log/uninstall.log
```

Files are `0600`, directories `0700`, and writes are atomic (temp file plus
rename). Values are read by key, never evaluated as shell code.

## Uninstall

Remove the module in KernelSU Manager. `uninstall.sh` stops the supervisor, asks
the QoS engine to remove only the rules it recorded, and then deletes the state
directory. If the engine is missing it leaves traffic-control state untouched
instead of guessing.

To reset without uninstalling:

```sh
su -c 'sh /data/adb/modules/scgkeg/scripts/qos_engine.sh cleanup'
```

## Upload limits

Download is shaped: the hotspot interface's egress queues packets and schedules
them, so a limit slows traffic down. Upload from a connected device arrives on
that interface's ingress, where the kernel cannot queue, so it is **policed**:
packets above the rate are dropped. That keeps the cap real, but a policed
connection loses the excess instead of buffering it, which is what TCP expects
anyway. Policing needs iproute2 `tc` (the `police` action and `u32` match);
BusyBox cannot do it and the engine says so.

```sh
# catch-all upload cap, evaluated after the per-device filters
su -c 'sh /data/adb/modules/scgkeg/scripts/qos_engine.sh apply-global-up 512'
# one device, matched on source address
su -c 'sh /data/adb/modules/scgkeg/scripts/qos_engine.sh apply-device-up 192.168.43.5 128'
su -c 'sh /data/adb/modules/scgkeg/scripts/qos_engine.sh status'
su -c 'sh /data/adb/modules/scgkeg/scripts/qos_engine.sh clear-global-up'
```

## IPv6 (dual-stack)

Limits are dual-stack. A device limit installs an IPv6 filter next to its
IPv4 filter, one per global IPv6 address of the device (the neighbour
table is the source of truth, so a rotating privacy address is followed:
the new address gets a filter, the old one loses it). Download shares one
HTB class with IPv4, so IPv4+IPv6 download together cannot exceed the
device rate. Upload is policed per protocol — the IPv4 and IPv6 police
nodes each enforce the policy rate, so a device using both protocols can
upload up to twice the rate in total.

Whether the phone's `tc` accepts IPv6 filters at all is probed live
before any install: a throwaway filter matching only `2001:db8::1` is
installed, verified and removed. If the probe fails, IPv4 limits work
unchanged and IPv6 is reported as `ipv6-unsupported`, never as shaped.
`status` and the doctor report per-device coverage (`full` / `PARTIAL` /
`unsupported`); setting `strict_dual_stack=1` in `settings.conf` makes
the doctor fail a partially limited device instead of warning. Only
global unicast addresses (`2000::/3`) are shaped — link-local, ULA and
multicast are excluded. On-device verification of the IPv6 path is still
pending (device testing is paused); IPv6 upload enforcement waits for
the IPA-offload verdict, like IPv4 upload.

## Updates

`module.prop` carries `updateJson`, which points at `update.json` in this repo,
so KernelSU Manager can offer the next release itself. `./build.sh --zip-url URL`
regenerates `update.json` from `module.prop`, so the version, the versionCode
and the download URL cannot drift apart.

## Limitations

- Per-device limits need iproute2 `tc` and are dual-stack: an IPv6 filter
  per global IPv6 address sits next to the IPv4 filter at the same class
  (download) or prio (upload).
- Upload limits are policing (drop), not shaping. Upload is capped per
  protocol: the IPv4 and IPv6 police nodes each enforce the policy rate,
  so a device using both protocols can upload up to twice the rate in
  total. Download has no such asymmetry — both protocols share one HTB
  class.
- Whether the phone's `tc` accepts IPv6 filters is probed live at apply
  time; if it does not, IPv4 limits still work and IPv6 is reported as
  unsupported, never as shaped. On-device verification of the IPv6 path
  is still pending (device testing is paused).
- Analytics are interface totals, plus per-device byte counts keyed by MAC
  (`analytics.devices`, daily rows): download from the HTB class counters,
  upload from the ingress police counters. A device that moves to a new
  address keeps its history; the catch-all upload slot and netd's BPF slots
  are never attributed to a device. With only BusyBox `tc` there are no
  per-device counters.
- Global and per-device limits share one HTB root; changing the global limit
  re-applies device classes.
- Daily/weekly/monthly quotas per device (MAC-keyed): download is enforced
  (throttle or soft-block at 1 kbit/s) with warnings at 80%/90%/100% and
  automatic reset at the cycle boundary; upload usage is shown only as a
  labelled lower bound ("policed traffic only") and takes no action until
  the upload offload bypass is fixed. Quotas are IPv4-only. Commands:
  `quotas.sh set|get|list|usage|status|grant|clear|tick`.
- Replacing Android's own tethering qdisc can interfere with the system's
  tethering accounting. The default is to refuse; use with care.

## Development

```sh
./build.sh                 # syntax gate + dist/scgkeg-<version>.zip + SHA-256
for t in tests/test_*.sh; do TEST_SH=/bin/sh sh "$t"; done
```

Tests run anywhere POSIX `sh` exists: they mock `ip`, `tc` and `id`, and cover
rate parsing, interface selection, neighbour parsing, hierarchy building,
ownership refusal, idempotent reconcile, per-device allocation, analytics
aggregation and persistence, and per-device byte accounting (counter
parsers, delta folding, reset handling, MAC-keyed history).

CI (`.github/workflows/build.yml`) runs the syntax check, ShellCheck, the tests
and the build on every push, and attaches the zip to a GitHub release on a `v*`
tag. To publish an update channel, build with
`./build.sh --update-json https://raw.githubusercontent.com/<user>/<repo>/main/update.json`.

## License

GPL-3.0. See [`LICENSE`](LICENSE).

## References

1. KernelSU module guide — https://kernelsu.org/guide/module.html
2. KernelSU module WebUI guide — https://kernelsu.org/guide/module-webui.html
3. KernelSU module configuration — https://kernelsu.org/guide/module-config.html
4. `tc-htb(8)` and `tc-tbf(8)` — iproute2 manual pages
5. BusyBox `networking/tc.c` (applet scope) — https://github.com/mirror/busybox/blob/master/networking/tc.c
