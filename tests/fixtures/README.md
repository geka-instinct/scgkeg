# Test fixtures — one directory per modelled device

Before C-C2 the suite modelled exactly one fictional device (Android 14 /
SDK 34 "Pixel Test", kernel 5.10.0-test, wlan0 upstream + wlan1 hotspot,
192.168.43.0/24). These fixtures let the suite exercise the devices the
module actually has to work on. Nothing here changes module behaviour:
fixtures are inputs to the mocks in `tests/mocks/`, loaded with
`load_fixture <name>` from `tests/lib.sh`.

## Naming convention

- Directory name: a lowercase slug (`reference`, `tensor-pixel`,
  `mediatek`, `samsung`, `android11`, `busybox-tc`, `no-tc`, `noroot`).
  A new fixture is a new directory; never edit the legacy defaults in
  `tests/lib.sh:write_fixtures` to model a second device.
- `load_fixture` starts from those legacy fixtures and overlays the
  fixture directory, so a fixture only carries what differs from the
  legacy device. Files that the mocks read directly:
  - `getprop` — `key=value` lines; a key absent from the file answers
    empty (that is how `android11` models "no `ro.soc.model` on SDK 30").
    Include every key `diag_export.sh` reads, plus the keys the
    detection work (C-C1) will need: `ro.soc.model`,
    `ro.board.platform`, `ro.vendor.build.version.sdk`,
    `ro.product.brand`, `ro.build.version.incremental`, `ro.build.flavor`.
  - `uname.a` / `uname.r` — the `uname -a` / `uname -r` lines.
  - `addrs`, `addrs6`, `links`, `default`, `getroute`, `routes.all`,
    `neigh.<iface>`, `iw.<iface>`, `linkstats.<iface>` — `ip`/`iw`
    outputs, same shapes as `write_fixtures` uses.
  - `dmesg`, `logcat` — full mock output for the command.
  - `ksud` / `magisk` — the `--version` / `-V` output. An empty
    `ksud.absent` / `magisk.absent` marker file makes the command fail
    (device has no such root manager).
  - `tcstate/` — seed files for the `tc` mock state (`$TC_STATE`):
    `qdisc.<dev>` (the root qdisc the device boots with),
    `ingressfilters.<dev>` (filters already on the ingress hook, e.g.
    netd's BPF offload filters at prefs 2/3 — seeded, never installed
    through the mock, which does not model `bpf` adds), `noise` (empty
    marker: the 4.14 `!!!Deficit` noise), `stats-order` (`old`/`new`,
    the two `tc -s` output shapes), `tc-version` (`tc -V` output),
    `busybox-tc` (empty marker: BusyBox tc, no htb/u32).
  - `remove-bin` — one binary name per line; `load_fixture` deletes it
    from the mock `$BIN` (the `no-tc` fixture).
  - Anything else (`manifest.txt`, `overlays`, `dnsmasq.leases`) is a
    fixture-level signal for future chunks' tests; no module code reads
    it yet, and its file must say so in a comment.
- `load_fixture` re-copies the mocks and resets the `tc` state, so
  fixtures are independent: loading one never leaks state into the next.

## Fixtures

| Fixture | What it models | Confidence |
|---|---|---|
| `reference` | Xiaomi 2209116AG (Redmi Note 12 Pro 4G, sweet2): sm6150, Android 17 / SDK 37, kernel 4.14.357-reforge, KernelSU ksud 3.4.2, hotspot `wlan2`, upstream `wlan0`, `tc` iproute2-ss171113, `mq` root, `!!!Deficit` noise, IPA offload line in dmesg, hotspot subnet 10.210.29.0/24 | **verified** on device (values) |
| `tensor-pixel` | Pixel 8 Pro (husky): Tensor G3 gs201, Android 16 / SDK 36, GKI kernel 6.12-android16, `brcmfmac`, BPF prefs 2/3 present, no `tetheroffload` in the manifest | modelled (reported/inferred) |
| `mediatek` | POCO X6 Pro (duchamp): mt6893, Android 14 / SDK 34, kernel 5.15, `mt66xx` driver, hotspot `ap0`, `tetheroffload` present in the manifest | modelled (reported/inferred) |
| `samsung` | Galaxy S24 (e1s): Exynos s5e9945, Android 15 / SDK 35, kernel 6.6, `brcmfmac`, hotspot `softap0`, Samsung overlay packages present, Magisk (no KernelSU), DEFEX line in dmesg | modelled (reported/inferred) |
| `android11` | Pixel 4a (sunfish): sm7150, Android 11 / SDK 30, kernel 4.19, **no `ro.soc.model`**, pref 2 only (IPv6 download BPF), legacy dnsmasq lease file present, Magisk | modelled (reported/inferred) |
| `busybox-tc` | Legacy device, but `tc` is the BusyBox applet: HTB-class trial fails, TBF trial passes | modelled (verified mechanism: BusyBox tc has no htb/u32) |
| `no-tc` | Legacy device with no `tc` binary at all | modelled |
| `noroot` | Pixel 7 (panther): Android 13 / SDK 33, neither KernelSU nor Magisk | modelled |

Values marked **verified** come from the reference device as measured in
the project (see `MEMORY.md` / the upload-bypass report). Every other
value is a plausible model, not a measurement: if a later chunk finds a
real value differs, fix the fixture and say so in the PR — do not bend
module code to match a fixture.
