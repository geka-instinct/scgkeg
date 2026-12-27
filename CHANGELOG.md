# Changelog

## Unreleased

### Fixed

- **The upgrade guard uses the resolved tools.** Two `ls` calls in `upgrade_guard.sh` were bare, so the project's own tool-resolution test failed on this branch: a module that ships its own BusyBox and resolves `ls` to it must not fall back to whatever `ls` happens to be on `PATH` in the one place that prunes backups. The same fix covers the status command's listing.

- **Fair sharing no longer records a share the engine refused.** The apply printed a failure per device and then recorded the share as applied and wrote an apply record, so a pass where nothing reached the kernel still put a share on the page and in the audit trail. The device rows are now read from a file rather than a pipe, because a pipeline runs the loop in a subshell and the counters that decide this were unreadable there. If no device accepts the share, nothing is recorded and the pass fails; if some accept it, the state records how many refused, status says the share is only partly applied, the pass fails, and the next tick retries. `tests/test_fairshare_honesty.sh` fails on the old code in 11 of its 15 assertions and passes on this one.

- **An undo can no longer delete policy it never captured.** The undo point copied only the policy files that existed when it was taken, and the restore removed every policy file it had no copy of, so "this file did not exist then" and "this file was not captured" were the same thing. A change to the global limit could therefore delete a device's limit and report the undo as done. The point now carries a list of every policy file with whether it existed, the restore follows that list and nothing else, and a point from before the list is refused instead of guessed at. Three swallowed failures are now reported: a capture that fails leaves no point and says so, a point that cannot be promoted no longer turns a successful change into a reported failure but says the undo point is missing, and a reconcile that fails after a restore is a partial undo rather than a success. `tests/test_undo_files.sh` fails on the old code in 7 of its 11 assertions.

- **A schedule pass no longer reports a policy change it did not make.** The tick applied the window's limits and then recorded the window as applied and wrote a start record, whatever the engine said, and the same in reverse when a window ended: a restore that failed still cleared the state and recorded an end. A window whose limit did not reach the kernel is now recorded as partly applied with the half that failed, the pass returns a failure, the audit trail says `schedule.partial`, and the next pass retries only that half. A window that ends without the policy coming back keeps its state so the next pass retries, and records `schedule.end-failed` instead of an end. The page shows the partly-applied line rather than "in force". Found in review, reproduced with an engine that always fails, and `tests/test_schedule_honesty.sh` fails on the old code (12 of its 18 assertions) and passes on this one.
- **A report that cannot read the usage file says so.** The heaviest-devices report and the CSV export piped the read through sort and head, so the pipeline's status was the last command's and an unreadable file looked like a week with no usage. The read is now separated from the formatting, and a read that fails says the file could not be read rather than reporting an empty period.
- **The captive portal probe page is served by BusyBox httpd's E404 target.** BusyBox never executes an E404 target as CGI, so a probe got a generic 404 and the page could not appear. The E404 target is now the static `probe.html`, which refreshes to `/cgi-bin/register?from=probe`; the known probe paths (`generate_204`, `gen_204`, `hotspot-detect.html`, `ncsi.txt`, `connecttest.txt`, `success.txt`, `canonical.html`) are static files too, and the build fails if any of them is missing.

- **A held fair-share pass is settled, and the page stops calling it a share.** When every device already carried a lower limit of its own, the pass changed nothing and recorded nothing, so the tick saw the same stale device set every cycle and re-ran the same held pass: three ticks wrote three held records, and on the supervisor's thirty-second loop that is thousands a day. The state now records a held pass, with the device set, so the tick settles; and the status says that no share is in place instead of printing a slice no device is carrying. A policy change with the devices unchanged re-divides on the next tick, the same way a change in the device set does, rather than leaving the phones on a slice from the ceiling that no longer applies.

- **A device that keeps refusing is retried every pass and recorded once.** The partial pass is retried on every tick, which is the guard working: a device that refused is carrying no share. The record was written every time as well, and the audit trail rotates by size, so a persistently refusing device would have overwritten the history it exists to keep - thousands of records a day on the thirty-second loop. The state now records which devices refused, and the partial record is written when that set changes rather than on every pass. The retry itself is unchanged.

- **A conclusive upload-probe verdict now ages.** The probe re-ran when the policy signature changed, and a conclusive verdict for the current signature was trusted indefinitely. The offload path can come back without the policy moving at all - the IPA driver can put hotspot traffic back on the hardware path when the hotspot restarts - so a verdict recorded yesterday could keep reporting `enforced`. A conclusive verdict is measured again once it is older than six hours, and the decision is exposed as `datapath_probe.sh due` so what an operator sees is what the supervisor will do.

### Security

- **A crafted state bundle can no longer write outside the state directory.** Import validated the file names it announced, but the extractor trusted every marker line in the bundle: a marker with no fields after the name never appeared in that list, so its path was never checked, and the extractor wrote to whatever path it named. Reproduced on the pushed head with a bundle that wrote a file outside the state directory as the user running the import, which on a device is root. The extractor now checks every marker against the list of files the module keeps, refuses a malformed marker, refuses a closing marker that names a different file, and reads the announced names from a file instead of letting the shell expand them into more names than the bundle contains. Four regression tests cover the cases, and a valid bundle still imports.

### Added

- **A backup is taken when the module version changes.** `upgrade_guard.sh check` runs at the start of the supervisor cycle: the first time a new version runs it writes the state as it was to `data/backups/pre-<old>-to-<new>.txt`, before anything else reads those files. A fresh install writes nothing because there is nothing of the user's yet, an unchanged version writes nothing, and three backups are kept with the oldest pruned. A backup that cannot be written is logged and recorded in the audit trail but never fails the cycle: a guard that breaks the supervisor because it could not save a copy would be worse than the copy it skipped.

- **Backup is on the Diagnostics page.** Save a backup to a path on the device, check a file before trusting it, and restore with a button that arms first. The path is typed because the bridge has no file picker, and a restore without a path is refused instead of guessed. The card says the kernel follows on the next reconcile, since the import changes the policy on disk and not the running kernel.

- **Backup: export and restore the module's state as one text file.** Every file the module keeps is plain text, so a backup needs no archive tool: `backup.sh export` writes a header with a schema version and one marker per file, `verify` checks a file without writing, and `import` restores it. The file list is a whitelist of policy files, not a directory walk, so logs and the audit trail are not carried. An import refuses a schema version this build does not know, refuses a truncated file, refuses any name that would write outside config/ or data/, and copies the current state to `data/backup-<stamp>/` before it writes anything, so a wrong restore can itself be undone.

- **Fair sharing is readable and appliable from the WebUI.** A card on the Bandwidth page, beside the ceiling it divides, shows the current slices, previews a new ceiling and applies it. Previewing changes nothing; applying arms the button first and then asks once, because it rewrites every online device's limit. When the number of active devices has moved on, the card says the slices are stale instead of showing numbers that no longer hold, and it offers nothing that changes state while unarmed. `fairshare.sh` is in both allowlists in the same commit.

- **Fair sharing follows the devices.** The supervisor ticks it each cycle: when the number of active devices changes, the same ceiling is divided again and re-applied, and a device leaving hands its share back to the rest. The pass is silent when the count has not moved, so it costs one count per cycle, and a failed re-apply is logged rather than breaking the cycle.

- **Fair sharing can be applied.** `fairshare.sh apply [RATE]` gives every online device the same per-device limit through the engine's existing per-device path, so fair sharing adds no new kernel code, and records what it applied. `status` says the ceiling, the count, the share and when it was applied, and says plainly when the number of active devices has moved on and the slices no longer match. It refuses a share below 1 kbit/s rather than installing a black hole, and refuses when there is no active device at all.

- **Fair sharing, as a plan first.** `fairshare.sh plan [RATE]` divides a ceiling equally between the devices the manager marks online and prints the slice each would get, the remainder, and the per-device line. It applies nothing: the roadmap calls this the biggest engine change in the backlog, and a change that size should be reviewed as arithmetic before it touches a kernel. An offline device is not counted because it is not competing for anything, the slice rounds down, and the remainder is reported rather than handed to the first devices in file order, since a result that depends on the order of a file is the quiet unfairness this is meant to remove.

- **The coverage report is on the Diagnostics page.** A card lists each feature with its state and the reason, translating the state rather than printing the token, and keeping "unknown" as its own word in both languages instead of folding it into working. Read-only. `coverage.sh` went into both allowlists in the same commit.

- **A coverage report: what this device can actually enforce.** `coverage.sh` turns the engine's capability facts into one line per feature (`feature|state|detail`), where the state is supported, limited, unsupported or unknown and the detail says why. None of those words claims a limit is in force: having the tools is not the same as a limit holding on real traffic. The upload side therefore takes its state only from the recorded result of the upload probe (`datapath_probe.sh`), which compares the installed police's byte counter with the hotspot interface's RX over a window while a client uploads: enforced is supported, a partial measurement is limited with the fraction, a bypassed measurement is unsupported, and an inconclusive one is unknown with its reason. With the police installed and no measurement ever taken the upload side is unknown and says how to measure it, never supported and never limited, because the tools being present is exactly the inference this report refuses to make. A measurement belongs to the policy it was taken under: the probe records a signature of that policy, and a record whose signature no longer matches is unknown with the command to re-measure rather than a measurement carried across a change, as is a record that carries no signature at all. The engine also stopped publishing `tc_ingress`, which was the htb value under a name that read as a measurement of ingress. A device without tc reports the download side as unsupported and names what is missing, an ipv6 probe that could not run reports unknown rather than supported, the portal line says that whether the login page appears to a client is unproven instead of reading as a working portal, and a missing engine is an error rather than an empty list that would read like a device where nothing works. `coverage.sh summary` counts each state.

- **Undo is on the Bandwidth page.** A card shows the point the last change left behind: what it would take back, how old it is, and how long it stays usable. The button arms first and says "tap again to undo", because an undo is a state change; an expired point disables it instead of inviting a tap the engine would refuse. The card states the two limits a user needs before tapping: one change only, and it expires after 24 hours.

- **Undo the last policy change.** `qos_engine.sh undo` puts back the rate policy that was in force immediately before the last successful change, then reconciles the kernel so the files and the kernel never disagree; `undo-info` says what the point would take back and how long it stays usable. One level only: a new change replaces the point, it expires after 24 hours (refused with the reason, never applied silently), and a successful undo consumes it. The copy is taken before the command runs and promoted only if the command succeeded, so a change that failed and rolled itself back never becomes an undo point. A partial restore keeps the point, names what did not come back and exits non-zero, so it can be retried. Undo is itself a state change and is recorded in the audit trail. Rate policy only: timers, quotas, groups and the portal keep their own records and are not covered by this first version.

- **The heaviest devices are on the Traffic page.** A card lists them for the last 7 or 30 days with download, upload and dropped packets, read from the recorded per-device rows rather than from a live measurement, and saying so. Sizes are shown as the report already formatted them: reformatting a number the report rounded would be a second opinion nobody asked for.

- **Reports over what was already recorded.** `reports.sh top [DAYS] [COUNT]` lists the heaviest devices over a window, `periods [DAYS]` compares the window with the one before it, and `csv [DAYS]` prints the same rows for a spreadsheet. Sizes are shown for a person (KiB, MiB, GiB) while the CSV keeps raw bytes, because a spreadsheet should not have to parse a unit. Days are UTC like every other boundary in the module, and the window is computed by calendar arithmetic rather than by asking `date` to subtract, since the date flags differ between toybox, busybox and GNU. Read-only: no sampling, no writes, and a fresh install gets a sentence saying there is nothing yet rather than an error.

- **Schedules are on the Bandwidth page.** The card lists every window with its days, its hours and its limits, shows the local time beside the UTC window for reading only, says which window is in force and until when, and states the rule the group voted on: a manual change inside a window wins until the window ends, then the policy goes back to what it was before the window. Adding a window is one form; removing one arms first.

- **The supervisor settles schedules every cycle.** The loop runs the schedule pass just before the QoS reconcile, for the same reason it expires timers there: a window that started or ended while the phone was off must be settled before the policy is reconciled against the kernel. The call is guarded by the script's presence, so a build without it skips it instead of failing the cycle, and the pass itself is silent when no window changes.

- **A schedule now applies itself, and gives the policy back.** `schedule_tick.sh run` reads the window in force and moves the policy: it applies the window's limits when it starts, leaves a manual change inside the window alone (a person who just set a limit should not have it taken away a minute later), and when the window ends restores the policy that was in force before it started, not the schedule and not the manual value. The base is recorded when the window starts, the state file is 0600, and the start and end both write to the audit trail. A pass that changes nothing writes nothing, so running it every minute is quiet. `status` says what is applied and until when; `clear` drops the state without touching the policy.

- **Schedules can say which window is in force.** `schedules.sh active [WHEN]` answers that question for a given moment (default: now), printing name, limits and end time for every enabled window that covers it. The weekday is computed from the date rather than from the device's `date` flags, because toybox, busybox and GNU disagree about them. Read-only: it writes nothing and applies nothing. Day numbers are 0=Sunday to 6=Saturday and are stated here, in the file header and in the tests.

- **Schedules, as data first.** `schedules.sh` keeps named time windows with their own limits (`list`, `add`, `remove`, `enable`, `disable`, `show`, `validate`). One line per schedule with days, a start and end in UTC, a download and upload limit, and an enabled flag. Rates go through the same parser the rest of the module uses, the file is 0600 and written atomically, and every change is logged. What it refuses is the point: a duplicate name, a window that crosses midnight (splitting one rule into two needs a decision about which day owns the second half), a schedule with no limit at all, and a damaged line named by number. Nothing here touches a qdisc, class or filter: a schedule cannot change shaping until the engine reads it, which is a separate step.

