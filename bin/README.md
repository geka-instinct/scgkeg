# bin/ — bundled `tc` slot

## Status: deferred — no bundled binary ships yet

No verified `tc` binary is bundled in this release. The slot, the
checksum harness and the doctor reporting exist (V2-J); the binary itself
is deferred until one can be built, verified and shipped. Do not drop an
unverified binary here and do not fetch one at install or runtime.

## Why a static `tc` does not work

`tc` qdiscs are plugins: the `tc` binary loads `q_<qdisc>.so` and
`f_<filter>.so` files with `dlopen` at runtime (iproute2 `tc/tc.c`,
`get_qdisc_handle`/`get_filter_handle` via `get_tc_lib()` in
`tc/tc_util.c`). A fully statically linked `tc` starts but cannot display
or change any queueing discipline, because there is nothing to load the
plugins from. The bundled form is therefore a **dynamic** build plus its
plugin files, not a static binary:

- `bin/tc` — the `tc` binary (arm64, built for Android/bionic or musl)
- `bin/tc.sha256` — the SHA-256 of `bin/tc`, one hex digest plus filename
- `bin/q_htb.so`, `bin/q_tbf.so`, `bin/f_u32.so`, `bin/m_police.so`, …
  — the qdisc/filter/action plugins the module uses
- `TC_LIB_DIR` — the engine sets it to the module's `bin/` when it runs
  the bundled `tc`, because iproute2 only looks in its compiled-in
  `LIBDIR` otherwise and `/usr/lib/tc` does not exist on Android.
  An explicitly set `TC_LIB_DIR` is respected.

## Selection order

`scgkeg_tc_resolve()` (`scripts/common.sh`) resolves once per process:

1. `SCGKEG_TC` — explicit override (tests, manual debugging)
2. `/system/bin/tc` — the ROM's tc; preferred when present, because a
   system binary kept current by the ROM must win over a bundled copy
   that can go stale (on the reference device this is iproute2-ss171113)
3. `$SCGKEG_ROOT/bin/tc` — the bundled fallback
4. KernelSU BusyBox `tc` applet (global TBF limit only, no htb/u32)
5. `tc` from `PATH`

Capability detection (`SCGKEG_TC_HTB`, police support) runs against
whichever binary is resolved, so a BusyBox `tc` is still refused for
per-device work even when a bundled binary is absent.

## Checksum rule

A bundled binary is only trusted with a checksum record: `bin/tc.sha256`
must hold the binary's SHA-256, `scgkeg_bundled_tc_status()` reports
`verified` / `mismatch` / `unverified` / `unchecked` / `absent`, the
doctor reports it as `bundled-tc`, `qos_engine.sh capabilities` prints
it as `tc_bundled=`, and `build.sh` refuses to package a `bin/tc`
whose checksum is missing or does not match. `tests/test_bundled_tc.sh`
covers the resolver order, the `TC_LIB_DIR` handoff and every checksum
state. The workflow does not verify the binary (workflow files are
off-limits to the connector); the check lives in `tests/` and `build.sh`,
both of which CI already runs.

## Build assessment (2026-12-04)

Checked in the build environment, before deferring:

- Source is fetchable: iproute2 6.9.0 tarball from kernel.org,
  `https://www.kernel.org/pub/linux/utils/net/iproute2/iproute2-6.9.0.tar.xz`,
  SHA-256
  `2f643d09ea11a4a2a043c92e2b469b5f73228cbf241ae806760296ed0ec413d0`.
  The source confirms the mechanism: `get_tc_lib()` honours `TC_LIB_DIR`
  (`tc/tc_util.c`), and the plugins the module needs exist in-tree
  (`tc/q_htb.c`, `tc/q_tbf.c`, `tc/f_u32.c`, `tc/m_police.c`).
  `libmnl` is optional for the core `tc` build (configure detects it).
- A musl cross toolchain is fetchable
  (`https://musl.cc/aarch64-linux-musl-cross.tgz` answers 200), which is
  the realistic build route (b): musl dynamic build + plugin `.so` files.
  The Android NDK route (a) was not attempted: no NDK is installed here
  and the download is ~1 GB.
- What is missing here: no Android NDK, no aarch64 cross compiler, no
  `qemu-aarch64` (no apt candidate in this environment), so a built
  binary could not be smoke-tested here.
- Transport: the GitHub snapshot-push used to publish branches rejects
  non-UTF-8 (binary) contents, so a binary cannot be pushed through
  that channel at all. Shipping a binary needs a binary-capable push
  (a `git push` from a machine with credentials, or a release-asset
  upload) plus the qemu smoke test above.

## Manual install (still supported)

If the phone has no usable iproute2 `tc`, drop an arm64 `tc` plus its
plugin `.so` files here and record the checksum:

```sh
sha256sum bin/tc > bin/tc.sha256
sh /data/adb/modules/scgkeg/scripts/qos_engine.sh capabilities
```

Check what the engine resolved:

```sh
sh /data/adb/modules/scgkeg/scripts/qos_engine.sh capabilities
sh /data/adb/modules/scgkeg/scripts/doctor.sh
```

`capabilities` prints `tc_source=` and `tc_bundled=`; the doctor prints
the `bundled-tc` line. A binary without a checksum record is reported
as `unverified` — add the record instead of ignoring the warning.
