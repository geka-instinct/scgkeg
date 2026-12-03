# Response to the third-party review

A reviewer read the project statically and produced "Full report on the SCGKEG
project" (3 December 2026). Every claim was checked against the code, not
against the review's own summary. This file records what is right, what is
wrong, and what changed because of it.

The review covers two things: the `Hi-geka` branch (v1.0.0, the version that
could not work) and the `Geka-ep-patch-1` branch, which carries a separate
`SCGKEG-v4.4.1.0-FINAL-Module.zip`. It does not cover v1.1.0, which was
published after it was written.

**26 claims checked: 22 correct, 2 wrong, 1 partly right, 1 unverifiable.**

## Claim by claim

| # | Claim (paraphrased) | Verdict | Evidence |
|---|---|---|---|
| 1 | `service.sh` computes the module path one level too high, so the worker scripts are never found; same in `uninstall.sh` and `module/service.sh`, and `api.cgi` uses `../scripts` | Correct | `service.sh:11-13`, `uninstall.sh:10-11`, `module/service.sh:11-12` all set `ROOTDIR=${MODDIR%/*}` and then `SCRIPTDIR="$ROOTDIR/scripts"`; `api.cgi:16` resolves `$ROOTDIR/../scripts/common.sh` |
| 2 | `hotspot.sh:40` reads the broadcast address as the interface name | Correct | the `read` list is `_ _ _ cidr _ iface _`, so field 6 (the broadcast address) lands in `iface` |
| 3 | The interface test passes only because detection falls back to a hardcoded list, and that list contains `wlan0` | Correct | `hotspot.sh` falls through to `wlan1 ap0 softap0 softap wlan0 ...`; the test fixture only ever exercises the fallback |
| 4 | The engine rejects any root qdisc it did not record, and stock interfaces always have one | Correct | `qos_engine.sh:111-115` |
| 5 | Per-device shaping is unreachable: the global path installs TBF while the device path requires HTB | Correct | `qos_engine.sh:118-126` (TBF), `:174-199` (HTB required) |
| 6 | The project's own architecture doc says the HTB hierarchy is still an open decision | Correct | `docs/ARCHITECTURE.md:138` - "the next major implementation decision is the HTB hierarchy" |
| 7 | Device class numbers collide (`100 + last_octet % 100`) | Correct | `qos_engine.sh:164-172`; `192.168.43.1` and `192.168.43.101` share `1:101` |
| 8 | `index.html` duplicates the logic that also lives in `ui.js` and imports a `kernelsu` module | Correct | inline `<script type="module">` at `index.html:52-101`; `import("kernelsu")` at line 60 |
| 9 | `index.html:81` and `ui.js:77` subtract a header row, so a device may be counted as missing | **Wrong** | `device_manager.sh list_devices()` prints `ID\|IP\|MAC\|STATE\|INTERFACE\|POLICY\|QUOTA\|LAST_SEEN` before the records, so skipping the first line is correct |
| 10 | The remove button is built with `innerHTML` without escaping the data | Correct | `index.html:89` interpolates `ip` into a table cell |
| 11 | `updateJson` points at an `update.json` that does not exist | Correct | `module.prop` points at `.../main/update.json`; the default branch is `Hi-geka` and no `update.json` exists (HTTP 404) |
| 12 | The lifecycle files exist twice, identical | Correct | `service.sh`, `post-fs-data.sh`, `uninstall.sh` are byte-identical to their `module/` copies |
| 13 | The tests only run on Android (`/system/bin/sh`, Android paths) | Correct | all three test scripts start with `#!/system/bin/sh` |
| 14 | CI is a greeting template with no tests | Correct | `.github/workflows/manual.yml` is the "Manual workflow / Person to greet" template |
| 15 | `common.sh:13` falls back to `$PWD` when the root is not set | Correct | `SCGKEG_ROOT=${PWD:-/data/adb/modules/scgkeg}` |
| 16 | Kilobytes and megabytes are computed differently and the units sent to `tc` should be confirmed | Partly | `M` is 1024 kbit by design and documented, and the engine always hands `tc` a plain `${kbps}kbit`, so the units are consistent; it is a documentation question, not a defect |
| 17 | `device_manager.sh:73` greps a device id without escaping it | Correct | `grep -q "^${oid}\|"` - the id is interpolated into a regular expression |
| 18 | Analytics uses `date -d "@..."`, computes rates it never uses, and prunes on every sample | Correct | `analytics.sh:98`; `rx_rate`/`tx_rate` are computed at `:94-97` and never printed; `prune` runs at the end of every `sample` |
| 19 | `uninstall.sh:82` deletes the state folder even if rule cleanup failed | Correct | `rm -rf "$STATE_DIR"` runs unconditionally after the cleanup call |
| 20 | The service loop resets everything every 5 seconds | Correct | `service.sh` runs `reconcile` then `sleep "$INTERVAL"` with a 5-second default |
| 21 | The IPv6 branch in `hotspot.sh` does nothing | Correct | `case "$address" in *:*) : ;;` is a no-op, so IPv6 neighbours become device records |
| 22 | The zip in `Geka-ep-patch-1` runs a web server on `0.0.0.0:8080` with no protection | Correct | `webroot/server.py:443` binds `('0.0.0.0', 8080)`; `subprocess.run` at `:129`; `do_GET`/`do_POST` with no authentication of any kind |
| 23 | `scgkeg.sh:146` uses a here-string, which a POSIX shell rejects | Correct | `dash -n scgkeg.sh` stops at line 146 with "Syntax error: redirection unexpected" |
| 24 | The zip's `updateJson` points at `GEKA-EP/SCGKEG`, which is not this repository | Correct | `module.prop` in the zip; that URL returns 404 |
| 25 | `system/bin/scgkeg` is a binary whose source cannot be confirmed | **Wrong** | it is a UTF-8 shell script starting `#!/system/bin/sh`, readable in full; nothing in the zip is a compiled binary |
| 26 | Choosing one version and rebuilding on a simpler design halves the work | Unverifiable | an estimate; the review says so itself |