- **The setup can be carried to another phone.** `transfer.sh export [FILE]` writes one plain-text bundle of the settings, limits, device bindings, timers, quotas, groups and per-device totals, and `transfer.sh import FILE` puts them back. `inspect FILE` reads a bundle's header and says whether this version can import it, without touching anything. The bundle never carries a token, the audit trail, the logs, the analytics samples or the running engine's snapshots: it is meant to be carried around, so nothing in it should be worth stealing. A bundle from a newer schema is refused rather than guessed at, a bundle from a newer module needs `--force`, and a bundle naming a file the module does not keep is refused whole. Import backs up what it replaces, validates every file's checksum before writing any of it, and says plainly that the rules the engine is running were not touched.
- **An audit trail, separate from the debug log.** Every command that changes state writes one line through `scgkeg_audit`: UTC time, who asked (`cli`, `webui`, `timer`, `schedule`, `groups`), a dotted action name and what it was applied to. The trail lives in its own file, is 0600, keeps one previous generation, and `audit.sh` reads it back (`show`, `history`, `count`, `since`, `source`). The debug log rotates away in a few thousand lines and answers "what did the engine do"; this answers "who changed this limit, and when" weeks later. Two properties are enforced by `tests/test_audit.sh`: every state-changing command in the module's dispatch tables carries a record, and a trail that cannot be written never fails the command it describes.

- **The audit trail is readable from the WebUI.** A card on the Diagnostics page shows the last 50 records with time, who asked, what changed and the detail. It is read-only: it offers nothing that changes a limit, and the page says an empty trail means nothing has been recorded yet, not that nothing happened. `audit.sh` is in both allowlists (the bridge and the job runner) in the same commit, because the project's own test refuses an allowlisted script the page never calls.

- **A group rate, applied per member.** `set-rate NAME RATE`, `rate NAME` and `apply NAME`. The rate is stored in kbit/s after the same unit parsing every other rate uses, and `apply` sends it to each member through the existing per-device path, so the engine is untouched. A member with no current address is reported as skipped rather than applied to a stale one, and a group with no rate refuses to apply instead of guessing a default. This is a per-member rate: three devices in a 2 Mbit group get 2 Mbit each, not 2 Mbit between them, and the UI will say so.

- **Device groups, as data first.** `groups.sh` keeps named groups and their memberships (`list`, `create`, `delete`, `add`, `remove`, `members`, `group-of`, `validate`). A device belongs to at most one group, so `add` moves it and logs the move; MACs are normalised to lowercase colon form, names are checked, both files are 0600 and written atomically, and `validate` names any damaged line. Nothing here touches a qdisc, class or filter: a group cannot change shaping until a later step reads it.
### Tests

- **Both probe reply styles are asserted on the path a client actually takes.** With the default 200 style an unregistered `?from=probe` refresh serves the name form in place; with the 302 style it redirects to the gateway portal page. Neither reply-set arm is left without a test.

- **Trial expiry is asserted on the expiry path.** A trial armed with the probe method is proven to remove its control, probe, raw and forwarding chains and its 443 rejection when it expires, not only the nat jump, so a teardown that leaks on the path a user actually hits now fails the suite.

- **`rules=partial` has a test.** The half-installed state the portal status calls partial is built in both directions and asserted, so the WebUI row cannot report a half-installed gate as anything else.

### Documented

- **Reading the portal status can end an expired trial.** `portal.sh status` and `portal.sh trial-report` clear an expired trial before they answer, by design: teardown must not wait for the supervisor tick, which may never come. The clear writes its evidence snapshot before it removes anything, so what was left behind stays readable from `portal.sh trial-evidence`. This is now stated in the code and covered by a test.

## v1.6.1 (2026-12-25)

- **Portal trial status now reads back live state.** The Portal page and diagnostics distinguish armed, not armed and unknown from the live rules instead of trusting a stale trial file, show remaining trial time, and report unavailable counters as unavailable instead of zero.
- **Portal trials have a fixed maximum end.** Reloading the registration page cannot extend a trial past its hard deadline, expired trials are cleaned up on any status read, and an invalid maximum-duration value falls back to the default.
- **Trial counters say what they count.** The control counter is labelled as counting all devices on the interface, not only the trial device, and the doctor can warn when a trial's rule has disappeared.

### Note

- The full portal interception gate remains disabled and preview-only until it is verified on a device; fail-open behaviour is unchanged. CI on the fix commit passed in full; no device test of this release has been run yet.

## v1.6.0 (2026-12-24)

- **Five complete visual identities.** Legacy, Signal Console, Prism, Field Manual and Terminal Grid each provide their own visual language, selectable in Settings.

- **Independent navigation choices.** Tabs, Rail, Lanes, Dock and Selector can be paired with any identity. Preferences are saved separately; new installs default to Legacy + Tabs.

### Improved

- **Desktop and overflow navigation.** Desktop Tabs, Rail and Selector retain their intended sidebar layout across identities. Lanes and Dock display logical-edge fade cues when tabs overflow without covering the active tab; RTL and 412px layouts remain in bounds.

- **Manual portal arming stays preview-only by default.** `portal.sh arm` follows the preview path unless `SCGKEG_PORTAL_TEST_FULL_GATE=1` is set.
- **Portal rule-removal failures remain visible and retryable.** Failed deletes are reported and state is preserved for retry.
- **Unreadable portal rule state is not treated as absence.** Teardown preserves state when iptables is missing or its rules cannot be read; preview teardown still works without iptables because it installs no gate.

## v1.5.2 (2026-12-24)

- **A lighter WebUI when effects are reduced.** Reduced effects now disables backdrop sampling entirely (`backdrop-filter: none` on the header, glass and cards), not only blur; automatic light refresh skips a tick while a bridge call is in flight, so refreshes cannot overlap a running command; and a saved legacy "Full" choice is migrated once to Reduced, with any later explicit Full choice kept.

- **Narrow screens at 412px.** The navigation becomes a three-column grid with wrapping labels and inner grids collapse to one column, so tabs and cards no longer overflow horizontally.

- **Diagnostic export redacts portal registration data.** Registration names and cookie IDs are scrubbed from the whole bundle as the last step, using literal replacement for the current registry plus in-place redaction of older log lines: deleted clients, renamed old names, one-character names, delimiter-shaped names (`) on `, `);`, `) cookie=`) and `cookie=` values are redacted in full; the portal log records registrations by MAC only. If the scrub fails, no bundle is written.

- **The doctor's file-mode check no longer misses packaged scripts.** `check_file_modes` walks the same globs the build packages at 0755 and boot repair enforces, covering `portal.sh`, `webui_status.sh`, `versioncode.sh`, `tests/mocks/iptables` and both portal CGIs; a register CGI stripped to 644 is now reported instead of passing clean. A mode that cannot be read fails the check (executable and state paths) instead of being skipped with a warning.

## v1.5.1 (2026-12-24)

- **Portal preview and guarded one-device trials.** The Portal page serves the registration page and shows registered and connected-but-unregistered clients. The default portal is non-blocking: it does not intercept client traffic. Seven trial methods can be tested on one selected device for two minutes, with rule read-back; full interception stays disabled until verified on a device.

- **Per-device upload probe states.** Diagnostics distinguish `limiting`, `not-limiting`, `idle`, `reset` and `missing` for each capped device rather than presenting a per-device-only policy as a generic fault.

- **A lighter, clearer WebUI.** The refreshed layout adds separate settings and page navigation, batches first paint from sixteen bridge reads to one root call, exposes the monthly quota cycle day (1–31), moves focus to the page heading on navigation, and clarifies Arabic and English upload/offload diagnostics.

- The WebUI and versionCode test suites and package build pass locally. No device test was run; the full portal interception path remains disabled.

## v1.5.0 (2026-12-09)

- **A new WebUI, rebuilt from scratch.** The page is a translation layer over the same scripts the shell commands call, so a value shown here is a value the module printed. It adds a display page with language, theme (dark, light, AMOLED) and a reduced-effects switch, all kept in the app's browser storage and touching no module setting; a tab bar that does not reflow when a label changes length; a per-device page built from one shared record, with the device's policy, kernel state, quota and traffic in one place, kept when the row is re-read; quota actions (apply, grant, clear) run through the allowlisted `webui_job.sh` path; a reads card that surfaces the state commands the scripts already had; maintenance entries that print the exact command with a copy button instead of running it; and the raw command output folded into Diagnostics.

- **Words the scripts print are translated, identifiers are not.** Enum values that are words (`generic`, `permissive`, kernel verdicts) go through the dictionary; identifiers and tokens (`MAC`, `KernelSU`, `tc`, `htb`, device names, rates) stay verbatim, and an unknown word shows raw rather than being guessed. Text is never used as logic: state codes are compared and translated only at render, so a translated label cannot change a decision.

- **Fail open now sits behind a dialog that has to be read.** The button no longer performs the action on one tap; the dialog says what stops being enforced until a policy is applied again.

- **A monthly quota total can no longer read low because its oldest day was pruned.** `quotas.sh` sums a device's per-device daily rows over the quota's window, and the longest window is a monthly one: cycle day 1 through the 31st is 31 days. `analytics.sh` pruned those rows at 30 days, so for a monthly quota with an early cycle day the first day of the window was already gone and the usage figure came out short with nothing to indicate it. Retention is now 62 days, which covers the current window and the previous month (the V2-C target in `docs/ARCHITECTURE.md`). `tests/test_analytics.sh` fails if retention ever drops below the longest monthly window again, and asserts by behaviour that a row 31 days old survives `prune`.

- **The weekly per-device read sends the device's MAC, not the day count.** The weekly usage read was passing the wrong argument, so the figure for a week was not that device's.

- **The quota hint pointed at a tab that no longer exists.** It told the reader per-device usage is printed in the Raw tab, which was folded into Diagnostics; it now names the raw output fold inside Diagnostics, in both languages.

- **The quota fields say what they take.** Each quota field carries its unit in the label, the MB value is converted to the bytes `quotas.sh` expects once, and the note says plainly that the engine has no full block: the choice is a throttle to a rate, or a throttle to 1 kbit/s.

- **The device page and the timer.** Cancelling a timer is an action on the page, and the device page re-reads its own row instead of keeping an age from the first read.

- **Arabic copy reads as Arabic.** Tab labels and headings that were literal translations are replaced (حركة البيانات for traffic, المظهر for display, البيانات الخام for raw, السرعة for rate, النتيجة for a verdict), the raw output no longer claims a server that does not exist, and the whole interface speaks in one register instead of half formal and half colloquial.

- The interface is tested by the node harnesses, the shell suites and 412px renders in both languages. It has not been tested on a phone.

## v1.4.4 (2026-12-08)

- **A rollback restores a device's IPv6 download filters, and a restore that cannot put one back says so instead of reporting success (#42, PR #49).** `qos.devices.v6` was not in the rollback snapshot at all, and the download live-check compared only the IPv4 class, so a rollback had no record of a device's v6 download filters, could not verify them, could not restore them, and a restore that lost one still read `restore_ok=1`. The snapshot and the restore now carry `qos.devices.v6`; the live-check reads the v6 addresses recorded for each device slot (class + interface) and requires each filter in the kernel; a missing one makes the restore partial, and the partial list names the device and the direction, e.g. `192.168.43.5(download,v6)`. The want-list now also comes from the live MAC-to-IPv6 table, so an absent or empty record section is unknown coverage rather than full: a device with a v6 address but no recorded v6 state is partial, while a device with no v6 address at all stays full because there is nothing to cover. The doctor words a lost v6 download filter with its own line instead of the generic "could not restore everything". Tests: M23, M33 and M34 in `tests/test_rollback.sh` (M33 and M34 fail before the fix; 265 assertions). Simulation only, not verified on hardware.

