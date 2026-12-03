# Changelog

## v1.1.0 — first working release

### Fixed (why v1.0.0 could not work)

- **The global limit was always refused.** The engine treated any existing root
  qdisc as foreign, but a live interface always has one (`fq_codel`,
  `pfifo_fast`, `noqueue`, ...). Kernel/Android defaults are now replaceable;
  only an unknown, non-owned qdisc is refused.
- **Per-device shaping was unreachable.** The global path only installed TBF
  and the device path required HTB, so no device limit could ever be applied.
  Both now share one HTB hierarchy (`1:` with the global class `1:10`).
- **Device class collisions.** Classes were `100 + (last octet % 100)`, so
  `192.168.43.1` and `192.168.43.101` shared one class. Classes are allocated
  from the device table and never collide.
- **`remove-device` returned failure on success** (exit status inverted).
- **`api.cgi` could never start**: it resolved `common.sh` as
  `<module>/../scripts/common.sh`. KernelSU has no CGI runner anyway, so the
  file is gone and the WebUI uses the exec bridge only.
- **Interface detection read the wrong field** of `ip -o -4 addr show` (it took
  the broadcast address), so the private-address preference never matched and
  selection fell through to hardcoded names. It now parses the interface name
  and skips the default-route interface.
- **IPv6 neighbours became fake devices**, and `FAILED` neighbour entries
  without a MAC were listed as clients.
- **Reconcile churned the qdisc every 5 seconds**, dropping packets and
  rewriting state files thousands of times a day. It now compares live state
  and only acts on drift, with a 30 s default interval.
- **Analytics "daily" was never aggregated** and the raw file was rewritten on
  every sample. One row per day per interface now, pruned hourly.
- **Unbounded service log.** Rotated at 512 KiB.
- **Errors were invisible from the CLI.** They now go to stderr and to
  `data/qos.error`.
- **`updateJson` pointed at a 404** (`main` branch, no `update.json`). Removed
  from `module.prop`; `build.sh --update-json URL` sets a real one.
- Duplicate `module/` copies of the boot scripts, empty `docs/Vv`,
  `webroot/js/00` and a leftover "greet" workflow are gone.

### Added

- `scripts/doctor.sh` (+ `action.sh`): one-command on-device diagnostic for
  root, tc kind, htb support, interface, ownership and saved state.
- `qos_engine.sh capabilities`: machine-readable capability report.
- Real HTB hierarchy with per-device classes, verified by reading kernel state
  back after every change.
- `bin/tc` hook for a static iproute2 binary.
- WebUI rewritten: one event path, external CSS/JS, traffic chart, per-device
  rate controls, doctor output, settings, backup.
- `build.sh` producing a correctly-rooted flashable zip with a SHA-256.
- CI: syntax check, ShellCheck, tests, artifact upload, release on tag.
- Off-device test suite (86 assertions) with mocked `ip`/`tc`/`id`.

### Known limitations

- Per-device shaping needs iproute2 `tc`; BusyBox `tc` cannot do htb/u32.
- Per-device limits match IPv4 destinations only.
- Analytics are interface totals, not per-device byte counts.
- Nothing here has run on a real rooted device yet: the tc sequences are
  validated against a mock, not a kernel.