## What was already fixed before the review landed

v1.1.0 (published before this review arrived) fixed claims 1-8, 10-15, 17-21:

- one tree, one shared `common.sh`, no duplicate lifecycle files, no `api.cgi`;
- interface detection parses the real field and skips the default-route
  interface, and the test now fails if detection is wrong;
- kernel/Android default qdiscs are replaceable, only unknown ones are refused;
- one HTB hierarchy (`1:` root, `1:10` global, `1:1xx` per device) so
  per-device shaping is reachable, with per-device class allocation from a
  table instead of the last octet;
- state is read back from the kernel after every change;
- `updateJson` was removed rather than pointing at a 404;
- tests run on any POSIX shell with mocked `ip`/`tc`/`id`, and CI runs them.

## What this release (v1.2.0) adds from the review

| Review item | What changed |
|---|---|
| Upload needs ingress policing or IFB, and should be designed in from the start (section 6) | Implemented as ingress policing: `apply-global-up`, `apply-device-up`, `remove-device-up`, `clear-global-up`, reconciled and verified like the egress side, exposed in the WebUI |
| Keep one shared path definition, never the working directory (5.3, section 6) | `common.sh` derives the root from the calling script and confirms it against `module.prop`; `/data/adb/modules/<id>` is the last resort. A test runs the engine from `/` |
| Do not delete state before you know cleanup succeeded (4.8, section 7) | `uninstall.sh` keeps the state folder when cleanup fails, writes `run/cleanup.pending`, and logs the next step |
| `updateJson` must point at a real file (section 6) | `update.json` is generated by `build.sh --zip-url`, `module.prop` carries the real URL, and a test asserts the two agree |
| Escape data in the WebUI (4.6) | The remaining interpolated `innerHTML` assignments were replaced with DOM construction; a lint test fails if one comes back |
| Run `sh -n` with `dash` and keep the shell POSIX (5.5, section 6) | `build.sh` and a lint test parse every script with the host shell; the lint test also bans here-strings and GNU-only `date` |

## Still open

- **Nothing has run on a real rooted device.** Every tc sequence in this repo
  is validated against a mock. `doctor.sh` exists so the first on-device run
  produces a readable diagnostic instead of a silent failure.
- Per-device limits match IPv4 only, in both directions.
- Analytics are interface totals; per-device byte counts would come from
  `tc -s` counters.
- No quota enforcement yet.
- **The `Geka-ep-patch-1` branch is untouched.** Its `server.py` listens on all
  interfaces without authentication and can run commands; that branch should
  be deleted or fixed by the repository owner. This project deliberately has no
  network listener at all: the WebUI runs inside the KernelSU manager's bridge.
