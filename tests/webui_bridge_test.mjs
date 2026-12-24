// Node harness for the WebUI bridge normalisation (C-C9).
// Run by tests/test_webui_bridge.sh; never runs on the device.
// Usage: node webui_bridge_test.mjs <project-root>
//
// api.js is an ES module by content but a .js file in a tree without
// "type": "module", so it is copied to a .mjs file before importing.
// Each fixture installs a fake globalThis.ksu that emulates one manager's
// exec() return shape; a tiny shell emulator answers exactly the command
// shapes the WebUI issues.
import { copyFileSync, cpSync, mkdtempSync, rmSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

const projectRoot = process.argv[2];
if (!projectRoot) {
  console.error("usage: node webui_bridge_test.mjs <project-root>");
  process.exit(2);
}

const work = mkdtempSync(join(tmpdir(), "scgkeg-webui-bridge-"));
const apiPath = join(work, "api-under-test.mjs");
copyFileSync(join(projectRoot, "webroot/js/api.js"), apiPath);
const apiModule = await import(pathToFileURL(apiPath).href);
const api = apiModule.default;
const { assertRate, normalizeExecResult, probeBridge, resetBridgeState, resolveStateRoot,
  startDetached, execRaw, run, runStatus, syncExec, setTranslator } = apiModule;

let passed = 0;
let failed = 0;
function check(condition, label, extra = "") {
  if (condition) { passed++; console.log(`PASS: ${label}`); }
  else { failed++; console.log(`FAIL: ${label}${extra ? ` (${extra})` : ""}`); }
}
function eq(actual, expected, label) {
  check(actual === expected, label, `expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)}`);
}
function contains(haystack, needle, label) {
  check(String(haystack).includes(needle), label, `expected to contain ${JSON.stringify(needle)}, got ${JSON.stringify(haystack)}`);
}

// Minimal shell emulator for the commands api.js issues. It understands
// exactly those command shapes — nothing more. `seen` records every raw
// command string handed to exec(), for assertions about what the WebUI
// asked for (e.g. which log path it tailed).
function makeShell({ files = new Set(), dirs = new Set(), caps = "tc_available=1\ntc_htb=1\n" } = {}) {
  const seen = [];
  function runCmd(rawCmd) {
    seen.push(rawCmd);
    const cmd = rawCmd.replace(/'/g, "");
    let m = cmd.match(/^setsid \/system\/bin\/sh .* & echo (\S+)\s*$/);
    if (m) return { stdout: `${m[1]}\n`, code: 0 };
    m = cmd.match(/^\{ (.*) ; \} 2>&1; echo "__SCGKEG_EXIT__\$\?"\s*$/);
    if (m) {
      const inner = runCmd(m[1]);
      return { stdout: `${inner.stdout}__SCGKEG_EXIT__${inner.code}\n`, code: inner.code };
    }
    if (cmd === "(echo scgkeg; exit 3)") return { stdout: "scgkeg\n", code: 3 };
    if (cmd === "echo scgkeg") return { stdout: "scgkeg\n", code: 0 };
    if (cmd.startsWith("test ")) {
      const out = [];
      for (const part of cmd.split("; ")) {
        const tm = part.match(/^test -(f|d) (\S+) && echo (\S+)$/);
        if (!tm) return { stdout: "", code: 1 };
        if ((tm[1] === "f" ? files : dirs).has(tm[2])) out.push(tm[3]);
      }
      return { stdout: out.length ? `${out.join("\n")}\n` : "", code: out.length ? 0 : 1 };
    }
    m = cmd.match(/^tail -n (\d+) (\S+) 2>\/dev\/null \|\| true$/);
    if (m) return { stdout: files.has(m[2]) ? "log line 1\nlog line 2\n" : "", code: 0 };
    m = cmd.match(/^\/system\/bin\/sh (\S+)\/scripts\/(\S+?)(?: |$)(.*)$/);
    if (m) {
      if (m[2] === "qos_engine.sh" && /capabilities/.test(cmd)) return { stdout: caps, code: 0 };
      // Two commands whose answer is the exit code, with nothing printed:
      // offload restart-needed (0 = restart needed) and quotas usage for a
      // MAC with no quota (1 = no quota).
      if (m[2] === "offload.sh" && /restart-needed/.test(cmd)) return { stdout: "", code: 0 };
      if (m[2] === "quotas.sh" && /usage/.test(cmd)) return { stdout: "", code: 1 };
      if (m[2] === "doctor.sh") return { stdout: "doctor: ok\n", code: 0 };
      return { stdout: "ok\n", code: 0 };
    }
    return { stdout: "", code: 127 };
  }
  return { seen, runCmd };
}

// KernelSU: sync exec returns a bare stdout string; callback exec calls
// back as (errno, stdout, stderr).
function kernelSUBridge(shell) {
  return {
    exec(cmd, _options, cbName) {
      if (cbName !== undefined) {
        const r = shell.runCmd(cmd);
        const cb = globalThis[cbName];
        if (typeof cb === "function") cb(r.code, r.stdout, "");
        return undefined;
      }
      return shell.runCmd(cmd).stdout;
    }
  };
}

// APatch/MMRL: sync exec returns {out, err, code}; this build never
// answers the callback form, so the probe must fall back to sync.
function apatchBridge(shell) {
  return {
    exec(cmd, _options, cbName) {
      if (cbName !== undefined) return undefined;
      const r = shell.runCmd(cmd);
      return { out: r.stdout, err: "", code: r.code };
    }
  };
}

// Older ReSukiSU / APatch: sync exec returns a bare stdout string and
// there is no callback form at all.
function bareStringBridge(shell) {
  return {
    exec(cmd, _options, cbName) {
      if (cbName !== undefined) return undefined;
      return shell.runCmd(cmd).stdout;
    }
  };
}

// Wrong-order bridge: the callback fires as (stdout, errno, stderr)
// instead of (errno, stdout, stderr). With a working sync form the probe
// must pick sync; with a truncating sync form it must fail loudly.
function wrongOrderBridge(shell, { truncateSync = false } = {}) {
  return {
    exec(cmd, _options, cbName) {
      if (cbName !== undefined) {
        const r = shell.runCmd(cmd);
        const cb = globalThis[cbName];
        if (typeof cb === "function") cb(r.stdout, r.code, "");
        return undefined;
      }
      const r = shell.runCmd(cmd);
      if (truncateSync) return r.stdout.replace(/__SCGKEG_EXIT__\d+\s*$/, "");
      return r.stdout;
    }
  };
}

// Answers the probe, then never answers another callback call: the
// timeout path. (The sync form still works, but the probe caches the
// callback form, so later calls go through the callback and time out.)
function flakyBridge(shell) {
  let calls = 0;
  return {
    exec(cmd, _options, cbName) {
      if (cbName !== undefined) {
        calls++;
        if (cmd === "(echo scgkeg; exit 3)" && calls === 1) {
          const cb = globalThis[cbName];
          if (typeof cb === "function") cb(3, "scgkeg\n", "");
        }
        return undefined;
      }
      return shell.runCmd(cmd).stdout;
    }
  };
}

const KSU_FILES = new Set(["/data/adb/modules/scgkeg/module.prop", "/data/adb/ksu/scgkeg/log/service.log"]);
const KSU_DIRS = new Set(["/data/adb/ksu"]);
const APATCH_FILES = new Set(["/data/adb/modules/scgkeg/module.prop", "/data/adb/ap/scgkeg/log/service.log"]);
const APATCH_DIRS = new Set(["/data/adb/ap"]);

try {
  // --- 1. normalizeExecResult: one shape per manager -------------------
  let r = normalizeExecResult({ errno: 0, stdout: "ok\n", stderr: "" });
  eq(r.stdout, "ok\n", "normalize: KernelSU object passes through (stdout)");
  eq(r.errno, 0, "normalize: KernelSU object passes through (errno)");
  r = normalizeExecResult({ out: "ok\n", err: "warn\n", code: 3 });
  eq(r.stdout, "ok\n", "normalize: APatch/MMRL object maps out -> stdout");
  eq(r.stderr, "warn\n", "normalize: APatch/MMRL object maps err -> stderr");
  eq(r.errno, 3, "normalize: APatch/MMRL object maps code -> errno");
  r = normalizeExecResult({ out: "ok\n", err: "", code: "0" });
  eq(r.errno, 0, "normalize: string code coerces to a number");
  r = normalizeExecResult("scgkeg\n");
  eq(r.stdout, "scgkeg\n", "normalize: bare string becomes stdout");
  eq(r.errno, 0, "normalize: bare string carries errno 0");
  r = normalizeExecResult(42);
  eq(r.stdout, "42", "normalize: a number result becomes stdout text");
  r = normalizeExecResult(null);
  eq(r.errno, 1, "normalize: null is an error, not a silent success");
  contains(r.stderr, "no result", "normalize: null explains itself");
  r = normalizeExecResult({});
  eq(r.errno, 1, "normalize: an object with neither stdout nor out is an error");
  r = normalizeExecResult({ stdout: "x\n" });
  eq(r.errno, 0, "normalize: KernelSU object without errno defaults to 0");
  eq(r.stderr, "", "normalize: KernelSU object without stderr defaults to empty");
  r = normalizeExecResult({ errno: 1, stdout: "", stderr: "", timedOut: true });
  eq(r.timedOut, true, "normalize: the timedOut flag survives normalisation");

  // --- 2. KernelSU end to end ------------------------------------------
  resetBridgeState();
  const ksuShell = makeShell({ files: KSU_FILES, dirs: KSU_DIRS });
  globalThis.ksu = kernelSUBridge(ksuShell);
  let info = await probeBridge();
  eq(info.ok, true, "KernelSU probe: bridge verified");
  eq(info.callForm, "callback", "KernelSU probe: callback form selected");
  eq(info.returnShape, "kernelsu-object", "KernelSU probe: return shape is the KernelSU object");
  check(await probeBridge() === info, "KernelSU probe: result is cached for the session");
  info = await api.bridgeInfo();
  eq(info.manager, "KernelSU", "KernelSU probe: manager reported as KernelSU");
  eq(await resolveStateRoot(), "/data/adb/ksu/scgkeg", "KernelSU: state root is the KSU default");
  const caps = await api.capabilities();
  eq(caps.tc_available, "1", "KernelSU: Apply flow works end to end (capabilities parsed)");
  const logs = await api.logs();
  contains(logs, "log line 1", "KernelSU: log tail returns the service log");
  check(ksuShell.seen.some(c => c.includes("/data/adb/ksu/scgkeg/log/service.log")),
    "KernelSU: log tail reads the resolved state root");
  const job = await startDetached("doctor.sh", []);
  check(job.id.startsWith("w"), "startDetached: returns a job id", job.id);
  eq(job.log, "/data/adb/ksu/scgkeg/log/webui-" + job.id + ".log", "startDetached: log path is under the state root");
  const detachedCmd = ksuShell.seen.find(c => c.startsWith("setsid "));
  check(detachedCmd !== undefined, "startDetached: the start goes through setsid");
  contains(detachedCmd, "2>&1", "startDetached: stderr goes to the log file");
  contains(detachedCmd, "< /dev/null", "startDetached: stdin is closed");
  contains(detachedCmd, " & echo ", "startDetached: the command backgrounds and echoes its id");

  // --- 3. APatch/MMRL object shape --------------------------------------
  resetBridgeState();
  const apShell = makeShell({ files: APATCH_FILES, dirs: APATCH_DIRS });
  globalThis.ksu = apatchBridge(apShell);
  info = await probeBridge();
  eq(info.ok, true, "APatch probe: bridge verified");
  eq(info.callForm, "sync", "APatch probe: falls back to sync when the callback never answers");
  eq(info.returnShape, "apatch-object", "APatch probe: return shape is the {out,err,code} object");
  info = await api.bridgeInfo();
  eq(info.manager, "APatch", "APatch probe: manager reported as APatch");
  eq(await resolveStateRoot(), "/data/adb/ap/scgkeg", "APatch: state root follows the manager, not the KSU default");
  const apCaps = await api.capabilities();
  eq(apCaps.tc_available, "1", "APatch: Apply flow works end to end through the object shape");
  await api.logs();
  check(apShell.seen.some(c => c.includes("/data/adb/ap/scgkeg/log/service.log")),
    "APatch: log tail reads the APatch state root");
  check(!apShell.seen.some(c => c.includes("/data/adb/ksu/scgkeg/log/service.log")),
    "APatch: log tail never touches the hardcoded KSU path");

  // --- 4. Bare-string bridge (older ReSukiSU / APatch) ------------------
  resetBridgeState();
  const bareShell = makeShell({ files: new Set(["/data/adb/modules/scgkeg/module.prop"]) });
  globalThis.ksu = bareStringBridge(bareShell);
  info = await probeBridge();
  eq(info.ok, true, "bare-string probe: bridge verified");
  eq(info.callForm, "sync", "bare-string probe: sync form selected");
  eq(info.returnShape, "string", "bare-string probe: return shape is a plain string");
  info = await api.bridgeInfo();
  contains(info.manager, "ReSukiSU", "bare-string probe: manager inferred from the bridge shape");
  eq(await resolveStateRoot(), "/data/adb/ksu/scgkeg", "bare-string: state root falls back to the KSU default when no log exists");
  const bareCaps = await api.capabilities();
  eq(bareCaps.tc_available, "1", "bare-string: Apply flow works end to end through the bare string");

  // --- 5. Wrong-order callback + working sync ---------------------------
  resetBridgeState();
  globalThis.ksu = wrongOrderBridge(makeShell({ files: KSU_FILES, dirs: KSU_DIRS }));
  info = await probeBridge();
  eq(info.ok, true, "wrong-order callback + working sync: bridge still verified");
  eq(info.callForm, "sync", "wrong-order callback: the untrusted callback form is NOT selected");

  // --- 6. Wrong-order callback + truncated sync: fail loudly ------------
  resetBridgeState();
  globalThis.ksu = wrongOrderBridge(makeShell({ files: KSU_FILES, dirs: KSU_DIRS }), { truncateSync: true });
  info = await probeBridge();
  eq(info.ok, false, "wrong-order + truncated sync: bridge is refused");
  contains(info.detail, "Unknown WebUI bridge", "wrong-order + truncated sync: the refusal names the bridge");
  let threw = null;
  try { await execRaw("echo hi"); } catch (e) { threw = e; }
  check(threw !== null && /Unknown WebUI bridge/.test(threw.message),
    "wrong-order + truncated sync: execRaw throws instead of misreporting");
  const truncated = syncExec("(echo scgkeg; exit 3)");
  eq(truncated.errno, 1, "truncated sync output: errno is 1, never a default 0");
  eq(truncated.unknownBridge, true, "truncated sync output: flagged as an unknown bridge");

  // --- 7. Timeout: "still running", not "failed" ------------------------
  // Warm the caches with a working bridge, then swap in the flaky one
  // without resetting: the probe and module dir stay cached, so the next
  // call goes through the callback form and times out.
  resetBridgeState();
  globalThis.ksu = kernelSUBridge(makeShell({ files: KSU_FILES, dirs: KSU_DIRS }));
  await api.capabilities();
  globalThis.ksu = flakyBridge(makeShell({ files: KSU_FILES, dirs: KSU_DIRS }));
  const timedOut = await execRaw("echo hi", 50);
  eq(timedOut.timedOut, true, "timeout: execRaw reports timedOut");
  threw = null;
  try { await run("qos_engine.sh", ["capabilities"], 50); } catch (e) { threw = e; }
  check(threw !== null && threw.timedOut === true, "timeout: run() throws a timedOut error");
  contains(threw ? threw.message : "", "still running", "timeout: the error says still running, not failed");

  // --- 8. No bridge at all ------------------------------------------------
  resetBridgeState();
  delete globalThis.ksu;
  info = await probeBridge();
  eq(info.ok, false, "no bridge: probe reports not-ok");
  eq(info.manager, "none", "no bridge: manager is none");
  threw = null;
  try { await execRaw("echo hi"); } catch (e) { threw = e; }
  check(threw !== null && /window\.ksu is missing/.test(threw.message),
    "no bridge: execRaw throws a clear message");
} finally {
  rmSync(work, { recursive: true, force: true });
}

// --- 9. WebUI v2 helpers and module structure ---------------------------
// v2 splits the page into modules: pure helpers in webroot/js/core/format.js,
// one module per screen under webroot/js/pages/, and ui.js as the shell that
// routes to them. The helpers are imported directly; the structure the shell
// relies on is read from the module sources.
{
  const fmtWork = mkdtempSync(join(tmpdir(), "scgkeg-format-"));
  try {
    cpSync(join(projectRoot, "webroot/js"), join(fmtWork, "js"), { recursive: true });
    writeFileSync(join(fmtWork, "package.json"), JSON.stringify({ type: "module" }));
    // No document is defined in this block, so ui.js does not run its
    // bootstrap; its module-level exports stay available.
    const uiModule = await import(pathToFileURL(join(fmtWork, "js/ui.js")).href);
    const fmt = await import(pathToFileURL(join(fmtWork, "js/core/format.js")).href);
    const { serviceHealthState } = fmt;

    // The v2 helpers the cards depend on. A value that was not measured is
    // "unknown"; a reading carries its age; the kernel-state line is parsed
    // into two directions rather than shown as prose.
    eq(fmt.orUnknown(""), "unknown", "orUnknown: empty becomes unknown");
    eq(fmt.orUnknown("  "), "unknown", "orUnknown: blank becomes unknown");
    eq(fmt.orUnknown("in-place"), "in-place", "orUnknown: a measured value passes through");
    eq(fmt.orUnknown(0), "0", "orUnknown: a printed zero stays a measurement");
    eq(fmt.orUnknown(null), "unknown", "orUnknown: null becomes unknown");
    eq(fmt.orUnknown(undefined), "unknown", "orUnknown: undefined becomes unknown");
    eq(fmt.ageText(0), "not read yet", "ageText: no reading says so");
    eq(fmt.ageText(Date.now()), "read just now", "ageText: a fresh reading says so");
    contains(fmt.ageText(Date.now() - 10 * 60 * 1000), "m ago", "ageText: an old reading carries its age");
    const kernelParsed = fmt.parseKernelState("kept upload=in-place download=not-in-place");
    eq(kernelParsed.verdict, "kept", "parseKernelState: verdict parsed");
    eq(kernelParsed.upload, "in-place", "parseKernelState: upload direction parsed");
    eq(kernelParsed.download, "not-in-place", "parseKernelState: download direction parsed");
    eq(fmt.parseKernelState("").upload, "unknown", "parseKernelState: empty is unknown, not blank");
    eq(fmt.bytesCell(""), "unknown", "bytesCell: a missing byte count is unknown, not 0 B");
    eq(fmt.bytesCell("-"), "unknown", "bytesCell: a dash is not a byte count");
    eq(fmt.bytesCell(undefined), "unknown", "bytesCell: an absent field is unknown");
    contains(fmt.bytesCell("1048576"), "MiB", "bytesCell: a printed byte count is formatted");
    eq(fmt.bytesCell("0"), "0 B", "bytesCell: a real zero is still shown as a zero");
    eq(fmt.usageSubsetNote(10, 30), "showing usage for the first 10 of 30 quotas", "usageSubsetNote: a subset says so");
    eq(fmt.usageSubsetNote(3, 3), "", "usageSubsetNote: a complete read says nothing extra");
    eq(fmt.usageSubsetNote(30, 30), "", "usageSubsetNote: exactly one page is not a subset");
    check(typeof serviceHealthState === "function", "core/format.js exports serviceHealthState");
    eq(uiModule.serviceHealthState, serviceHealthState, "ui.js re-exports serviceHealthState");
    check(typeof uiModule.tabForSection === "function", "ui.js exposes the section-to-tab mapping");
    eq(uiModule.tabForSection("device"), "devices", "the device page keeps the Devices tab marked");
    eq(uiModule.tabForSection("devices"), "devices", "the devices tab maps to itself");
    eq(uiModule.tabForSection("raw"), "raw", "every other section maps to its own tab");

    const pageHtml = readFileSync(join(projectRoot, "webroot/index.html"), "utf8");
    const cssSource = readFileSync(join(projectRoot, "webroot/css/style.css"), "utf8");
    const uiSource = readFileSync(join(projectRoot, "webroot/js/ui.js"), "utf8");
    const apiSource = readFileSync(join(projectRoot, "webroot/js/api.js"), "utf8");
    const jobSource = readFileSync(join(projectRoot, "scripts/webui_job.sh"), "utf8");
    const readSource = rel => readFileSync(join(projectRoot, "webroot/js", rel), "utf8");
    const formatSource = readSource("core/format.js");
    const deviceSource = readSource("pages/device.js");
    const devicesSource = readSource("pages/devices.js");
    const quotasSource = readSource("pages/quotas.js");
    const portalSource = readSource("pages/portal.js");
    const diagSource = readSource("pages/diagnostics.js");
    const bandwidthSource = readSource("pages/bandwidth.js");
    const timersSource = readSource("pages/timers.js");
    const displaySource = readSource("pages/display.js");
    const allPages = [deviceSource, devicesSource, quotasSource, portalSource, diagSource, bandwidthSource, timersSource, displaySource].join("\n");

    // --- shell markup and stylesheet --------------------------------------
    for (const id of ["connChip", "jobbar", "main", "lastUpdated", "moreBtn", "moreSheet", "notice"]) {
      contains(pageHtml, 'id="' + id + '"', "index.html carries the " + id + " element");
    }
    check(!pageHtml.includes('id="bridgeInfo"'), "the old bridgeInfo element is gone from index.html");
    for (const nav of ["overview", "devices", "portal", "traffic"]) {
      contains(pageHtml, 'data-nav="' + nav + '"', "the tab bar has the " + nav + " tab");
    }
    contains(pageHtml, 'id="moreGrid"', "the More sheet lists the secondary pages");
    contains(pageHtml, 'data-i18n="common.loading"', "index.html routes its text through keys");
    check(/\.tabbar\s*\{[^}]*grid-template-columns:\s*repeat\(5,\s*minmax\(0,\s*1fr\)\)/.test(cssSource),
      "the phone tab bar is a fixed five-column grid");
    check(/@media \(min-width: 720px\)/.test(cssSource), "style.css widens the layout for tablets and desktops");

    // --- one module per screen --------------------------------------------
    const pagesDir = join(projectRoot, "webroot/js/pages");
    const pageFiles = readdirSync(pagesDir).filter(name => name.endsWith(".js"));
    eq(pageFiles.length, 11, "there are eleven page modules");
    for (const id of ["overview", "devices", "device", "portal", "quotas", "traffic", "bandwidth", "timers", "settings", "display", "diagnostics"]) {
      check(pageFiles.includes(id + ".js"), "pages/" + id + ".js exists");
    }
    check(!/\$\(\s*"failOpenButton"\s*\)\??\.addEventListener\(\s*"click",\s*async/.test(allPages),
      "the fail-open button does not dispatch the job itself");

    // --- the devices list and the device page share one record ------------
    contains(devicesSource, "normalizeDevice", "the devices page builds the shared record");
    contains(devicesSource, "devicePolicyText(record)", "the device row renders the shared record");
    contains(deviceSource, "normalizeDevice", "the device page builds the shared record");
    contains(deviceSource, "devicePolicyText(record)", "the device page renders the shared record through the same helpers");
    contains(deviceSource, "updateLive", "the device page refreshes the live half of its data");
    contains(deviceSource, 't("common.dash")', "the upload limit slot shows a dash rather than a sentence");
    contains(deviceSource, 't("device.uploadNote")', "the device page explains the upload limit in a note under the card");
    check(!/device\.fields\.uploadLimit", record\.policy/.test(deviceSource),
      "the device page never fills the upload limit with the download policy");
    contains(deviceSource, "api.quotaActiveRate(record.mac)", "the device page reads the quota rate in force");
    contains(deviceSource, 'runJob(t("job.settingQuota"), "quotas.sh"', "quota set goes out as a job, not a read");
    contains(deviceSource, 'runJob(t("job.grantingQuota"), "quotas.sh"', "quota grant goes out as a job");
    contains(deviceSource, 'runJob(t("job.clearingQuota"), "quotas.sh"', "quota clear goes out as a job");
    contains(deviceSource, 'runJob(t("job.cancellingTimer"), "timers.sh", ["cancel", record.ip])',
      "the device page can cancel that device's timer");
    contains(bandwidthSource, 'runJob(t("job.cancellingGlobalTimer"), "timers.sh", ["cancel", "global"])',
      "the bandwidth page can cancel the global timer");
    contains(timersSource, 'runJob(t("job.cancellingTimer"), "timers.sh", ["cancel", key])',
      "the timers page can cancel any timer");

    // --- quotas -----------------------------------------------------------
    contains(quotasSource, 'enumLabel("quotas.period"', "the quotas table sends the period column through the word lookup");
    contains(quotasSource, 'enumLabel("quotas.action"', "the quotas table sends the action column through the word lookup");
    contains(quotasSource, "quotas.col.down", "the quota table headers name the allowance columns, not usage");
    check(!pageHtml.includes("<th>Down used</th>"), "the quota table does not label the allowance as usage");
    contains(quotasSource, "usageSubsetNote", "the quotas page says when usage is only a subset");

    // --- portal -----------------------------------------------------------
    contains(portalSource, 'api.setSetting("portal"', "the portal switch writes the portal setting");
    contains(portalSource, "portal.switchOn", "the portal switch label comes from the dictionary");

    // --- diagnostics ------------------------------------------------------
    for (const id of ["read.hotspotExplain", "read.hotspotStatus", "read.deviceStatus", "read.counters", "read.datapathProbe"]) {
      contains(diagSource, '"' + id + '"', "diagnostics wires the " + id + " read");
    }
    contains(diagSource, 'runJob(t("job.failingOpen"), "qos_engine.sh", ["fail-open"])',
      "fail-open is dispatched from the confirm handler");
    contains(diagSource, "failOpenDialog.hidden = false", "the button opens the dialog");
    contains(diagSource, 'querySelector(".btn.ghost")', "cancel is found to take focus in the fail-open dialog");
    for (const verb of ["cleanup", "emergency-cleanup", "rollback-sweep", "prune", "init", "repair", "migrate"]) {
      contains(diagSource, '"' + verb + '"', "the maintenance list carries " + verb);
    }
    contains(diagSource, "navigator.clipboard.writeText", "the maintenance command can be copied");
    check(!/runJob\([^)]*"(cleanup|emergency-cleanup|rollback-sweep|prune|init|repair|migrate)"/.test(diagSource),
      "no maintenance verb is ever dispatched from the page");
    check(!/api\.(runStatus|job)\([^)]*"(cleanup|emergency-cleanup|rollback-sweep|prune|repair|migrate)"/.test(diagSource),
      "no maintenance verb is run as a read either");
    check(!/runJob\([^)]*datapath_probe/.test(diagSource), "the probe report is a read, never dispatched as a job");

    // --- api.js surface ---------------------------------------------------
    for (const method of ["hotspotExplain", "hotspotStatus", "deviceManagerStatus",
      "datapathProbeReport", "quotaStatus", "quotaActiveRate", "quotaBaseRate", "analyticsDeviceWeekly"]) {
      contains(apiSource, "async " + method + "(", "api.js exposes the " + method + " read");
    }
    contains(apiSource, '"datapath_probe.sh"', "the probe report is on the read allowlist");
    const statusScript = readFileSync(join(projectRoot, "scripts/webui_status.sh"), "utf8");
    const emitted = [...statusScript.matchAll(/^emit ([a-z0-9-]+) /gm)].map(match => match[1]);
    const handledByStartup = new Set(["meta", "settings"]);
    const orphaned = emitted.filter(name => !handledByStartup.has(name)
      && !new RegExp("take(?:Section|Run|RunStatus)\\(\"" + name + "\"\\)").test(apiSource));
    check(emitted.length >= 8, "webui_status.sh emits its sections", emitted.join(" "));
    check(orphaned.length === 0, "every section the bundle emits is read by api.js", "orphaned: " + orphaned.join(" "));
    contains(apiSource, 'takeSection("portal")', "the portal section has a consumer, not just a builder");
    const allowLine = /const ALLOWED_SCRIPTS = new Set\(\[([^\]]*)\]\)/.exec(apiSource);
    check(allowLine !== null, "api.js declares the read allowlist");
    if (allowLine) {
      const scripts = allowLine[1].split(",").map(part => part.trim()).filter(Boolean);
      eq(scripts.length, new Set(scripts).size, "the read allowlist has no duplicate entry");
      check(scripts.includes('"quotas.sh"'), "quotas.sh is on the read allowlist once");
    }
    contains(apiSource, '["history", "devices-weekly", assertMAC(mac)]',
      "the per-device weekly read passes the MAC where the script reads one");
    contains(apiSource, '["history", "devices-weekly"]',
      "the all-devices weekly read passes no filter at all");
    check(!/devices-weekly", String\(n\)/.test(apiSource), "the weekly read never passes a day count where the MAC belongs");
    check(!/devices-weekly", String\(n\), assertMAC/.test(apiSource), "the weekly read never puts a day count before the MAC");
    check(!apiSource.includes("export //"), "no export keyword is separated from its function by a comment");
    contains(apiSource, "export function assertDirection(", "assertDirection is exported deliberately");
    contains(apiSource, "export function assertInterface(", "assertInterface keeps its export");
    contains(jobSource, "quotas.sh", "the job allowlist carries quotas.sh");
    check(!uiSource.includes("Bridge error"), "ui.js: a failed status read is not reported as a bridge error");
    contains(formatSource, "service.health.supervisorStopped", "format.js labels a stopped supervisor through the dictionary");
    contains(formatSource, 'tc_available === "1"', "format.js gates health on tc_available === 1");

    const running = "Interface: wlan0\nMode: devices-only\nSupervisor: running (heartbeat 3s ago)\n";
    const unknown = "Interface: wlan0\nMode: devices-only\nSupervisor: running (heartbeat unknown)\n";
    const justStarted = "Interface: wlan0\nMode: devices-only\nSupervisor: running (heartbeat 0s ago)\n";
    const midText = "Interface: wlan0\nMode: none\nSaved policy: 512\nSupervisor: running (heartbeat 12s ago)\n";
    const stale = "Interface: wlan0\nMode: devices-only\nSupervisor: stale (heartbeat 999s ago)\n";
    const stopped = "Interface: wlan0\nMode: devices-only\nSupervisor: not running\n";
    const noLine = "Interface: wlan0\nMode: devices-only\n";
    const tc1 = { tc_available: "1" };
    const tc0 = { tc_available: "0" };
    eq(serviceHealthState("wlan0", tc1, running), "active", "healthy when the supervisor is running");
    eq(serviceHealthState("wlan0", tc1, unknown), "active", "healthy when the heartbeat is unknown but running");
    eq(serviceHealthState("wlan0", tc1, justStarted), "active", "healthy with a 0s-old heartbeat");
    eq(serviceHealthState("wlan0", tc1, midText), "active", "supervisor line is found mid-status");
    eq(serviceHealthState("wlan0", tc1, stale), "supervisorStopped", "stale heartbeat is not healthy");
    eq(serviceHealthState("wlan0", tc1, stopped), "supervisorStopped", "stopped supervisor is labelled");
    eq(serviceHealthState("wlan0", tc1, noLine), "supervisorStopped", "missing supervisor line is not healthy");
    eq(serviceHealthState("wlan0", tc1, ""), "supervisorStopped", "empty status is not healthy");
    eq(serviceHealthState("", tc1, running), "needsAttention", "no interface needs attention");
    eq(serviceHealthState(null, tc1, running), "needsAttention", "null interface needs attention");
    eq(serviceHealthState("wlan0", tc0, running), "needsAttention", "tc unavailable needs attention");
    eq(serviceHealthState("wlan0", {}, running), "needsAttention", "missing tc flag needs attention");
    eq(serviceHealthState("wlan0", { tc_available: 1 }, running), "needsAttention", "numeric tc flag is not strictly 1");
    eq(serviceHealthState("wlan0", tc0, stopped), "needsAttention", "tc beats supervisor when both are bad");
    eq(serviceHealthState("", tc1, stopped), "needsAttention", "no interface beats supervisor");
  } finally {
    rmSync(fmtWork, { recursive: true, force: true });
  }
}

// --- 11b. the device page follows its row (behavioural) ----------------
// Drives the real pages/device.js against a fake api, with ui.js replaced by
// a stub that only carries the notice functions the pages import. Two things
// have to hold: the identity half follows a row that changed under the MAC,
// and a device that dropped off the list takes the notFound path instead of
// keeping the IP it had when the page opened.
function makeStubDom() {
  class StubNode {
    constructor(text) {
      this.childNodes = [];
      this.parentNode = null;
      if (text !== undefined) this.textContent = text;
    }
    get firstChild() { return this.childNodes[0] || null; }
    appendChild(child) {
      if (child.parentNode) child.parentNode.removeChild(child);
      child.parentNode = this;
      this.childNodes.push(child);
      return child;
    }
    removeChild(child) {
      const at = this.childNodes.indexOf(child);
      if (at !== -1) { this.childNodes.splice(at, 1); child.parentNode = null; }
      return child;
    }
    append(...kids) {
      for (const kid of kids) this.appendChild(typeof kid === "string" ? new StubNode(kid) : kid);
    }
    replaceChildren(...kids) { this.childNodes = []; this.append(...kids); }
  }
  globalThis.Node = StubNode;
  const makeElement = tag => {
    const el = new StubNode();
    Object.assign(el, {
      tagName: String(tag).toUpperCase(),
      id: "", className: "", value: "", checked: false, disabled: false, hidden: false,
      placeholder: "", type: "", title: "", dataset: {}, style: {},
      classList: { add() {}, remove() {}, toggle() {}, contains() { return false; } },
      setAttribute(name, value) { this[name] = value; },
      getAttribute(name) { return this[name] === undefined ? null : this[name]; },
      removeAttribute(name) { delete this[name]; },
      addEventListener() {}, removeEventListener() {},
      querySelector() { return null; }, querySelectorAll() { return []; },
      closest() { return null; }, focus() {}, remove() {}
    });
    return el;
  };
  const document = {
    documentElement: makeElement("html"),
    body: makeElement("body"),
    getElementById: () => null,
    createElement: tag => makeElement(tag),
    createTextNode: text => new StubNode(String(text)),
    querySelectorAll: () => [],
    querySelector: () => null,
    addEventListener() {}, removeEventListener() {}
  };
  const textOf = node => {
    const walk = item => (item.textContent || "") + " " + (item.childNodes || []).map(walk).join(" ");
    return walk(node).replace(/\s+/g, " ").trim();
  };
  return { document, makeElement, textOf };
}

{
  const uiWork = mkdtempSync(join(tmpdir(), "scgkeg-ui-device-"));
  try {
    cpSync(join(projectRoot, "webroot/js"), join(uiWork, "js"), { recursive: true });
    writeFileSync(join(uiWork, "package.json"), JSON.stringify({ type: "module" }));
    // The pages import notice/noticeError from ui.js. Replace only the shell
    // with a stub, so importing a page never starts the whole application.
    writeFileSync(join(uiWork, "js/ui.js"), [
      "export function notice() {}",
      "export function noticeError() {}",
      "export function setText() {}",
      "export function serviceHealthState() { return \"active\"; }",
      "export function tabForSection(name) { return name === \"device\" ? \"devices\" : name; }",
      ""
    ].join("\n"));
    // Replace the bridge client with one that answers from test state, so the
    // page's own code runs unchanged and nothing reaches a device.
    writeFileSync(join(uiWork, "js/api.js"), [
      "const state = () => globalThis.__fakeApiState;",
      "const ok = stdout => ({ ok: true, stdout, code: 0 });",
      "export function assertRate(value) { return String(value); }",
      "export function assertDuration(value) { return String(value); }",
      "export function assertMAC(value) { return String(value); }",
      "export async function run() { return { ok: false, stdout: \"\", code: 1, stderr: \"no device\" }; }",
      "export function parseJobStatus(value) { return value; }",
      "export function setTranslator() {}",
      "const stubbed = async () => ({ ok: false, stdout: \"\", code: 1 });",
      "const base = {",
      "  bridgeInfo: async () => ({ ok: true, manager: \"KernelSU\", callForm: \"callback\", returnShape: \"object\" }),",
      "  capabilities: async () => ({}),",
      "  status: async () => ok(\"Interface: wlan0\\nMode: devices-only\\n\"),",
      "  devices: async () => state().rows,",
      "  timers: async () => [],",
      "  kernelState: async () => ok(\"\"),",
      "  quotaActiveRate: async () => ({ ok: false, stdout: \"\", code: 1 }),",
      "  quotaBaseRate: async () => ({ ok: false, stdout: \"\", code: 1 }),",
      "  getSetting: async () => \"\"",
      "};",
      "export default new Proxy(base, { get: (target, prop) => (prop in target ? target[prop] : stubbed) });",
      ""
    ].join("\n"));
    globalThis.getComputedStyle = () => ({ getPropertyValue: () => "" });
    if (typeof globalThis.addEventListener !== "function") globalThis.addEventListener = () => {};
    if (typeof globalThis.removeEventListener !== "function") globalThis.removeEventListener = () => {};
    const dom = makeStubDom();
    globalThis.document = dom.document;
    const i18n = await import(pathToFileURL(join(uiWork, "js/i18n.js")).href);
    const devicePage = (await import(pathToFileURL(join(uiWork, "js/pages/device.js")).href)).default;
    const header = ["id", "ip", "mac", "state", "iface", "policy", "quota", "lastSeen", "timer", "vendor", "name", "badge"];
    globalThis.__fakeApiState = {
      rows: [header, ["7", "192.168.1.5", "aa:bb:cc:dd:ee:07", "online", "wlan0", "none", "", "1700000000", "-", "Apple", "phone", ""]]
    };
    const root = dom.makeElement("div");
    const ctx = { root, params: ["aa:bb:cc:dd:ee:07"], alive: () => true, refresh: null, relanguage() {} };
    devicePage.open(ctx);
    await new Promise(resolve => setTimeout(resolve, 30));
    await ctx.refresh();
    contains(dom.textOf(root), "192.168.1.5", "device page: the row it opened with is drawn");

    // The IP moves under the MAC while the page is open.
    globalThis.__fakeApiState.rows[1] = ["7", "192.168.1.9", "aa:bb:cc:dd:ee:07", "online", "wlan0", "none", "", "1700000060", "-", "Apple", "phone", ""];
    await ctx.refresh();
    const redrawn = dom.textOf(root);
    contains(redrawn, "192.168.1.9", "re-read: the identity half follows a changed row");
    check(!redrawn.includes("192.168.1.5"), "re-read: the old IP is gone from the page", redrawn.slice(0, 200));

    // The device leaves the list entirely.
    globalThis.__fakeApiState.rows = [header, ["8", "192.168.1.20", "aa:bb:cc:dd:ee:08", "online", "wlan0", "none", "", "1700000060", "-", "Apple", "other", ""]];
    await ctx.refresh();
    const gone = dom.textOf(root);
    contains(gone, i18n.t("device.notFound"), "gone: the page says the device is no longer in the list");
    check(!gone.includes("192.168.1.9"), "gone: the stale IP is not left on the page");
  } finally {
    rmSync(uiWork, { recursive: true, force: true });
  }
}

// --- 12. runStatus: the exit code is data, not a failure --------------
resetBridgeState();
const statusShell = makeShell({ files: KSU_FILES, dirs: KSU_DIRS });
globalThis.ksu = kernelSUBridge(statusShell);
await probeBridge();
const restartNeeded = await runStatus("offload.sh", ["restart-needed"]);
eq(restartNeeded.ok, true, "runStatus: restart-needed exit 0 reports ok");
eq(restartNeeded.stdout.trim(), "", "runStatus: restart-needed prints nothing on the yes branch");
const noQuota = await runStatus("quotas.sh", ["usage", "aa:bb:cc:dd:ee:01"]);
eq(noQuota.ok, false, "runStatus: a non-zero exit is reported, not thrown");
eq(noQuota.code, 1, "runStatus: the exit code is carried through");
let runThrew = false;
try { await run("quotas.sh", ["usage", "aa:bb:cc:dd:ee:01"]); } catch (_) { runThrew = true; }
check(runThrew, "run() throws on the same call runStatus tolerates");
const envRead = await runStatus("discovery.sh", ["show"]);
eq(envRead.ok, true, "runStatus: discovery.sh is allowlisted and runs");

// --- 12b. the weekly read sends the MAC, and only the MAC --------------
// The bug this covers: the day count went in the MAC slot, so the filter
// became "7" and the table came back empty with no error.
resetBridgeState();
const weeklyShell = makeShell({ files: KSU_FILES, dirs: KSU_DIRS });
const weeklyBridge = kernelSUBridge(weeklyShell);
const weeklyCommands = [];
globalThis.ksu = {
  exec(command, opts, name) {
    weeklyCommands.push(String(command));
    return weeklyBridge.exec(command, opts, name);
  }
};
await probeBridge();
weeklyCommands.length = 0;
await api.analyticsDeviceWeekly("aa:bb:cc:dd:ee:01");
const perDeviceCommand = weeklyCommands.filter(line => line.includes("devices-weekly")).pop() || "";
check(perDeviceCommand.includes("aa:bb:cc:dd:ee:01"),
  "the per-device weekly read sends the MAC to analytics.sh");
check(!/\b7\b/.test(perDeviceCommand.split("devices-weekly")[1] || ""),
  "the per-device weekly read sends no day count");
weeklyCommands.length = 0;
await api.analyticsDevicesWeekly();
const allDevicesCommand = weeklyCommands.filter(line => line.includes("devices-weekly")).pop() || "";
check(allDevicesCommand !== "", "the all-devices weekly read reaches analytics.sh");
check(!/[0-9a-f]{2}:[0-9a-f]{2}/.test(allDevicesCommand.split("devices-weekly")[1] || ""),
  "the all-devices weekly read sends no MAC filter");
check(!/\b7\b/.test(allDevicesCommand.split("devices-weekly")[1] || ""),
  "the all-devices weekly read sends no day count either");
check(statusShell.seen.some(cmd => cmd.includes("discovery.sh") && cmd.includes("show")), "runStatus: the environment command reached the shell");
const connRead = await runStatus("connectivity.sh", ["test"]);
eq(connRead.ok, true, "runStatus: connectivity.sh is allowlisted and runs");

// --- 14. the client's own messages follow the page language -------------
// These strings are what a user reads when something is broken, so the
// English has to survive every way the dictionary can fail: not installed,
// missing the key, or throwing while it looks the key up.
{
  const thrown = fn => { try { fn(); return ""; } catch (error) { return error.message; } };
  const english = "Rate must look like 512, 512k or 1.5M.";
  setTranslator(null);
  eq(thrown(() => assertRate("nope")), english, "no translator: the English text is thrown");
  setTranslator(key => key);
  eq(thrown(() => assertRate("nope")), english, "a key the dictionary does not have falls back to English");
  setTranslator(() => { throw new Error("dictionary failed"); });
  eq(thrown(() => assertRate("nope")), english, "a translator that throws still throws the English text");
  setTranslator(key => (key === "api.rate" ? "السرعة لازم تكون زي 512 أو 512k أو 1.5M." : key));
  eq(thrown(() => assertRate("nope")), "السرعة لازم تكون زي 512 أو 512k أو 1.5M.", "a translated key reaches the thrown message");

  // The notice a user sees when the bridge is missing is the one that used to
  // stay English on an Arabic page.
  resetBridgeState();
  delete globalThis.ksu;
  setTranslator(key => (key === "bridge.missing" ? "مالقيناش WebUI bridge (window.ksu مش موجود)." : key));
  const missingBridge = await probeBridge();
  eq(missingBridge.ok, false, "no bridge: the probe still reports not-ok");
  contains(missingBridge.detail, "مالقيناش", "the missing-bridge notice follows the page language");
  setTranslator(null);
  resetBridgeState();
  const englishBridge = await probeBridge();
  contains(englishBridge.detail, "No WebUI bridge found", "with no translator the same notice is the English text");
}

console.log(`\n${passed} passed, ${failed} failed`);
process.exitCode = failed === 0 ? 0 : 1;