- **Rollback no longer fails open on a per-device upload cap, and IPv6 is required only when the policy says it should exist (audit 3.2 residue, fix 7 review, PR #39).** Three defects from review: the new IPv6 checks asked for a v6 node using the device's *IPv4* address, so they could never match — every capped device was torn down and reinstalled on each supervisor tick with a false WARNING, and any rollback with a per-device cap read as "did not match", took the fail-open path, deleted every rule and left the device with no cap at all while logging "rollback failed". The reconcile's global check also required a v6 node unconditionally, so on a phone where the v6 add fails the IPv4 node was rebuilt every 30 seconds and `reconcile_up_ipv6` never got to retry. Now: a v6 node is required only when the recorded policy says `IPV6=full` (snapshot matching reads the snapshot's own `IPV6=` value), device v6 nodes are matched by the device's recorded v6 addresses in `qos.devices.up.v6` (which the snapshot now carries), a matching IPv4 catch-all keeps the retry path reachable, and the rollback sweep never deletes a filter the restore has just reinstalled from the snapshot. The snapshot match also no longer demands that recorded device filters be gone when there is no global limit. Tests: `tests/test_rollback.sh` M20 proves a rollback with a per-device cap restores the old cap instead of wiping it (132 assertions, previously 124 — the fail-open path had no coverage at all), plus `tests/test_qos.sh` 258 and `tests/test_ipv6.sh` 127.

- **Rollback sweep matched filters by substring (external audit P1-5, PR #39).** The sweep's steps 2 and 4 searched the `tc` listing for the substring `src <dotted>`, which never appears in a real listing — `tc` prints a u32 match as hex unless `-p` is on — and which also matches neighbours (`src 10.0.0.1` matches 10.0.0.10 and 10.0.0.100). Both sites now use the new shared helper `scgkeg_ingress_has_ip()`, which matches the address as an exact field in either print form, constrained to the prio and the police block, with the match offset checked (at 12 = IPv4 src); `ingress_device_single` uses the same helper for its IPv4 tail (P1-11). The step-2 and step-4 deletes now remove the whole pref (`scgkeg_ingress_del_pref`), so an IPv6 sibling at the same prio goes too, and warn with the exact manual delete command when the delete fails. A failed per-device upload apply could previously leave a live, invisible, unrecorded cap: the filter stayed installed with no policy or owner record, and the sweep could not see it to remove it. `apply_device_up` now deletes the unverified filter before returning (5.1). The 5.2 work first checked the IPv6 half everywhere, but passing the IPv4 address to the IPv6 branch can never match a `match ip6 src <addr>/128` node (`scgkeg_ipv6_expand` rejects dotted quads), so those per-device lines were dropped again; a review follow-up restored per-device IPv6 matching done properly — `device_up_matches()` checks the IPv4 node plus one IPv6 node per recorded v6 address from `qos.devices.up.v6`, which the snapshot now carries — and the live-check requires the global IPv6 catch-all only when the recorded policy says `IPV6=full`, while reconcile's global check is IPv4-only again, leaving the v6 half to the `reconcile_up_ipv6` retry. Tests: M17–M21 in `tests/test_rollback.sh` (M21 is the review's) and new §5.1/§5.2 tests in `tests/test_qos.sh`.

- **A rollback restores the device's IPv6 upload siblings, and a snapshot row that says ABSENT is never applied as an address (M22, PR #39).** The snapshot carried `qos.devices.up.v6` but the restore list did not, and the restore tested only the IPv4 node, so a device whose v6 node was missing read as "already restored": the live-check then failed, the rollback took the fail-open path and cleared the cap while `qos.devices.up` still recorded 128. The v6 record file is now restored with the rest of the policy, and the restore matches the recorded policy with `device_up_matches` (the IPv4 node plus one node per recorded v6 address), so a missing v6 sibling is reinstalled instead of being read as a match. Two silent failures are written down here rather than fixed: a device with no v6 filter has its limit applied to IPv4 only and nothing tells the user, and a failed per-device apply clears the v6 filters together with the v4 rules. Separately, the row loops read snapshot sections raw, so the literal `ABSENT` was applied as a device address (`per-device IPv4 address required: ABSENT`) and failed the live-check for a section that simply had no rows; `qos_snapshot_rows` drops it. Tests: M22 in `tests/test_rollback.sh` (152 assertions) - with the engine reverted it fails 5, including "fail open to no-limit".

- **The diagnostic bundle no longer carries an always-missing "analytics log" section.** No code ever wrote `analytics.log`: the analytics data lives in `analytics.daily` / `analytics.devices` and is already exported via `analytics.sh status` and the data-file dump.

- The three rollback bullets above (PR #39) were listed under v1.4.3 in this
  file before this release, but v1.4.3 was tagged before PR #39 merged, so
  they were never in the v1.4.3 zip. They first ship in v1.4.4.

## v1.4.3 (2026-12-07)

### Changed

- **Quota days, the doctor's quota check and the diagnostic bundle stamps are
  UTC.** `quota_today`, the seconds-since-midnight used for the reset
  verdict, the doctor's quota usage-row check, the bundle file name and the
  bundle's "Generated:" line used local time while analytics rows, logs and
  epochs were already UTC, so the quota window and the rows it reads could
  disagree around midnight. They all use `date -u` now (the module reads no
  timezone, so UTC is the only day it can know on every device). Effect on
  the day of the upgrade: a daily quota resets once at UTC midnight, which
  is 02:00 local on a UTC+2 phone, instead of at local midnight. Weekly and
  monthly periods start at 00:00 UTC. Not verified on hardware.

- **A per-device upload cap now gets a state report instead of a permanent "inconclusive" (audit 3.2).** With only per-device upload caps and no global limit, the probe measured the global pref, found no node there and wrote `inconclusive: no upload police at pref 999` — a fault-shaped sentence about a healthy setup, repeated forever, with nothing said about the cap the user actually set. A per-device cap cannot have a fraction: interface RX is every client's upload, and the device's own `Sent` compared to itself is 100% by construction. So the probe now reads each device's own police over the window and records a state in `data/offload.probe.devices` (`addr|prio|kbps|bytes|pkts|dropped|state|ts`): `limiting` when packets dropped, `not-limiting` when traffic moved with no drops, `idle` when nothing moved, `reset` when counters went backwards, `missing` when the recorded node is absent. Status and doctor show the state per device, and only `missing` is reported as a fault; `idle` says plainly that there is nothing to judge yet. The decision, with the reasoning and what is deliberately not claimed, is in `docs/DECISION-per-device-probe.md`. Tests: the three states, the missing-node case, `show` in device mode and the auto throttle (fresh state not re-probed, stale state re-probed) in `tests/test_probe.sh` (147 assertions), and the status and doctor wording, reachable with no `offload.probe` present, in `tests/test_honesty.sh` (50). The `limiting` state uses the same rule as the global verdict (10 dropped packets and 5 percent of the seen packets), so the two reports cannot disagree by construction. Simulation only.
- **One implementation of the probe signature (audit 3.4).** `probe_signature` in `scripts/datapath_probe.sh` and `scgkeg_probe_signature` in `scripts/common.sh` were two copies of the same computation, with a comment asking them to stay identical. They had already diverged in shape: the common copy derived the police pref from `data/offload.pref` and ignored any pref its caller had measured, while the probe used the pref it actually probed. The doctor and the status line compare their own computation against the signature recorded in `data/offload.probe`, so a probe against an explicit pref could make a fresh verdict read as stale, or a changed policy read as current. The common helper is now the only implementation and takes the measured pref as an optional second argument; the probe's `probe_signature` delegates to it, so the recorded and the compared strings cannot drift. Tests: `tests/test_probe.sh` asserts the recorded signature equals what the shared helper computes, and that the helper honours the probed pref (123 assertions).
- **The IPv6 upload retry is no longer one-shot, and an IPv6 gap is a
  recorded loss.** `reconcile_up_ipv6` wrote `run/up-ipv6.tried` before
  attempting the retry and never cleared it, so after a successful repair a
  second loss in the same boot (a `tc` flush, a rebuilt clsact) was never
  retried until reboot: a guard that looked right and made the recovery
  one-shot. The marker is now cleared when the retry succeeds and kept when
  it fails, so a permanent failure still fires once per boot and a repeat
  loss gets its own attempt. The gap is also recorded in `data/qos.events`
  as `upload-ipv6|upload-ipv6-lost|<iface> rate=<kbps>kps|lost` and cleared
  when the node is verified back, so the bundle and status can show
  lost-then-restored for IPv6 instead of silence; the IPv4-only
  `upload-policy-lost` path never covered it. The duplicated failure-logging
  block in `apply_global_up` and the retry is now one helper
  (`record_up_v6_failure`), so the two messages cannot drift. `IPV6=` in
  `data/global.up.conf` is documented as the record of what an apply
  installed, not as state: tc is the only source of truth for whether the
  node is there. Simulation only, not verified on hardware.
- **Supervisor lifecycle (PID/heartbeat, verified uninstall death):**
the supervisor now records its PID in `run/service.pid` and a
heartbeat epoch in `run/service.heartbeat`, rewritten at the top of
every cycle. TERM now stops the supervisor: the signal traps exit,
and cleanup is ownership-checked and idempotent, so a failed
second start can no longer delete the running supervisor's lock.
Uninstall sends TERM, waits up to `INTERVAL + 30` seconds, then
KILL, and exits 1 without removing the state directory if the
supervisor is still alive. The datapath probe is launched in exec
form and tracked, so it is killed on supervisor exit instead of
being orphaned. `doctor.sh check_service` and `qos_engine.sh status`
report the supervisor from the same PID and heartbeat, and the
WebUI dashboard shows "Supervisor not running" instead of "Active"
when it is not running. Tests: `tests/test_supervisor.sh` (47 assertions)
and a new section 9 in `tests/webui_bridge_test.mjs` (16 assertions).
- **Per-device download limit precedence (HTB total ceiling): a device limit above the global limit now applies in full.** Every device class hangs off the total class (`1:1`), whose rate was the global rate — and HTB never lets a child exceed its parent's ceil, so a device at 1024 kbit/s under a 512 kbit/s global was silently capped at 512 while the module reported success (it verified only the leaf's own rate). The total is now the global rate plus the sum of all per-device download rates, capped at the unlimited value (100000 kbit/s); the global cap lives on the default class (`1:10`), not on `1:1`. The total is recomputed on every global apply, device apply (before the class is created), device removal and reconcile cycle (`apply_total_class()`), `global_state_ok()` checks `1:1` against the computed total (so the fix does not self-revert), and `device_state_ok()` adds a parent-ceiling check. Status, proof and doctor now report each device's *effective* rate — the recorded rate capped by the total class — with a WARNING when the two differ, so a capped device is visible without a speed test. The upload side is unchanged (per-device police filters already take precedence there). Regression test in `tests/test_qos.sh` (both apply orders, removal, reconcile no-churn and no self-revert); the `tc` mock was left reporting the configured rate, as the kernel does (an earlier draft of this entry claimed otherwise).
- IPv6 verification now reads real multi-line `tc` output (audit 3.3)
- **Failed global apply no longer orphans the pref-999 police filter (audit 3.5).** When a global upload apply failed at the second verification (or at the owner/policy save), it returned without deleting the filter it had just installed. The next apply was then refused as a "foreign filter", the ownerless node could not be cleared by reconcile, cleanup or the rollback sweep, and fail-open falsely claimed the owned rules were cleared. The apply now deletes the filter (both protocols, looping until none remains) before returning on any failure after the install, and the download side deletes the htb root the same way. The rollback sweep gains steps 5-6 for orphans left by a crash or a pre-fix apply (gated on markers proving the failed apply added the node, so a foreign filter is never touched), the markers and the live-check count both protocols, fail-open checks the 999 count even with no owner record, and the doctor reports an orphan as FAIL with the exact manual delete command. The `tc` mock honours the `wrong-rate` marker for ingress filters. Tests: orphan tests in `tests/test_qos.sh` (upload, download, doctor) and `tests/test_rollback.sh` (sweep steps 5-6, fail-open), plus a corrected M12 (a failed apply now leaves no root, because layer 1 deletes it).
- **Upload probe Sent semantics confirmed on-device; per-device upload accounting now charges estimated delivered bytes (audit 3.1).** The probe treated the police `Sent` counter as the bytes the police saw, while per-device accounting treated it as the bytes let through — one reading had to be wrong. A loopback police test on the reference device (256 kbit/s police, 1000-packet flood, 2026-12-07) proved `Sent` counts the bytes the police saw: 1,860,684 B seen, 999 packets dropped, 304 packets passed at exactly the 256 kbit/s rate. The verdict thresholds stand (the fraction is the seen share); `enforced` now carries a reason — `rate-limited` when drops show active limiting, else `not-exceeded` — and the doctor and status lines show the offered and let-through figures together when packets were dropped. Per-device upload usage (`up_bytes`) is now the estimated delivered bytes (Sent minus dropped packets at the mean packet size, clamped to [0, Sent], dropped=0 means exactly Sent), so quotas charge for what reached the device, not for what was offered; the estimate is biased slightly up (on the assumption that dropped packets skew larger), which is the safe direction for a quota. Because that figure is computed rather than read, it is not monotonic: a nonzero dip in `up_bytes` at the same prio keeps the previous baseline (delta 0) instead of re-baselining, and only a prio change or a reset to zero re-baselines the upload direction, so estimator noise is never counted as a rebuild. When IPv6 clients exist but no IPv6 police node covers them, a `bypassed` reading is withheld to `partial`. Tests: new verdict-reason, IPv6-guard and diag-window-regression assertions in `tests/test_probe.sh` (121 assertions), delivered-bytes expectations in `tests/test_counters.sh` (6) and `tests/test_analytics.sh` (65), and both a 4-field `pref bytes pkts dropped` form and 5-field per-protocol `pref proto bytes pkts dropped` rows in the `tc` mock.

## v1.4.2 (2026-12-06)

- **WebUI bridge normalisation (C-C9): the WebUI now works across root managers, not just KernelSU.** `normalizeExecResult()` in `webroot/js/api.js` maps every exec return shape to the KernelSU shape before any parsing: KernelSU `{errno, stdout, stderr}` passes through, APatch/MMRL `{out, err, code}` is mapped, and a bare stdout string (older ReSukiSU/APatch) becomes `{stdout, errno: 0}`. A runtime probe on first load (cached for the session) detects the return shape, verifies the callback form's argument order and errno convention with `(echo scgkeg; exit 3)` (a wrong-order bridge is untrusted, never silently used), and verifies the sync exit marker on the probe call too — a missing marker means "unknown bridge", never success (errno no longer defaults to 0 on a failed parse). An unverifiable bridge is refused loudly with the observed shape named; the shell/CLI keeps working. The dashboard now reports which manager/bridge was found (KernelSU / APatch / Magisk / inferred / unknown) instead of just "WebUI unavailable", the service-log tail reads the resolved state root (`/data/adb/ksu|ap|magisk/scgkeg`) instead of the hardcoded KernelSU path, per-command timeouts replace the fixed 60 s (doctor 120 s, diagnostics 180 s, proof = measurement + 30 s) with a "still running" state instead of an error that implies failure, refresh timestamps render in UTC, and `startDetached()` starts allowlisted scripts detached with `setsid` (the bridge's temporary root shell is destroyed on return, so a naive `cmd &` dies with it) with output persisted under the state root — the primitive PR #4's job runner will use at rebase time. Behaviour on the reference device (KernelSU) is unchanged: the probe selects the callback form there, as before. Tests: `tests/test_webui_bridge.sh` + `tests/webui_bridge_test.mjs` (node harness, 57 assertions) cover every return shape, the wrong-order and truncated-marker fixtures, the timeout path, the setsid start and the per-manager state roots.

- **Upload capability probe (U1 — Phase 1, Universal Discovery Engine).**
  `scripts/datapath_probe.sh` measures whether the installed upload
  police actually sees the client upload, by comparing counters over a
  30 s window (police Sent bytes vs hotspot interface RX bytes, with
  upstream egress Sent and police drops as supporting numbers), and
  records the verdict in `data/offload.probe`: `enforced` (police sees
  ≥80% of the upload), `bypassed` (<50%), `partial` (50–80%, with the
  fraction — never claimed as enforcement), or `inconclusive` (idle
  traffic or a counter reset mid-window — the window is discarded, never
  a verdict from an empty window). `doctor.sh probe-upload [PREF]
  [WINDOW]` runs it on demand; the supervisor runs it once automatically
  after an upload limit is applied and a client is connected
  (backgrounded, so it never blocks an apply); the last result is shown
  by `doctor.sh` and included in the diagnostic bundle. The probe is
  read-only and installs nothing; the police pref is an input (command
  line, `data/offload.pref`, or the installed default), not an
  assumption. On-device verification is still pending: the verdicts have
  only been exercised against mocked counters (`tests/test_probe.sh`),
  not against live client traffic on a phone. Counter B is the interface
  RX bytes (client upload): an earlier draft compared against TX (the
  download direction), which reported a working limit as bypassed
  whenever a download ran. Caveat: on devices with hardware offload the
  RX counter may not count offloaded bytes, so the probe can still be
  inconclusive there; an independent reference is a future improvement.

- **Test mocks now model more than one device (mock diversification).**
  The suite used to model exactly one fictional device (Android 14 /
  SDK 34 "Pixel Test", kernel 5.10.0-test, wlan0/wlan1,
  192.168.43.0/24), so no test could catch a portability gap. There are
  now eight fixtures under `tests/fixtures/` (convention documented in
  `tests/fixtures/README.md`), loaded with `load_fixture <name>`: the
  reference device first (Xiaomi 2209116AG / sweet2, sm6150, Android 17
  / SDK 37, kernel 4.14.357-reforge, KernelSU 3.4.2, hotspot `wlan2`,
  `tc` iproute2-ss171113, `mq` root, `!!!Deficit` noise, IPA offload line
  in dmesg), plus Tensor/Pixel (SDK 36, GKI 6.12, BPF prefs 2/3),
  MediaTek (SDK 34, `mt66xx`, hotspot `ap0`, `tetheroffload` in the
  manifest), Samsung (SDK 35, hotspot `softap0`, Magisk-only, Samsung
  overlays), Android 11 (SDK 30, no `ro.soc.model`, pref 2 only, legacy
  dnsmasq leases), BusyBox-`tc` (HTB trial fails, TBF passes), no-`tc`,
  and no-root-manager. The `getprop` / `uname` / `dmesg` / `logcat` /
  `ksud` mocks are fixture-driven (new `magisk` mock); the `ip` mock
  answers `-o -6 addr show` and `-s link show dev`; the `tc` mock
  models `protocol ipv6` / `match ip6 src|dst` filters (V2-F mock-first
  rule), `mqprio` / `noqueue` / `pfifo_fast` foreign roots, `tc -V`,
  and `tc -s` output in both old and new field orders. A new
  `tests/test_fixtures.sh` (85 assertions) proves the suite now
  distinguishes devices — e.g. hotspot detection returns `wlan2` on the
  reference fixture and `ap0` on MediaTek, the offload guard sees the
  IPA line only with the reference dmesg, and the diag bundle records
  the reference model/kernel instead of "Pixel Test". No module
  behaviour changed: mocks, fixtures and tests only.

- **Runtime environment detection (`scripts/discovery.sh`).** A
  detection-only library that measures the device once — Android SDK and
  release, vendor SDK / VNDK, Tethering APEX version, SoC identity (≥2
  sources combined, with which sources agreed), Wi-Fi driver and chipset,
  ROM label, kernel release and GKI status (KMI marker + DLKM layout),
  root manager and version, `tc`/`ip` version, state root, BusyBox path,
  page size, and the hotspot interface MTU — and records the facts in
  `data/environment`. It detects facts only: it never gates a backend,
  never changes QoS behaviour, and never decides a verdict (that is C-C5 /
  U1 / U4). `doctor.sh` prints the recorded environment instead of bare
  `uname`/`getprop`; the diagnostic bundle includes `data/environment`
  through its existing data-directory dump. No Repeated Apply ×10: no QoS
  path is touched.

- **Tool resolution is now complete (S-30).** `tr`, `head`, `ls`, `cp`,
  `uname`, `getprop`, `dmesg`, `logcat` and `settings` are resolved through
  the existing `find_cmd` layer like the other 16 tools, and every bare
  call in `common.sh`, `hotspot.sh`, `qos_engine.sh`, `doctor.sh`,
  `diag_export.sh`, `device_manager.sh` and `database.sh` now uses the
  resolved command — including the bare `rm -rf` in `database.sh`, the
  bare `rm -f` in `hotspot.sh`, and the bare `sed`/`uname`/`getprop` in
  `doctor.sh`. `find_cmd` also probes `/system/xbin` and `/vendor/bin`
  before falling back to the KernelSU BusyBox shim, and a bundled `bin/tc`
  is validated with `bin/tc -V` at resolve time so a wrong-architecture
  binary falls through to the next candidate instead of failing every
  call. The three lifecycle scripts (`service.sh`, `post-fs-data.sh`,
  `uninstall.sh`) resolve `date` the same way before `common.sh` is
  available, and print the literal timestamp `no-date` instead of
  silently emptying every log line when no `date` binary exists.
  Doctor's dependency list is now generated from the real command
  inventory (`SCGKEG_DEP_INVENTORY` in `common.sh`) and the `eval` that
  read the resolved variables is replaced by a `case` mapping; the diag
  bundle also probes `/storage/emulated/0/Download` when `/sdcard` is
  absent. No behaviour change on the reference device: every resolved
  tool behaves identically where it already worked.

- **Connection protection & automatic rollback (V2-N4).** Every
  user- or timer-initiated apply now snapshots the policy in force
  (`data/qos.snapshot`: epoch, trigger, interface, requested rate,
  verbatim copies of the seven policy files, a capped live kernel
  capture) before any `tc` mutation, runs a connectivity test
  (`scripts/connectivity.sh`: upstream gateway ping + one reachable
  client ping), applies the policy, verifies the kernel rules by
  read-back (unchanged), and runs the connectivity test again. A
  kernel-verification failure, or a connectivity failure when the
  identical baseline passed, rolls the previous policy back — policy
  files and kernel state together, under the same lock, through the
  normal apply/clear functions with `SCGKEG_TIMER_INTERNAL=1` — and
  logs the reason to `data/qos.rollback.log` (last 50 lines,
  `epoch|trigger|iface|requested_kbps|previous_kbps|reason|baseline|after|restore_ok`),
  `data/qos.error` and `data/scgkeg.log`. A failed baseline or an
  inconclusive test (no usable ping, no gateway, no reachable client,
  a usage error, a hung ping) never rolls back: the test cannot tell a
  broken apply from a broken upstream, so the new policy stays and the
  warning is logged. The test proves local reachability only — never
  "the client has internet" and never whether a limit holds (that stays
  `proof.sh`); a limit bypassed by IPA offload passes it, correctly.
  `settings.conf: rollback_auto=0` disables automatic rollback
  (warnings only, default 1). Reconcile's own repairs are not guarded.
  `qos_engine.sh status` prints the last rollback line; `doctor.sh`
  reports it as WARN, checks the connectivity test itself (FAIL when
  ping cannot run, so the degradation is visible, not silent), and
  warns on a stale snapshot; the diagnostic bundle includes the
  snapshot, the rollback log and one run of the connectivity test.
- **Emergency cleanup (`qos_engine.sh emergency-cleanup`, manual only).**
  Removes the module's own rules and the policy files that describe
  them, then verifies nothing owned remains — `cleanup()` exposed as a
  command, not a new removal mechanism. Foreign qdiscs and filters are
  never touched, a shared clsact hook stays in place, and on failure the
  state files are kept so a later run can retry. A police filter at a
  module prio that survives is reported as foreign, not deleted. The
  WebUI API exposes it (`api.emergencyCleanup()`); the dashboard button
  waits for PR #4's async job runner.

- If restoring the previous policy itself fails verification, the
  fallback is fail open to no-limit, loudly (owned rules cleared and
  verified gone, ERROR log + `qos.error`, policy files keep describing
  the previous policy so the next supervisor tick retries the restore).
  This fallback is **provisional** — a safety trade-off, pending the
  user's explicit call.
- `hotspot.sh` gains a `gateway` subcommand (the upstream gateway, for
  the connectivity test).

- New `tests/test_rollback.sh` (mock tests M0–M13): a successful apply
  does not roll back; kernel-verification failure restores the previous
  policy; baseline-pass → after-fail rolls back; baseline-fail commits
  with a warning and no rollback; inconclusive (no reachable client)
  commits with a warning; emergency cleanup removes only owned rules
  and leaves foreign qdiscs/filters alone (second run is a no-op);
  rollback never rewrites `timers.conf` and the timer still restores at
  expiry; after a rollback, reconcile reports no drift and installs
  nothing; repeated applies leave exactly one node at the latest rate
  and the snapshot describes the previous policy; a failed restore
  fails open to no-limit, loudly, with the policy files kept for the
  next tick; the snapshot predates the previous-interface cleanup; no
  usable ping degrades to kernel-verification-only rollback and doctor
  reports it as FAIL; `rollback_auto=0` disables rollback and leaves
  the half-installed state in place; a refusal before any mutation
  (foreign qdisc) does not roll back. The `tc` mock models install
  failure and verification mismatch for the new failure modes, and a
  new `ping` mock scripts pass/fail/inconclusive per invocation.

### Still open / needs a real device (Xiaomi 2209116AG)

- **On-device verification is pending (device testing is paused).**
  Nothing in this change has run on a phone: whether hotspot clients
  answer ping (T2's core assumption), which `ping` binary and flags
  the phone has, whether an upstream outage leaves a good policy in
  place, and whether emergency cleanup leaves the hotspot usable all
  still need the on-device checks (D-1–D-9 in the feasibility review).

- **Weekly per-device history (`analytics.sh history devices-weekly [mac]`, V2-C).**
  Aggregates the retained per-device daily rows (`data/analytics.devices`,
  `day|mac|down|up|drops`, written by the V2-A accounting in PR #5) into one
  row per Monday-start week and MAC:
  `week_start|mac|down_bytes|up_bytes|up_drops|days`, where `week_start` is
  the Monday of the week and `days` is the number of daily rows folded in,
  so a partial week (a device seen on 2 of 7 days, or a week at the retention
  edge) is visible as such instead of looking like a full week. An optional
  MAC argument restricts the view to one device (case-insensitive). It is a
  window over the retained rows, not a separate store: only rows inside the
  same 30-day retention window `prune` applies are counted, so the weekly
  view never needs more history than the 30 days V2-A retains (verified
  against PR #14: V2-B reads the same folded rows but does not change the
  retention, so the 30-day window stands). Weeks are computed by pure awk
  date arithmetic (days-from-civil / civil-from-days, the inverse of
  `scgkeg_epoch_ymd`), since Android's toybox `date` has no portable
  day-of-week option; rows that fail validation (bad day, non-numeric
  bytes, an impossible day such as Feb 30) are skipped, never counted.
  Merges after PR #5 (V2-A). On-device verification is pending (device
  testing is paused).

- *All timestamps are UTC; all day boundaries are UTC (C-C12).** Log lines
    (`scgkeg_log`, the lifecycle scripts' `log()`, the timer expiry log) now
    use `date -u` instead of local time, and `analytics.sh today()` now
      derives the day from `scgkeg_epoch_ymd()` (UTC by arithmetic) instead of
  local `date '+%Y-%m-%d'`, so the log timestamp, the epoch day and the
    analytics day can no longer disagree near midnight (an event at 00🕥:30
    local, UTC+2, used to be logged under the local date while belonging to
  the previous UTC day). The doctor's log-error check already used the UTC
    day and needed no change. Documented in `docs/ARCHITECTURE.md`
    ("Time base"). No retention change (30 → 62 days stays V2-B's decision),
    no timezone option, no change to timer expiry semantics. Visible change
    on the reference device: log timestamps now read two hours earlier
    (UTC instead of EET) — that is the fix itself.
  ### Added

- **Bypassed upload limits are now displayed as bypassed (U2 — Phase 1,
  Universal Discovery Engine).** Wherever the upload limit is shown —
  `qos_engine.sh status` (`Upload limit:`), the doctor's `upload-probe`
  check, and the WebUI (which reads that same status line) — the
  rendering is driven by the probe verdict in `data/offload.probe`
  (`scripts/common.sh`: `scgkeg_upload_limit_line`,
  `scgkeg_probe_signature`): `bypassed` / `partial` render as
  `configured X — NOT enforced (bypassed|partial)` with the measured
  numbers (police Sent bytes vs interface RX bytes, the fraction, the
  pref), and the police is labelled as staying installed only to cap
  the non-offloaded residue; `enforced` shows the limit as enforced
  with the fraction; `inconclusive` / no probe yet / a probe result for
  a different policy (stale signature) render as `unverified — run a
  speed test, then re-probe`. A probe result left behind after the
  limit was cleared is labelled historical by the doctor, never
  presented as current. Display only: the enforcement path is
  untouched, and the verdicts are covered by fixture-driven tests
  (`tests/test_honesty.sh`: all four verdicts + no-probe + stale +
  per-device-only). On-device verification is still pending.

## v1.4.1 (2026-12-05)

- **Daily quotas per device (V2-B, download-first).** A quota is MAC-keyed
  (`data/quotas.conf`, registered in `database.sh` — the `devices.conf`
  quota column is not a safe store, `device_manager.sh refresh()` writes
  `"-"` into it for every live device) with a daily, weekly or monthly
  period, separate download/upload allowances, warnings at 80%/90%/100%
  once per cycle per direction, extra-quota grants for the current cycle
  only, and automatic reset at the local cycle boundary (daily midnight,
  weekly Monday 00:00, monthly `cycle_start_day` 00:00 clamped to the last
  day of shorter months). There is no wake mechanism: the reset happens on
  the first supervisor tick after the boundary, and the log says on-time
  (within one supervisor interval) or catch-up (with the elapsed seconds
  after midnight for daily, or the period-start date for weekly/monthly).
  Commands: `quotas.sh set|get|list|usage|status|grant|clear|tick|evaluate`,
  plus `active-rate` / `base-rate` read helpers for the timer interlock.
  A device with no limit gets a counting class (download) and/or counting
  police filter (upload, only when an upload allowance exists) at the
  unlimited ceiling (100000 kbit/s), retried silently each tick until it
  succeeds; `clear` removes them only when the recorded rate is exactly
  the ceiling, no timer is running, and the counting flag is set. Usage is
  read from the folded rows of `data/analytics.devices` (the V2-A
  contract) — never from live counters, so a counter reset cannot trigger
  a quota. A grant below 100% lifts an active action immediately, in the
  same invocation. At rollover the action is restored (or parked in
  `device.bind` with ip `"-"` when the device is away, so a returning
  device gets the base rate, not the expired action rate), markers and
  grants are cleared, and no new quota or timer record is created. On a
  restore failure the device limit is removed rather than leaving the
  device throttled by an expired quota; if even the removal fails, the
  recorded policy is rewritten to the base rate so `reconcile()` repairs
  it next cycle. The diag bundle includes `quotas.conf`, `quotas.state`
  and `analytics.devices` automatically (every file in the data directory
  is dumped), and `doctor.sh` warns about a quota with no counters
  (`quota-no-counters`) and a recorded action that is not live
  (`quota-action-not-live`). The WebUI API exposes quotas (`api.js`:
  `quotas()`, `quota(mac)`, `quotaUsage(mac)`, `setQuota(...)`,
  `grantQuota(...)`, `clearQuota(...)`); the device-table display follows
  after the WebUI rework (PR #4) merges.
- **Download quotas enforce; upload quotas are gated on the offload fix.**
  The action is `throttle` (to a configured rate) or `soft-block`
  (1 kbit/s); there is no hard-block primitive, so `block` is refused.
  The action rate is written into the recorded policy in `qos.devices`,
  so `reconcile()` does not undo it, and the pre-action rate lives in
  `quotas.state` (`previous_down` = the live recorded rate at fire time,
  `base_down` = the timer's previous when a timer was running, else the
  same). While an action is active and usage stays at or above 100%, the
  tick re-asserts the action rate if the recorded rate drifted and no
  timer is running. Upload usage is shown only as a labelled lower bound
  ("policed traffic only"): the ingress police counters under-count real
  upload while the IPA hardware offload bypasses the filter, so no upload
  action is wired until the offload fix lands. Quotas are IPv4-only.
- **Timer/quota precedence: the more restrictive rate wins.** `timers.conf`
  rows gained a sixth field `rate` (the timer's own rate). When a timer is
  set while a quota action is active, its `previous` is the quota base and
  its rate is applied only when more restrictive than the quota rate. When
  a timer expires while a quota action is active, the class stays at the
  quota rate. When a quota period rolls over while a timer is running, the
  quota restores to the timer's rate; when the timer later expires it
  restores the timer's previous (the quota base). Each subsystem owns its
  own state file and only reads the other's. Note for PR #6: its
  `timers.sh tick()` also reads `timers.conf` with five variables and its
  `store()` writes five-field records — it needs the same sixth-field
  treatment when it rebases onto this change (or vice versa).

- **`reconcile()` now repairs per-device upload filters.** It used to
  repair per-device download policies only, so a driver reset or another
  tool could silently drop an upload filter while the global police
  survived. The repair loops over `qos.devices.up` for the active
  interface, verifies each filter with `ingress_device_single`, and
  delete-then-adds it via `install_device_up_filter` when the read-back
  disagrees, logging `device upload policy restored`. This also benefits
  existing per-device upload limits, not just quotas. (The repair
  previously did not run at all: the `SCGKEG_TC_HTB` guard was never
  satisfied inside `reconcile()`, because every tc call there runs in a
  child subshell — `scgkeg_tc_resolve` is now called directly in
  `reconcile()` before the guard.)

### Notes

- **This chunk merges after PR #5 (V2-A).** It consumes the
  `analytics.devices` contract (`day|mac|down|up|drops`, 30-day retention)
  and `device-counters` without vendoring V2-A code; its tests use fixtures
  for the counters file and do not depend on V2-A being on main.
- **Monthly windows need `analytics.devices` retention raised from 30 to
  62 days.** That code lives in PR #5's `analytics.sh`, so it cannot be
  changed here without vendoring V2-A code; until it lands, monthly
  windows are effectively capped at 30 days (under-count only, safe
  direction).
- **On-device verification is pending.** Device testing is paused by the
  user; the suite below is shell tests with fixtures and the mock `tc`.
- **Full IPv6 per-device shaping (dual-stack, V2-F).** A device limit now
  installs an IPv6 sibling filter next to its IPv4 filter, in both
  directions, following the device's whole address set from the neighbour
  snapshot (stable + temporary privacy addresses; only global unicast
  `2000::/3` counts — link-local, `::1`, ULA and multicast are excluded).
  Download: one `protocol ipv6 … match ip6 dst <addr>/128` filter per
  address at the same prio and class as the IPv4 filter, so IPv4+IPv6
  download share one cap. Upload: one police node per protocol at the
  same prio, plus a second catch-all `protocol ipv6 prio 999` filter —
  upload is therefore capped **per protocol** (up to twice the rate across
  both protocols); this is inherent to police nodes and is documented,
  not hidden. `reconcile()` follows address rotations (new address gets a
  filter, rotated-away one loses it, IPv4 untouched). New state files
  `data/qos.devices.v6`, `data/qos.devices.up.v6` and `data/devices.v6`;
  the `tc` test double models `protocol ipv6` / `match ip6 dst|src`.
- **Live IPv6 capability probe.** Whether `tc` ss171113 / kernel 4.14.357
  accepts `match ip6` at all is unestablished, so every IPv6 install is
  gated by a probe that installs, verifies and removes a throwaway filter
  matching only `2001:db8::1` (RFC 3849). On failure IPv4 proceeds
  untouched and IPv6 is reported as `ipv6-unsupported`, distinct from
  `ipv6-unshaped`. The probe runs only when a device actually has a
  global IPv6 address, so IPv4-only applies make no extra `tc` calls.
- **Per-device IPv6 coverage reporting.** `status()` and the doctor report
  live coverage (`full` / `PARTIAL` / `unsupported` / `unknown`) computed
  from the snapshot plus a kernel read-back; the doctor keeps
  `ipv6-shaped`, `ipv6-unshaped` and `ipv6-unsupported` as three distinct
  states, and `proof.sh` names an uncovered address as an IPv6 bypass the
  class counters cannot see. `strict_dual_stack=1` in `settings.conf`
  (default off) makes the doctor fail a partially limited device instead
  of warning, and a partial apply never prints a bare "Applied" success.
  A failed IPv6 address leaves its verified siblings installed; only the
  failed address is uncovered and retried by reconcile.
- **On-device verification is pending** (device testing is paused):
  whether the hotspot assigns global IPv6 at all, the exact `tc filter
  show` rendering of an `ip6` match, whether the kernel actually matches
  `ip6`, and IPv6 upload enforcement, which waits for the IPA-offload
  verdict — the same bypass that defeats IPv4 upload policing would
  defeat IPv6 upload policing. Upload-counter summation per MAC
  (IPv4+IPv6 counters into one device row) is a V2-A-contract item to be
  completed when V2-F meets the unmerged per-device accounting work.
- **Bundled `tc` slot with checksum harness and doctor reporting (V2-J).**
  The module can now fall back to a bundled iproute2 `tc` in `bin/tc` on
  phones whose ROM ships no usable one, and the whole slot is wired even
  though no binary ships yet (see below). `scgkeg_tc_resolve()` now
  prefers `/system/bin/tc` when present — a system binary kept current by
  the ROM must win over a bundled copy that can go stale — with the
  bundled binary as the fallback, then KernelSU BusyBox `tc`, then `PATH
  tc` (previously the bundled binary was tried before the system one).
  The resolved source is recorded as `SCGKEG_TC_SOURCE` (`env | system |
  bundled | busybox | path`), printed by `qos_engine.sh capabilities`
  as `tc_source=` alongside the new `tc_bundled=` line, and printed by
  the doctor in the `tc` line. A bundled binary is only trusted with a
  checksum record: `scgkeg_bundled_tc_status()` reports `verified` /
  `mismatch` / `unverified` / `unchecked` / `absent` against
  `bin/tc.sha256`, the doctor reports it as `bundled-tc`, and `build.sh`
  refuses to package a `bin/tc` whose checksum record is missing or does
  not match (and makes a packaged `bin/tc` executable — the generic
  packaging rule leaves non-`.sh` files at 0644). When the bundled
  binary runs, the engine sets `TC_LIB_DIR` to the module's `bin/` so
  the binary finds its qdisc/filter plugin `.so` files.
- **No verified bundled binary ships yet — the binary is deferred.**
  A fully static `tc` cannot work: `tc` loads its qdiscs as plugins
  (`q_htb.so`, `f_u32.so`, …) with `dlopen`, so a static binary starts
  but cannot display or change any qdisc (verified against the iproute2
  6.9.0 source: `get_tc_lib()` honours `TC_LIB_DIR`, `tc/tc_util.c`).
  The build environment was assessed on 2026-12-04: iproute2 6.9.0
  source is fetchable (tarball SHA-256 recorded in `bin/README.md`), a
  musl cross toolchain is reachable, but there is no Android NDK, no
  aarch64 cross compiler and no `qemu-aarch64` here (no apt candidate),
  so a built binary could not be smoke-tested — and the snapshot-push
  transport used to publish branches rejects binary contents, so a
  binary could not be pushed through this channel at all. Shipping one
  needs a cross toolchain (NDK or musl), a qemu smoke test, and a
  binary-capable push. `bin/README.md` records the full assessment, the
  slot contract and the manual-install path. On-device verification is
  pending (device testing is paused).
- **fq_codel leaf qdiscs under every HTB class (V2-D).** The module shaped
  with HTB but attached no AQM leaf, so queues could grow unbounded under
  load (the v1.3.3-mv1 diagnostic showed ~182 KB HTB backlog / ~1.6 s
  queueing at 880 kbit/s). The default class (`1:10`) and every per-device
  class (`1:1xx`) now get a `fq_codel` leaf (`tc qdisc replace dev <if>
  parent 1:<minor> handle <minor>: fq_codel`), verified by read-back from
  `tc qdisc show`. The old module attached fq_codel only to the default
  class, so only unmatched traffic benefited. Installation is
  capability-gated: on a kernel without fq_codel the class still works
  without a leaf, the apply never fails, and the outcome is recorded in
  `data/qos.fq_codel` (a negative is re-probed after a day) and reported
  by `doctor.sh` (`fq-codel`), `qos_engine.sh status` (leaf count) and
  `capabilities` (`tc_fq_codel=1|0|unknown`). Reconcile restores a missing
  leaf without rebuilding the tree, and a repeated apply leaves exactly
  one leaf per class (`qdisc replace` with an explicit handle replaces in
  place). Leaf parameters are the kernel defaults (target 5 ms, interval
  100 ms). On-device verification is pending (device testing is paused).
## v1.4.0

- **"Limit lost" events (V2-K).** When the supervisor's reconcile finds a
  saved limit missing from the kernel — a root qdisc gone or replaced, a
  device class/filter dropped, an upload police filter gone — and repairs
  it (or tries and fails), the loss is now recorded as a structured event
  in `data/qos.events` (`timestamp|scope|reason|detail|state`, last 20
  events) instead of living only in `service.log`. Reasons are
  `root-missing`, `root-changed`, `rate-mismatch`, `device-policy-lost`,
  `upload-policy-lost` and `repair-failed`. An open loss is recorded once,
  not once per tick; the event is marked `restored` when reconcile verifies
  the limit back in place, and clearing a limit deliberately clears its
  open events. `qos_engine.sh status` shows the recorded/unresolved counts
  and the latest event (the WebUI dashboard displays that status output, so
  the event is visible there with no WebUI change), and the diagnostic
  bundle includes the events file as its own section. A dismiss action in
  the WebUI is a follow-up for after the WebUI responsiveness work (PR #4)
  merges. On-device verification is pending (device testing is paused).

- **The diagnostic bundle now includes the supervisor log (`log/service.log`).**
  The bundle's "service log" section actually dumped the module log
  (`log/scgkeg.log`): `diag_export.sh` runs standalone, so `common.sh`
  defaulted `SCGKEG_LOG_FILE` to `scgkeg.log`, while the supervisor writes
  its tick, reconcile and timer-restore events to `service.log` — a real
  124 KiB supervisor log was missing from a 2026-12-04 bundle, so
  supervisor timing could not be proven from a diag. The bundle now
  includes `service.log` as its own "supervisor log" section, capped the
  same way as every other log (last 400 lines, `SCGKEG_DIAG_LINES`), and
  the header says so. The old section is relabelled "module log" (it was
  never the service log). When the export runs under the supervisor,
  where `SCGKEG_LOG_FILE` already is `service.log`, it is included once
  instead of twice. A missing `service.log` is reported as `(missing)`,
  like any other absent log.

- **Doctor checks file modes, and boot repairs them (V2-I).** The connector
  stripped the exec bit from `diag_export.sh` (found at 644 on device
  2026-12-04) and nothing caught it, because `doctor.sh check_files` only
  tested presence. The doctor now has two mode checks: `file-modes` expects
  0755 for every file the module must execute (module-root scripts,
  `scripts/*.sh`, `bin/tc` when present, and `build.sh` / `tests/mocks/*`
  when present — the last two are not shipped in the zip, so an installed
  module never fails on them), and `state-modes` expects 0700 for the state
  directories and 0600 for the state files the module itself guarantees. A
  wrong mode is a failure naming the file and the expected/actual mode; a
  mode that cannot be read at all (no usable `stat` or `ls`) is a warning.
  Modes are read by the new `scgkeg_file_mode` helper in `common.sh`
  (`stat -c %a`, with `ls -ld` parsing as the fallback).
- **Boot permission repair.** `post-fs-data.sh` now ensures the module's
  modes once per boot: 0755 on its executables, 0600 on the known state
  files, 0700 on the state directories, and logs the result to `boot.log`.
  This is a bounded boot action, not a background permission service:
  nothing re-runs, nothing outside the module dir and the state dir is
  touched, and `chmod` is idempotent, so a second run changes nothing.
  `database.sh` now also chmods 0600 on the write paths that did not
  (`delete`, `repair`, the schema rewrite in `migrate`), so the 0600 the
  doctor enforces holds on every write, not just on `set`.

- **The offload guard now says why it failed.** Diagnostic `scgkeg-diag-20261204-114309` showed one bare warning — "could not disable tethering hardware offload" — with no way to tell whether the `settings` read, the write or the read-back had failed: both commands discarded their output. `offload.sh ensure` now captures the `settings get`/`put` exit status and output, and the warning carries the observed value, the put result and the read-back result; the success line records the observed value too, and `data/offload.changed` records the value that was set (the diag had no change record at all).
- **The guard is re-asserted on every supervisor cycle.** The IPA offload path switches on when the hotspot starts, before any limit is applied — so a restart could leave the setting lost while limits still exist, and the guard only ran after an apply/remove. `qos_engine.sh reconcile` now re-asserts the guard; `ensure` is silent while the setting is already 1, so this adds no log lines to a healthy cycle.
- **The diagnostic bundle now carries the police counters.** The ingress section only read `tc filter show dev IF ingress` (no `-s`), so the police node's packet/byte/drop counters were invisible and a diag could not tell a bypassed filter from a broken rate — exactly the question the 2026-12-04 upload test left open (256 kbit/s installed, fast.com read 5.8 Mbps). The bundle now also dumps `tc -s filter show dev IF ingress` for every interface.
- **A timed limit now restores within ~1-2 s of expiry instead of up to
  ~30 s late.** Diagnostic `scgkeg-diag-20261204-094003` showed a global
  timer (512 kbit/s for 60 s, previous 256) that expired 09:36:41 while the
  limit was still 512 at 09:37:06: the supervisor only runs `timers.sh
  tick` once per cycle (default INTERVAL 30 s), so the restore could only
  fire at the next tick, racing the user's manual intervention at 09:37:13.
  Shortening the tick cadence was rejected (battery/CPU on a phone), so
  `store()` now arms a detached one-shot waker per timed set: it sleeps
  until the timer's expiry and then runs `timers.sh _wake`, which ticks
  once. The supervisor tick stays the authority and the backstop — timer
  records are absolute epochs, so if the waker dies (reboot, kill) or the
  state lock is busy when it wakes, the tick still expires the timer on
  its next cycle, exactly as before. The waker takes the lock only after
  its sleep (never across it, so it cannot block other operations), is
  spawned with the inherited `SCGKEG_LOCK_HELD` flag cleared so its tick
  runs under a lock it took itself, exits after one tick, and is a no-op
  when the timer was removed early or re-timed to a later expiry. Restore
  semantics are unchanged (PR #3's previous-inheritance fix stands).
- **The WebUI no longer freezes on every button.** A limit apply used to
  block the page for 10–15 s: the bridge call waited for the whole shell
  command (state lock, tc calls, then a dashboard refresh that re-ran a
  full hotspot detect and a device-list refresh), and a device-tab Apply
  paid for three hotspot reconciles (apply, refresh, list). Long actions
  now run as background jobs (`scripts/webui_job.sh start`, polled with
  `status` — one `cat` of a small file): the start call returns in
  milliseconds, the button shows the elapsed time while the job runs, and
  the page — including the countdown below — stays responsive. The
  dashboard also reads the cached interface (`hotspot.sh active`, one
  `cat`) instead of re-running detect on every refresh, and
  `device_manager.sh list` is a pure read now (the supervisor refreshes
  every cycle; the Refresh button refreshes explicitly). No engine
  behaviour changed: rates, filters and timers are applied exactly as
  before, only the path that runs them.
- **Timer countdowns tick live.** The dashboard and the device rows showed
  a static "ends in Ns" that only moved after a manual Refresh. The page
  now re-renders the remaining time from the timer's expiry epoch once a
  second; when a countdown reaches zero it re-fetches the state (the
  limit may have changed) and re-fetches once more after 15 s, covering
  the supervisor tick that restores the previous limit up to a cycle
  later. The Refresh button still works as before.
- **The device list stops double-counting.** The dashboard counted every
  record, including offline ones from a previous subnet, as "connected",
  and `hotspot.sh status` counted the IPv6 link-local row of a phone as a
  second client. The dashboard now counts live devices only (offline
  records are shown as "+N offline"), offline rows are dimmed and show
  when they were last seen, and the status count is one row per MAC (the
  IPv4 row wins; a global IPv6 row is kept only when the MAC has no IPv4
  row). The snapshot file itself is unchanged.

- **Per-device manufacturer and model line.** Each device row now shows
  the vendor from the MAC OUI (`scripts/oui.txt`, 974 prefixes from the
  IEEE registry, filtered to handset/mobile vendors), the DHCP hostname
  the client sent (dnsmasq leases), and a confidence badge: confirmed
  (real MAC, OUI hit), likely (a DHCP name, but no certain vendor),
  unknown (neither). A locally-administered (randomized) MAC is shown as
  "Random MAC" and never guessed — on a network where every client
  randomizes, the line comes from the DHCP names alone. The model is only
  ever a guess from that name (e.g. Redmi-Note-12); the codename is not
  promised.

- **Per-device byte accounting (V2-A, first v2.0.0 chunk).** The supervisor
  sample now also reads the kernel counters the module owns and folds them
  into `data/analytics.devices` (`day|mac|down_bytes|up_bytes|up_drops`,
  30-day retention, same atomic-write + backup discipline as the other
  state files):
  - `qos_engine.sh device-counters [IFACE]` — one `tc -s class show` for
    download (HTB class Sent bytes, device minors 100-999) and one
    `tc -s filter show … ingress` for upload (police Sent bytes, slots
    10-99), resolved to MACs: class → IP via `qos.devices`, prio → IP via
    `qos.devices.up` (the filter's own `match ip src` is authoritative
    when the record disagrees), then IP → MAC via `device.bind` with
    `clients.snapshot` as fallback. Rows that cannot be resolved to a MAC
    are skipped and counted on stderr, never attributed to anyone.
    Read-only, no state lock. With only BusyBox `tc` there are no class
    counters, so it prints a warning and no rows instead of pretending.
  - `analytics.sh` folds deltas against `run/analytics.devices.last`
    (`mac|dl_class|dl_bytes|up_prio|up_bytes|up_drops`). Counters are keyed
    by MAC, not IP, so a device that moves to a new address (hotspot
    subnet change) keeps its history. A counter that went backwards — a
    qdisc rebuild zeroes the counters — or a class/prio that changed
    re-baselines that direction instead of counting as negative usage or a
    huge jump. `up_drops` is the packet count the police dropped, reported
    separately and never added to usage. The catch-all upload slot
    (pref 999) and netd's BPF slots (pref 2/3) never produce a row.
  - Engine-side data surface for the future WebUI: `analytics.sh devices`
    (today's rows), `analytics.sh history devices` (all retained rows),
    and a separate "Per-device today" section in `status`. Interface
    totals are still shown separately and never presented as per-device
    usage.
  - `analytics.devices` is a registered database file: `database.sh list`
    reads it, `backup` includes it, `repair` restores it.
  - Tests: new `tests/test_counters.sh` (6 assertions: both `tc -s`
    parsers against real-shaped listings, hex and dotted matches, BPF and
    catch-all exclusion, missing Sent lines) and a per-device section in
    `tests/test_analytics.sh` (28 assertions: baseline, delta folding,
    counter reset, address change, class-id reuse, unresolvable class,
    pruning, `devices`/`history devices`/`status`, interface row
    unaffected) plus backup/repair coverage in `tests/test_database.sh`
    (4 assertions). Full suite 520 passed / 0 failed. The mock `tc` now
    models `-s` ingress filter output (multi-line blocks with hex matches
    and Sent lines from `ingressstats.$dev`).
  - Not yet verified on-device: per-device `match ip src /32` upload
    matching, rate enforcement under real upload load, the police Sent
    reading (compare a per-device upload delta against a known upload
    size), timer restore for upload, and a day of sampling (daily row
    survives). No WebUI change in this chunk; the WebUI reads the new
    commands later.
    
## v1.3.5 — duplicate u32 nodes, timer previous, update.json automation

- **Re-applying a limit no longer stacks duplicate u32 filter nodes.**
  Diagnostic `scgkeg-diag-20261204-094003` showed THREE pref-999 ingress
  police nodes on wlan2 (256, 256, 1024 kbit/s) after three
  `apply-global-up` calls, and the kernel enforces the OLDEST node — so
  the effective upload limit was 256 while the status and the saved policy
  reported 1024. Root cause: `tc filter replace` without an explicit
  handle creates a NEW u32 node per call for catch-all matches instead of
  replacing the old one (the same stacking was seen on the download side:
  four identical nodes at pref 101). Every apply now deletes the module's
  node at the target pref before adding (delete-then-add) — global upload
  (pref 999), per-device upload (prios 10-99), and per-device download
  filters — and verifies exactly one node remains at the pref with the
  requested rate, retrying once before failing loudly. The install uses
  `filter add` (after the pre-delete the slot is empty, so `add` cannot
  fail with EEXIST); this also resolves the v1.3.4 limitation that
  `filter replace` with the `ingress` selector was never device-verified —
  `filter add` was the exact form verified on-device. The same
  delete-then-add is used by `reapply_devices` and the reconcile
  device-restore path. The test mock now models the kernel: a replace of a
  catch-all u32 without a handle appends a node, so the regression tests
  (triple apply with different rates → one node at the newest rate) fail
  on the old engine. Download shaping behavior is otherwise unchanged.
- **Status and doctor report duplicate filter nodes.** The pre-fix state
  was invisible: the doctor reported 0 warnings while three nodes
  disagreed about the rate. Status now prints a warning line with the
  node count, the effective (oldest) rate and the recorded rate for any
  module-owned pref with more than one node — upload (ingress) and
  download (egress) — and the doctor warns the same way (`upload-duplicates`
  / `device-duplicates`) with advice to re-apply the limit.
- **Cleanup no longer refuses because a foreign filter sits in 10-99.**
  The old verification failed whenever ANY filter sat at a prio in
  10-99/999, so a foreign filter left the module's state files
  undeletable. Cleanup now verifies only the module's RECORDED prios for
  that interface are gone (plus 999 when it is the owner interface) and
  leaves foreign filters untouched.
- **A timed limit set after an expired one records the live limit as its
  previous.** `existing_previous()` reused the `previous` field of a timer
  record that had already expired but had not been consumed by the tick
  yet: timer 1 (512 for 60s, previous=256) expired at 09:36:41 without
  the tick consuming it, and a second timer set at 09:37:13 inherited
  previous=256 although the live limit was 512. Only a record that is
  still running lends its previous limit; an expired one is ignored and
  the live limit becomes the new previous. Re-timing an ACTIVE timer
  still keeps the original previous. The restore itself was already
  correct — it applies the previous limit and deletes the record, with no
  re-arming — and the expiry tests (restore, no record left, second tick
  no-op) already covered it for both global and device timers.
- **Timer expiry is logged where the diagnostic bundle can see it.** The
  supervisor tick runs with `SCGKEG_LOG_FILE=service.log`, which the
  bundle does not include — so a restore was invisible in the diagnostic
  log. Expiry outcomes are now also written to the data log
  (`scgkeg.log`), in addition to the main log.
- **update.json describes the latest release again.** The committed file
  was still v1.3.2/132 with the old-owner URLs, so the updater never
  offered v1.3.4. It is now the file generated by `build.sh --zip-url`
  from the v1.3.4 module.prop (v1.3.4/134, new-owner download and
  changelog URLs). The release workflow now regenerates update.json on
  every tag push and commits it back to main, so it can never go stale
  again; the commit is a no-op when unchanged, and the push cannot loop
  (the release job requires a tag ref, and pushes made with GITHUB_TOKEN
  do not trigger workflows). The committed file's invariant is now
  "matches the latest release", which an offline test cannot check — the
  update.json test checks the GENERATED output in a temp dir instead
  (it already did; a comment now says so).

### Known limitations

- The supervisor tick runs every 30 s, so a timer restore can be up to
  ~30 s late. The tick cadence is unchanged in this release.
- Per-device upload matching (`match ip src /32`) and rate enforcement
  under real upload load are still unproven on the device: only the
  catch-all match and the install path were verified. The timer restore
  for upload limits is likewise only proven for download limits so far.

## v1.3.4 — ingress policing uses the `ingress` selector on a shared clsact hook

- **Upload limits install on Android's shared clsact hook.** Every ingress
  filter command used `parent ffff:`, the parent for a plain ingress qdisc,
  and the kernel rejected it with `RTNETLINK answers: Invalid argument` on
  the shared clsact qdisc netd attaches to the hotspot interface — so no
  upload limit ever installed on the device, while download shaping worked.
  Verified on-device (Redmi Note 12 Pro 4G, kernel 4.14.357-reforge, tc
  iproute2-ss171113): `tc filter add dev wlan2 ingress protocol ip pref 500
  u32 match u32 0 0` and the police variant (`police rate 512kbit burst 3000
  drop`) both install with exit 0 and show `police 0x1 rate 512Kbit burst
  2999b mtu 2Kb action drop`. A new `scgkeg_set_ingress_parent()` resolves
  the selector per interface — the bare `ingress` selector on a shared
  clsact, `parent ffff:` on a plain ingress qdisc — and every ingress
  filter command (install, verify, delete, status, doctor probe, diagnostic
  export) routes through it. Deletes use the matching form: `filter del dev
  IF ingress pref N` on clsact (exactly the device-verified form), the old
  `parent ffff: prio N u32` form on a plain ingress qdisc. The qdisc-add
  path is unchanged, and the cleanup safety semantics are unchanged:
  per-device filters before the catch-all, verification that owned filters
  are gone, state files deleted only after verification, the shared clsact
  and foreign filters never touched. Why the numeric `parent ffff:fff1`
  still answers ENOENT while the `ingress` selector works is not
  established and is not claimed here.
- **Doctor proves ingress policing instead of inferring it.** `doctor.sh`
  printed "ingress policing available" from the tc binary kind alone, which
  was wrong on a device where every install failed. It now installs a real
  probe filter (bare u32 at pref 500, outside the module's and netd's
  slots), verifies it appears, deletes it, verifies it is gone, and reports
  ok only if every step passes; a busy probe slot, a failed install, or no
  hotspot interface is a warning with the reason, and the probe never
  touches a filter that is already there. The diagnostic bundle's ingress
  section likewise reads `tc filter show dev IF ingress` instead of
  `parent ffff:`, which showed nothing on clsact.
  under real upload load are still unproven on the device: only the
  catch-all match and the install path were verified. The timer restore
  for upload limits is likewise only proven for download limits so far.
- `filter replace` with the `ingress` selector was not literally the
  device-verified form (`filter add` was); the first on-device apply after
  this release is the check for it.

## v1.3.3-mv1 — timers lock, soft-block burst, HTB quantum, honest offload, IPv6 warning, efficiency

- **Timers take the state lock.** `timers.sh` took no lock while
  `qos_engine.sh` did, so a timed limit and a manual change could
  read-modify-write `timers.conf` at the same time. All mutating timer
  commands (`global`/`device`/`block`/`cancel`/`tick`) now take the shared
  lock with a trap release, and `store()` plus `scgkeg_timer_drop()` /
  `scgkeg_timer_rekey()` take it when the caller holds none. A `qos()`
  child inherits `SCGKEG_LOCK_HELD=1`, so its own take is a no-op and this
  cannot deadlock with it. `list` stays read-only and takes no lock.
- **Soft-block burst.** `scgkeg_burst_bytes()` clamped the burst to a
  3000-byte floor, so a 1 kbit/s soft-block could pass ~24 kbit in a single
  burst. The floor is now one full-size packet (1500 bytes, one MTU): a
  single MTU packet still passes, the average over any longer window is
  still the configured rate, and normal rates are unaffected in practice
  (256 kbit/s → 1500 bytes, 1 Mbit/s → 3072 bytes).
- **Police/TBF burst split.** The 1500-byte floor is for HTB classes only
  (soft-block). Police filters and the TBF root use a separate
  `scgkeg_police_burst_bytes()` with a 3000-byte floor, because a bucket
  below ~2 MTU drops full-size packets on an otherwise idle link.
- **Shared-clsact upload cleanup no longer orphans police filters.**
  `clear_global_up()` on Android's shared clsact hook logged the module's
  police filters as gone and deleted the ownership, policy and device
  records without deleting anything, so the global (prio 999) and
  per-device (prio 10-99) upload filters kept dropping packets after a
  clear or an uninstall. A standalone `remove_owned_upload_filters()`
  now deletes the module's own filters one by one (per-device first, then
  the catch-all), verifies from `tc filter show` that none of its prios
  remain, and never touches the clsact qdisc or any state file itself;
  `clear_global_up()` and `cleanup()` share it, so Clear and Uninstall
  take the same removal path, and the state files are deleted only after
  verification passes. A filter that refuses to go keeps the records and
  fails the clear (uninstall keeps the state and writes
  `cleanup.pending` for a later retry).
- **HTB ceiling and quantum.** The devices-only ceiling was 1 Gbit/s,
  which forced a leaf quantum far above one MTU and the kernel logged
  "quantum of class ... is big" (seen in the v1.3.0 diagnostic). The
  ceiling is now 100 Mbit/s — still far above the uplink a tethered phone
  realistically carries — `scgkeg_r2q_for()` can now grow to 10000 and
  aims the quantum at ~1500 bytes (r2q 8333 at the new ceiling), and every
  htb class the module installs carries an explicit `quantum 1500`,
  because one r2q cannot satisfy both a 100 Mbit/s total and a
  200 kbit/s leaf at once. Trade-off: on a genuinely faster link an
  unlimited device in devices-only mode is capped at 100 Mbit/s; a global
  limit is unaffected.
- **Offload: honest, not false.** Software cannot confirm that tethering
  hardware offload is off, and nothing in this release claims it can.
  `offload.sh status` now prints `Confirmed: no — software cannot
  confirm; run proof.sh`, records when the setting was changed
  (`data/offload.changed`) and when the hotspot last started
  (`run/hotspot_started`), and a new `offload.sh restart-needed` fires
  only when an IPA `enable=1` line appears in dmesg after the guard was
  set to 1. `proof.sh` and `doctor.sh` both print a `restart hotspot`
  warning in that case, and the WebUI says the Measure verdict is the
  only confirmation.
- **Update URLs follow the repo rename.** The owner is now
  `geka-instinct` (was `gekainstinct-lab`); `module.prop`'s `updateJson`
  and the changelog URL `build.sh` writes into a generated `update.json`
  point at the new owner. The checked-in `update.json` itself is left
  alone: it is generated by the release build (`build.sh --zip-url`),
  which now writes the new owner, so hand-editing it would be overwritten
  at release time.
- **Device list was always empty when no timer was set.** `list` (and the
  WebUI Devices tab, which reads it) printed only its header while a
  device record existed — seen in the 20:38 and 20:55 diagnostics, where
  `devices.conf` held the client and no `timers.conf` existed.
  `list_devices()` fed `timers.conf` to awk as the first input file and
  told the files apart with `FNR==NR`; with an empty or missing timers
  file that rule stays true for every device row, so each row was
  swallowed as a "timers" record. The awk array was also named `exp`,
  which collides with awk's builtin `exp()` function and is a syntax
  error in strict awks, so the whole program printed nothing. The
  expiries are now read in a `BEGIN` block with `getline` and the array
  is named `expiry`; the TIMER column still counts down when a timer is
  set. Covered by a regression test: a recorded device is listed with
  no timers file, with a timer set, and after a refresh.
- **A foreign filter at prio 999 is no longer replaced.** The catch-all
  upload filter is installed with `filter replace` at prio 999, which
  would silently destroy whatever filter already sat there. A new
  `ingress_global_prio_taken()` check makes `apply-global-up` refuse
  when the slot is taken and the module holds no owner record for this
  interface saying it is its own (a re-apply after a drift may still
  replace its own filter). Per-device slots (10-99) are allocated from
  the module's own records only and are not covered here.
- **IPv6: detected and warned about, not shaped.** Per-device and global
  limits match IPv4 only, so a client with a global IPv6 address bypassed
  its limit silently. `doctor.sh` now warns `ipv6-unshaped` and
  `qos_engine.sh status` prints the warning with the addresses
  (link-local `fe80::/10` and `::1` excluded — they cannot carry internet
  traffic), and the WebUI says IPv6 traffic is not shaped. No IPv6 filter
  is installed: the `tc` test double cannot cover a `protocol ipv6` /
  `match ip6 dst` filter, so one would ship untested and could break the
  IPv4 path it shares. Full IPv6 shaping stays open.

### Changed (efficiency — small, safe, no behaviour change except speed)

- `scgkeg_epoch_ymd()` uses `$SCGKEG_AWK` instead of a bare `awk`.
- `hotspot.sh` reads the upstream gateway and the default-route interface
  once per process instead of once per candidate/neighbour/client call.
- `qos_engine.sh` runs `hotspot.sh detect` once per process (cached in
  `run/iface.<pid>.cache`, removed on exit) instead of once per
  `iface_from_state()` call. No timings are claimed: the saving is one
  `ip route` / one detect per process instead of one per lookup.

- New coverage: the timers lock (released, refuses while held, `list`
  does not block, an inherited lock does not deadlock); the burst floor
  at 1/100/256 kbit/s; r2q/quantum arithmetic (quantum inside the
  1000..60000-byte no-warning band for 8..100000 kbit/s; at 1 kbit/s r2q is
  already at its floor of 1, so the computed quantum is 125 bytes and the
  explicit `quantum 1500` on every class is what keeps the kernel quiet)
  and `r2q 8333` / `quantum 1500` in the tc calls; the honest offload status,
  `restart-needed` quiet before and firing after a later IPA line, and
  the doctor warning; the hotspot start time being recorded; IPv6
  detection in the snapshot, status and doctor (quiet for link-local);
  `epoch_ymd` honouring `$SCGKEG_AWK`; at most 4 route lookups per
  detect; the iface cache being removed on exit.
- The old burst-floor expectation (3000) and the old `1Gbit` ceiling
  expectation in the tests were updated to the new values.
- CI (ShellCheck + all `tests/test_*.sh` + module zip build) runs on the
  pull request.

- **Offload restart:** that the kernel accepts the setting and that a
  hotspot restart makes the Measure verdict hold after an IPA line.
- **IPv6:** full per-device IPv6 shaping needs a `tc` mock that models
  `ip6` filters and a check that the phone's `tc` accepts
  `match ip6 dst`.
- **Soft-block burst on the real phone:** that a 1500-byte burst at
  1 kbit/s behaves as a ~1 kbit/s average on the device's policer.
- **HTB `quantum 1500`:** that the phone's `tc` (kernel 4.14) accepts
  an explicit quantum on every class, and that no quantum warning
  appears in dmesg for a devices-only tree.
- **Timers lock under the supervisor:** two writers racing on the real
  service loop (timer tick vs. a WebUI change in the same second).

## v1.3.2 — doctor that validates, smaller fixes from the v1.3.0 review

- **Doctor** now warns when a recorded limit sits on an address no connected
  client uses, shows today's ERROR lines from the log (a later success clears
  `qos.error`, the log keeps them), and checks that a recorded upload limit has
  an owner. A green doctor no longer means only "the counts match".
- **Analytics retention** no longer uses `date -d @EPOCH` (not portable to
  toybox). The cutoff day is computed by arithmetic (`scgkeg_epoch_ymd`).
- **Device list log spam**: "device database refreshed" was logged every cycle
  because `last_seen` always changed. It now logs only on a real change, which
  also stops a needless flash write comparison from looking like churn.
- `cleanup` also removes `timers.conf`, so a removed limit is never restored by
  a leftover timer.
- **Backup/repair** now include `device.bind`, `timers.conf`, `global.up.conf`
  and `qos.devices.up`.
- Docs: removed the obsolete `flowid :1` from the police filter syntax in
  ARCHITECTURE.md; README download name and test count no longer stale.

### Not changed (reviewed, see release notes)

Offload cannot be confirmed from software; the Measure verdict is the check.
Soft-block burst, HTB ceiling for per-device-only trees, IPv6 and a lock around
timers.sh need a real-device test before they are touched.

## v1.3.1 — limit follows the device across a new hotspot subnet

- **A limit set before v1.3.0 stayed on an address nobody used.** Android gave
  the hotspot a new subnet (10.69.228.x became 10.28.208.x), the limited device
  got a new address, and the old limit matched nothing, so the device ran at full
  speed. MAC binding could not rescue it because the old address was unknown to
  the client list. Now a lone unbound limit is adopted by the only connected
  client, bound to its MAC, and moved to its current address on the next cycle.
  With two or more clients it is not guessed.
- **Measure output labels** (`proof.sh`) were wrong on the device shell (empty
  name, limit shown as "ip|kbit") and the verdict could not read the limit. The
  separators are now quoted. Same fix in analytics.

## v1.3.0 — timers, soft-block, limits that follow the device

- **Timed limits** (`scripts/timers.sh`, WebUI "For" field). A global or
  per-device limit can carry a duration (`90s`, `15m`, `2h`, `1d`; a bare
  number is minutes; maximum 30 days). When it ends, the limit that was in force
  before comes back (`restore`, the default) or the device limit is removed
  (`remove`). Expiry is stored as an absolute time, so a restart or reboot never
  extends it, and a timer that ran out while the phone was off is expired at the
  first tick, before anything is re-applied. If the previous limit cannot be
  restored the timed limit is removed and the failure is logged. A manual change
  cancels the timer it would have overwritten.
- **Soft-block.** `timers.sh block IP [DURATION]` (WebUI "Soft-block")
  throttles a device to about 1 kbit/s. It stays connected. Remove the limit to
  unblock.
- **Device limits follow the MAC address.** Every limit is recorded against the
  device's MAC (`data/device.bind`). When the device gets another IPv4 address
  the supervisor moves the class and filter to it by itself, download and
  upload, and its timer moves too. If the old address is taken by another
  device the limit is taken off that address and kept for the owner. Limits made
  before this version are bound on the next cycle. A phone that changes its MAC
  (Android's rotating private address) cannot be followed: that looks like a
  new device.
- **Hardware offload guard** (`scripts/offload.sh`). The diagnostic of a Xiaomi
  2209116AG shows the Qualcomm WLAN IPA offload switched on for the access point
  (`wlan_ipa_uc_offload_enable_disable ... enable=1`). Traffic on that path can
  skip the kernel qdisc, so a limit counts nothing. While any limit exists the
  module sets Android's `tether_offload_disabled=1`, remembers the old value, and
  puts it back when the last limit is gone. `manage_offload=0` in
  `config/settings.conf` opts out. Not verified on a phone: whether this device
  honours the switch without a hotspot restart is unknown.
- **Traffic proof** (`scripts/proof.sh`, WebUI Admin, also in the diagnostic).
  It reads the byte counters of every SCGKEG class (`tc -s class`) and of the
  hotspot and upstream interfaces twice and says one of: no traffic, traffic
  bypasses the kernel (offload suspected), traffic not counted by any class,
  limit holding, or rate above the limit.
- The diagnostic now includes `tc -s class`, `tc -s filter`, offload status and a
  short proof.
- The device list has a `TIMER` column (remaining time, computed when read).

- **Changing the limit of a device that already had one failed.** The stored
  class id (`1:100`) was prefixed a second time (`1:1:100`), which tc rejects.
  The same class is now reused. Found by the new timer tests.

## v1.2.6 — per-device limits on their own, honest status, no interface input

- **A device limit without a global limit.** The first per-device limit builds
  the htb tree itself, with a 1 Gbit/s ceiling, so every device without a limit
  runs at full speed. The policy is recorded as `devices-only`, not as a global
  limit. Setting a global limit later keeps the device classes; clearing the
  global limit goes back to `devices-only` while device limits exist. Removing
  the last device limit, or "Clear all device limits", removes the tree and its
  ownership record. A foreign root qdisc is still refused.

- **Dashboard "Mode" and "Root qdisc" told different stories.** Mode was read
  from the saved policy, so it said `global-htb` while the root was `mq`. Mode
  now reflects the live kernel state (`not applied (root: mq)` when the saved
  policy is not what is running); the saved value is shown as `Saved mode`.
  "Global limit" shows `none (per-device limits only)` in devices-only mode.
- **No interface name is read from any setting.** The `iface=` override is gone
  from the code and the docs; an old `iface=` line is ignored. Every call
  detects the interface again, and the stored name is only a fallback for the
  few startup cycles where detection finds nothing.

- **Dependencies need nothing from the user.** A command that is neither on
  `PATH` nor at its usual system path falls back to KernelSU's own BusyBox
  applet through a small wrapper (`run/shim/`). The doctor lists every command
  the module calls and where it came from (`dep-*`). `iw` is optional:
  detection still works from the gateway subnet, the hostapd socket and
  neighbours. `tc` and `ip` are required and ship with Android; no binary is
  bundled, because none can be verified for this phone.

Not verified on a phone. 264 checks pass on a Linux host with mocks.

## v1.2.5 — the move to the hotspot interface actually lands

A v1.2.4 bundle showed the interface fix working (wlan2 selected, wlan0 listed
as upstream, 2 neighbours seen) but the limit never reached wlan2: the log said
"removed SCGKEG qdisc from previous interface wlan0" and then "global QoS
applied: iface=wlan0". wlan2 stayed on its `mq` root and wlan0 got the htb
back.

- **Shell variable clobbering in `qos_engine.sh`.** The functions shared global
  names such as `iface`, `kbps` and `rate`. `is_owned_root "$previous"` set
  `iface` to the previous interface, so the apply that followed ran on the old
  one. Every engine function now runs in its own subshell, so no helper can
  change a caller's variables. A test moves a limit from one interface to
  another and fails on v1.2.4 with the same symptoms.
- **Upload limit: `What is ":1"?`.** The ingress police filter was sent with
  `flowid :1`, which the device's `tc` rejects. The flowid is not needed on
  `clsact` and is gone. The `tc` mock now rejects an empty-major flowid.
- **Doctor "upstream: wlan2".** The doctor ran its own `ip route show default`
  and showed the AP as the upstream. It now asks `hotspot.sh status`, the same
  logic that selects the interface.

Not verified on a phone. 238 checks pass on a Linux host with mocks.

## v1.2.4 — the access point was mistaken for the upstream

Found in a v1.2.3 diagnostic bundle from the same Xiaomi 2209116AG. The module
shaped `wlan0` (the phone's own Wi-Fi station, 192.168.1.x) and not `wlan2`
(the access point, `iw` type AP), and the doctor still reported OK.

- **Upstream detection.** On this phone `ip route show default` ignores the
  selector and prints the whole main table, which has no default route. The
  first `dev` on the first line was `wlan2`, so the access point was excluded
  as "upstream" and the station won. Only a line that starts with `default`
  counts now, then `ip route get 1.1.1.1`, then the all-tables lookup. A test
  reproduces the bundle's output and fails on v1.2.3.
- **Self-migration.** Once the right interface is chosen, the next reconcile
  removes the SCGKEG qdisc from `wlan0` (it is recorded as owned) and applies
  the saved limit to `wlan2`. No manual step.
- **Router record.** The upstream router (192.168.1.1) is dropped from the
  device list if an older version stored it.

- **Station exclusion that does not depend on names.** An interface is dropped
  as the phone's own Wi-Fi when `iw` reports it as `managed`, `monitor` or
  `P2P-device`, or when the upstream gateway sits inside its subnet. An
  interface `iw` reports as `AP` or `P2P-GO` is a hotspot whatever its address.
  An idle AP with no clients is still chosen. `hotspot.sh explain` prints
  `excluded (station: iw type ...)`.
- **More tether types.** USB (`rndis*`, `usb*`), Bluetooth PAN (`bnep*`,
  `bt-pan*`), bridges (`br*`) and Ethernet gadgets are candidates when they
  have a private address. Names are only a last-resort hint.

Not verified on a phone. 230 checks pass on a Linux host with mocks.

## v1.2.3 — automatic detection, self-repair, one writer at a time

A second review of a v1.2.1 diagnostic bundle found that v1.2.2 fixed the
command path and the settings path but still chose the interface by name and
address order, trusted its own record over the live kernel state, and checked
`tc` output in a format `tc` does not print. Nothing in this release needs a
manual setting: the interface, the clients, the tool paths and the rates are
all worked out by the scripts. `iface=` in `settings.conf` still exists as an
optional override and is never required.

- **Interface chosen by evidence.** Each candidate is scored: kernel link type
  `AP` (`iw`), a hostapd control socket, and associated stations. The router is
  not counted as a station. The upstream link and every cellular link
  (`rmnet*`, `ccmni*`, `pdp*`, `wwan*`, `v4-rmnet*`, `clat*`, `dummy*`) are
  excluded first. `hotspot.sh explain` prints every candidate with its score.
- **Foreign roots are reported, never touched.** `qos_engine.sh status` lists
  roots such as an htb on `rmnet_data1` under `Foreign roots (not touched)`.
- **Self-repair.** Reconcile compares the live qdisc, classes and every device
  filter with the saved policy each cycle, restores what is missing and logs
  `qos repaired:` / `device policy restored:`. `status` shows the owner record
  next to `Live state: matches / differs`.
- **Filters verified the way `tc` prints them.** u32 matches are checked in hex
  and dotted form, by flowid, and `!!!Deficit` noise lines are dropped before
  parsing.
- **Rates compared as numbers**, not as the text `Kbit`. `Kbit`, `Mbit`, `Kbps`
  and `Kibit` all parse.
- **A real total cap.** A total class `1:1` carries the global rate, the default
  class `1:10` and every device class are its children, so two devices at
  200 kbit under a 256 kbit cap cannot add up to 400.
- **HTB `r2q` set from the rate**, which removes the kernel
  `quantum of class ... is big` warning.
- **Cross-process lock.** The supervisor, the WebUI bridge and hand-run commands
  take one directory lock with stale-PID recovery and a timeout.
- **Client list.** The upstream gateway, the interface's own addresses and
  non-private addresses are no longer listed as clients.
- **Startup race.** One empty discovery cycle keeps the last choice for
  `SCGKEG_AP_GRACE_CYCLES` (3) cycles before anything is cleared, and the
  warning is logged once.
- **Diagnostic bundle** carries one run ID in its filename, header and log line, prints the settings path it read, adds `hotspot
  explain` and `iw dev`.
- **Doctor** compares recorded device policies with the live filters.
- **Analytics** row counts ignore a missing trailing newline.
- **Device manager** matches identifiers as fixed strings, not regexes.
- **WebUI** builds its table placeholders with DOM nodes and `textContent`;
  no `innerHTML` is left.
- **CI** ShellCheck no longer ends in `|| true` and also covers `tests/*.sh`.

The `tc` mock now prints hex u32 matches, the `parent` field, `-p` pretty mode
and optional `!!!Deficit` noise, and an `iw` mock was added. 220 checks pass.
They run on a Linux host with mocks; nothing here is verified on a phone.

## v1.2.2 — first-run fixes from a real device

Everything here comes from one diagnostic bundle exported on a rooted Xiaomi
2209116AG (Android 17, KernelSU). On that phone the module reported success
while nothing was being shaped, so this release is about the gap between
"the command ran" and "the limit is real".

- **`ip is missing or not executable: ip`.** Command lookup returned a bare
  BusyBox applet name (`ip`), and the availability check tested it with
  `-x`, which only accepts a path. Every egress apply and reconcile therefore
  died before touching `tc`. Lookup now resolves an absolute path and the
  check accepts both a path and a name that resolves on `PATH`
  (`scgkeg_cmd_usable`). The same check is used by `doctor.sh`.
- **The phone's own Wi-Fi was the hotspot.** Android keeps no default route in
  the main table, so "the interface without the default route" matched the
  station (`wlan0`, 192.168.1.8) and the module shaped the phone's upstream
  connection instead of the access point (`wlan2`, 10.249.89.166). Detection
  now asks the kernel: `ip route get 1.1.1.1`, then `ip route show table all`,
  then the old heuristic. An `iface=` line in `config/settings.conf` still
  pins the interface and wins over detection.
- **`Exclusivity flag on, cannot modify`.** Wi-Fi interfaces carry an `mq`
  root qdisc, which the kernel refuses to modify in place, so both the htb and
  the tbf root failed to install. The engine now clears an `mq`/`mqprio` root
  first, retries, and verifies the installed root really is what it asked for.
- **Upload limits failed next to netd's `clsact`.** Android's `clsact` qdisc
  already holds handle `ffff:`, so adding an `ingress` qdisc was refused. The
  engine now reuses the existing hook when `clsact` is there, adds the police
  filter to it, and never deletes it (only its own filters).
- **Empty analytics rows.** A counter read that returned nothing produced
  `1796305799|wlan0||4269474|1561357`; the row survived pruning because the
  check counted fields instead of validating them. Samples now require both
  counters to be numeric, and pruning keeps only well-formed rows.
- **Diagnostic bundle skipped the saved settings.** It looked for
  `data/settings.conf`; the file is `config/settings.conf`. It now reads the
  config directory and also dumps `ip route get 1.1.1.1` and
  `ip route show table all`.
- **`data/qos.error` was world-readable (`0666`).** The engine now runs with
  `umask 077`, so `tc` stderr and the state files it writes stay root-only.
- **Log noise.** `hotspot reconciled: ...` was written every 30 s cycle (twice
  per cycle, because the device refresh reconciled again), which buried real
  events. The summary is now written only when the interface or the client
  count changes, and the device database line only when the records change.

184 assertions, up from 163. New coverage: a bare command name still counts as
available, `mq` and `clsact` as they appear on Android, the station-vs-AP
selection when the main table has no default route, a broken counter not
poisoning analytics, and settings read from the config directory.

## v1.2.1 — diagnostic bundle export and WebUI refresh

- **One-tap diagnostic export.** `scripts/diag_export.sh` collects everything
  needed to diagnose a problem into a single plain-text file and prints its
  path:
  - device, Android build, kernel release, root manager and module version;
  - the module's state tree, config files and saved settings;
  - interfaces, hotspot status and routes;
  - `tc qdisc` / `tc class` / `tc filter` state for every interface, egress and
    ingress, plus `tc -s` counters;
  - engine `capabilities` and `status`, and the client list;
  - full `doctor.sh` output;
  - analytics status and the module log;
  - `logcat` and `dmesg` lines filtered to tc, qdisc, wlan and hotspot.
- The file is written to `/sdcard/Download/scgkeg-diag-<timestamp>.txt`. If
  that directory is not writable it falls back to the module state directory,
  then `/data/local/tmp`.
- **KernelSU Action button** now exports the bundle instead of printing a
  short doctor summary (doctor output is inside the bundle).
- **WebUI**: Administration → *Export diagnostic bundle*, which writes the same
  file and shows its path.

- **WebUI Refresh button.** A Refresh control in the header re-reads the
  current view on demand, and every refresh (boot, tab change, button, or a
  change you just applied) stamps a "Updated HH:MM:SS" line next to it, so the
  page always says how old what you are looking at is.

- The bundle contains the **IP and MAC addresses of hotspot clients**, interface
  names and kernel state. That is deliberate: it is meant to be sent for
  diagnosis. Review it before sharing it with anyone you do not trust.
- Secrets are never written: the WebUI token file and any file whose name looks
  like a token, password or key is skipped and named as skipped in the bundle.
- Every section is capped (400 lines by default, `SCGKEG_DIAG_LINES`) so the
  file stays small enough to send.
- `diag_export.sh` never changes tc state: it only reads.

## v1.2.0 — upload limits and the review fixes

There was no v1.1.1: v1.1.0 was the last published version and this release
takes the next number.

- **Upload limits.** Download shaping is egress on the hotspot interface; a
  connected device's upload arrives on that interface's ingress, where the
  kernel cannot queue and schedule. v1.2.0 polices it instead, so a device can
  now be capped in both directions:
  - `qos_engine.sh apply-global-up RATE [IFACE]` and `clear-global-up` for the
    catch-all limit (police prio 999, so per-device filters are evaluated
    first).
  - `qos_engine.sh apply-device-up IP RATE [IFACE]` and `remove-device-up IP`
    for one device, matched on source IPv4 (police slots 10-99, allocated per
    device).
  - `status` reports the ingress qdisc and the installed police filters, and
    `reconcile` restores an upload policy after a reboot the same way it
    restores a download policy.
  - The WebUI gets an upload row next to the download row.
  - Policing drops excess packets instead of queuing them; that is the honest
    behaviour for inbound traffic, and it is documented as such.
- **In-module updates.** `module.prop` now carries `updateJson`, `update.json`
  is generated by `build.sh --zip-url URL` from `module.prop` (version,
  versionCode and download URL in one place), and the packaged `module.prop`
  ships the real URL.
- `doctor.sh` reports `tc-ingress` separately from `tc-htb`, so a device that
  can shape but not police says so.

- **Module root no longer depends on the working directory.** `common.sh` used
  `${PWD}` when a caller did not set `SCGKEG_ROOT`; a service started by the
  kernel can run with `PWD=/`, which would have resolved every path wrongly. It
  now derives the root from the calling script's own path and confirms it
  against `module.prop`, with `/data/adb/modules/<id>` as a last resort.
- **Uninstall no longer deletes the state that a failed cleanup needs.**
  `uninstall.sh` removed `/data/adb/ksu/scgkeg` even when the QoS cleanup had
  failed, which threw away the only record of what still needed removing. It
  now keeps the folder, writes `run/cleanup.pending`, and logs what to do next.
- **WebUI builds DOM instead of interpolating HTML.** The last remaining
  `innerHTML` assignments that carried data (an error message and the service
  status dot) are now built with `createElement`/`textContent`.

- 121 assertions, all passing: rate parsing, hotspot detection, the QoS
  hierarchy, ingress policing, analytics aggregation, storage, portability and
  the update manifest.
- New `tests/test_lint.sh`: every shell file must parse with `dash`, no
  here-strings, no GNU-only `date -d`, no interpolated `innerHTML`, the Android
  shebang on every shipped script, and the engine must work when started from
  an unrelated working directory.
- New `tests/test_update_json.sh`: builds a copy of the repo and checks that
  `update.json` and the packaged `module.prop` agree with `module.prop`.
- The `tc` test double now models the ingress qdisc and police filters.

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

- Per-device shaping needs iproute2 `tc`; BusyBox `tc` cannot do htb/u32.
- Per-device limits match IPv4 destinations only.
- Analytics are interface totals, not per-device byte counts.
- Nothing here has run on a real rooted device yet: the tc sequences are
  validated against a mock, not a kernel.
