// Node harness for the WebUI bridge normalisation (C-C9).
// Run by tests/test_webui_bridge.sh; never runs on the device.
// Usage: node webui_bridge_test.mjs <project-root>
//
// api.js is an ES module by content but a .js file in a tree without
// "type": "module", so it is copied to a .mjs file before importing.
// Each fixture installs a fake globalThis.ksu that emulates one manager's
// exec() return shape; a tiny shell emulator answers exactly the command
// shapes the WebUI issues.
import { copyFileSync, cpSync, mkdtempSync, rmSync, readFileSync, writeFileSync } from "node:fs";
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
  startDetached, execRaw, run, runStatus, syncExec, setTranslator, bridgeBusy } = apiModule;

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

function delayedKernelSUBridge(shell, delayMs = 25) {
  return {
    exec(cmd, _options, cbName) {
      if (cbName !== undefined) {
        const r = shell.runCmd(cmd);
        setTimeout(() => {
          const cb = globalThis[cbName];
          if (typeof cb === "function") cb(r.code, r.stdout, "");
        }, delayMs);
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

  // --- 2b. the refresh guard can see a callback command in flight ---------
  resetBridgeState();
  const delayedShell = makeShell();
  globalThis.ksu = delayedKernelSUBridge(delayedShell);
  info = await probeBridge();
  eq(info.callForm, "callback", "delayed KernelSU probe: callback form selected");
  const pendingCall = execRaw("echo delayed");
  check(bridgeBusy(), "bridgeBusy: true while the callback is pending");
  await pendingCall;
  check(!bridgeBusy(), "bridgeBusy: false after the callback settles");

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

// --- 9. Dashboard health gating (supervisor liveness) ---
// serviceHealthState is pure: it only reads the QoS status text, so it can
// be tested without a bridge. ui.js ends in a top-level init() call, so it
// is imported from a scratch copy with its imports rewritten and a stubbed
// document; init() then runs against the stub and its bridge calls fail
// quietly into the "Bridge error" path.
resetBridgeState();
{
  const uiWork = mkdtempSync(join(tmpdir(), "scgkeg-ui-"));
  try {
    // The controller imports api.js, charts.js and i18n.js, and i18n.js
    // imports the two dictionaries. Copy the whole js directory and declare
    // it a module package rather than rewriting each import by hand: a new
    // import in ui.js must not need a matching line here.
    cpSync(join(projectRoot, "webroot/js"), join(uiWork, "js"), { recursive: true });
    writeFileSync(join(uiWork, "package.json"), JSON.stringify({ type: "module" }));
    const uiSource = readFileSync(join(projectRoot, "webroot/js/ui.js"), "utf8");
    const apiSource = readFileSync(join(projectRoot, "webroot/js/api.js"), "utf8");
    const jobSource = readFileSync(join(projectRoot, "scripts/webui_job.sh"), "utf8");
    globalThis.document = { getElementById: () => null, querySelectorAll: () => [], querySelector: () => null };
    const uiModule = await import(pathToFileURL(join(uiWork, "js/ui.js")).href);
    // Let init()'s async bridge calls settle against the stub.
    await new Promise((resolve) => setTimeout(resolve, 50));
    const { serviceHealthState } = uiModule;
    // The v2 helpers the new cards depend on. A value that was not measured
    // is "unknown"; a reading carries its age; the kernel-state line is
    // parsed into two directions rather than shown as prose.
    eq(uiModule.orUnknown(""), "unknown", "orUnknown: empty becomes unknown");
    eq(uiModule.orUnknown("  "), "unknown", "orUnknown: blank becomes unknown");
    eq(uiModule.orUnknown("in-place"), "in-place", "orUnknown: a measured value passes through");
    eq(uiModule.orUnknown(0), "0", "orUnknown: a printed zero stays a measurement");
    eq(uiModule.orUnknown(null), "unknown", "orUnknown: null becomes unknown");
    eq(uiModule.orUnknown(undefined), "unknown", "orUnknown: undefined becomes unknown");
    eq(uiModule.ageText(0), "not read yet", "ageText: no reading says so");
    eq(uiModule.ageText(Date.now()), "read just now", "ageText: a fresh reading says so");
    contains(uiModule.ageText(Date.now() - 10 * 60 * 1000), "m ago", "ageText: an old reading carries its age");
    const kernelParsed = uiModule.parseKernelState("kept upload=in-place download=not-in-place");
    eq(kernelParsed.verdict, "kept", "parseKernelState: verdict parsed");
    eq(kernelParsed.upload, "in-place", "parseKernelState: upload direction parsed");
    eq(kernelParsed.download, "not-in-place", "parseKernelState: download direction parsed");
    eq(uiModule.parseKernelState("").upload, "unknown", "parseKernelState: empty is unknown, not blank");
    const pageHtml = readFileSync(join(projectRoot, "webroot/index.html"), "utf8");
    const cssSource = readFileSync(join(projectRoot, "webroot/css/style.css"), "utf8");
    contains(pageHtml, 'data-i18n="devices.col.quota"', "index.html: the devices table has the quota column the backend sends");
    contains(pageHtml, 'id="quotaRows"', "index.html: the quotas table exists");
    contains(pageHtml, 'data-i18n="quotas.col.down"', "index.html: the quota table headers name the allowance columns, not usage");
    check(!pageHtml.includes("<th>Down used</th>"), "index.html: the quota table does not label the allowance as usage");
    contains(pageHtml, 'id="kernelUp"', "index.html: the kernel-state card exists");
    contains(pageHtml, 'id="trafficDeviceRows"', "index.html: the per-device traffic table exists");
    contains(pageHtml, 'id="envRows"', "index.html: the environment table exists");
    contains(uiSource, "dataset.label", "ui.js: every table cell carries its column name for the stacked phone layout");
    check(!/dataset\.label = "/.test(uiSource), "ui.js: column labels come from the table header, not a second hard-coded list");
    contains(cssSource, "@media (max-width: 640px)", "style.css: the phone layout has its own breakpoint");
    contains(cssSource, "attr(data-label)", "style.css: the stacked layout names each value from the cell label");
    contains(cssSource, "flex-direction: row; gap: 5px; overflow-x: auto;", "style.css: the phone navigation scrolls horizontally");
    contains(cssSource, "scrollbar-width: thin;", "style.css: the horizontal navigation keeps a scroll cue");
    contains(pageHtml, 'id="brandHome"', "index.html: the brand provides a home navigation target");
    contains(uiSource, 'document.querySelector(\'[aria-busy="true"]\')', "ui.js: polling skips real in-flight actions, not disabled controls");
    contains(uiSource, "running.promise.then(refreshAgain, refreshAgain)", "ui.js: a fresh device request runs after an older coalesced read");
    contains(uiSource, "if (bridgeBusy()) return;", "ui.js: background refresh skips active bridge work");
    contains(uiSource, "quotaCell", "ui.js: the quota field is rendered, not dropped");
    check(!uiSource.includes("Bridge error"), "ui.js: a failed status read is not reported as a bridge error");
    contains(uiSource, 'service.unavailable', "ui.js: a failed status read says the status is unavailable");
    check(!pageHtml.includes("Usage as the backend prints it"), "index.html: raw quota usage is not dumped inside the Quotas tab");
    check(pageHtml.indexOf('id="rawFold"') < pageHtml.indexOf('id="quotaUsageOut"'), "index.html: raw quota usage lives in the raw fold inside Diagnostics");
    contains(pageHtml, 'id="quotaUsageSubset"', "index.html: the page can say how many quotas of how many are shown");
    contains(pageHtml, 'id="quotaUsageMore"', "index.html: the rest of the usage is one button away");
    contains(uiSource, "QUOTA_USAGE_PAGE", "ui.js: quota usage is read a page at a time, not one call per row silently");
    eq(uiModule.bytesCell(""), "unknown", "bytesCell: a missing byte count is unknown, not 0 B");
    eq(uiModule.bytesCell("-"), "unknown", "bytesCell: a dash is not a byte count");
    eq(uiModule.bytesCell(undefined), "unknown", "bytesCell: an absent field is unknown");
    contains(uiModule.bytesCell("1048576"), "MiB", "bytesCell: a printed byte count is formatted");
    eq(uiModule.usageSubsetNote(10, 30), "showing usage for the first 10 of 30 quotas", "usageSubsetNote: a subset says so");
    eq(uiModule.usageSubsetNote(3, 3), "", "usageSubsetNote: a complete read says nothing extra");
    eq(uiModule.usageSubsetNote(30, 30), "", "usageSubsetNote: exactly one page is not a subset");
    eq(uiModule.bytesCell("0"), "0 B", "bytesCell: a real zero is still shown as a zero");
    check(typeof serviceHealthState === "function", "ui.js exports serviceHealthState");

    // --- the device detail page renders the same record as the list -------
    contains(uiSource, "export function normalizeDevice", "ui.js builds one device record");
    check(/deviceRow[\s\S]{0,600}normalizeDevice\(row\)/.test(uiSource),
      "the device row renders the shared record");
    check(/function devicePage\(record\)[\s\S]{0,2000}devicePolicyText\(record\)/.test(uiSource),
      "the device page renders the same record through the same helpers");
    contains(uiSource, "refreshDeviceDetail", "ui.js refreshes the live half of the device page");
    // The device page has no pill of its own, so it has to keep its parent
    // section marked or the bar shows nothing active while it is open.
    check(typeof uiModule.tabForSection === "function", "ui.js exposes the section-to-tab mapping");
    eq(uiModule.tabForSection("device"), "devices", "the device page keeps the Devices tab marked");
    eq(uiModule.tabForSection("devices"), "devices", "the devices tab maps to itself");
    eq(uiModule.tabForSection("raw"), "raw", "every other section maps to its own tab");
    contains(uiSource, 'detailField("device.fields.uploadLimit", "")',
      "the upload limit value slot is left empty rather than holding a sentence");
    contains(uiSource, "uploadFact", "the reason the upload limit is empty is a note under the field");
    contains(pageHtml, 'id="deviceBody"', "index.html has the device detail section");
    contains(pageHtml, 'id="deviceBack"', "the device page can go back to the list");
    // --- the safe reads the scripts already had ---------------------------
    for (const method of ["hotspotExplain", "hotspotStatus", "deviceManagerStatus",
      "datapathProbeReport", "quotaStatus", "quotaActiveRate", "quotaBaseRate", "analyticsDeviceWeekly"]) {
      contains(apiSource, `async ${method}(`, `api.js exposes the ${method} read`);
    }
    contains(apiSource, '"datapath_probe.sh"', "the probe report is on the read allowlist");
    // Every section the bundle emits has a consumer in api.js. A section that
    // is built and never read costs three root execs on every page load and
    // nothing in the page looks wrong, because the tab that needs the data
    // issues its own call and renders fine. So the pairing is asserted from the
    // two files instead of being left to review.
    const statusScript = readFileSync(join(projectRoot, "scripts/webui_status.sh"), "utf8");
    const emitted = [...statusScript.matchAll(/^emit ([a-z0-9-]+) /gm)].map(match => match[1]);
    const handledByStartup = new Set(["meta", "settings"]);
    const orphaned = emitted.filter(name => !handledByStartup.has(name)
      && !new RegExp(`take(?:Section|Run|RunStatus)\\("${name}"\\)`).test(apiSource));
    check(emitted.length >= 8, "webui_status.sh emits its sections", emitted.join(" "));
    check(orphaned.length === 0,
      "every section the bundle emits is read by api.js", `orphaned: ${orphaned.join(" ")}`);
    contains(apiSource, 'takeSection("portal")', "the portal section has a consumer, not just a builder");
    // The portal is off by default, so the panel has to carry the control that
    // turns it on. Without it the only way in is a shell command, and "off by
    // default" turns into "off forever" for anyone who does not read docs.
    contains(pageHtml, 'id="portalToggle"', "the portal tab carries the switch that turns the gate on");
    contains(uiSource, 'api.setSetting("portal"', "the switch writes the portal setting");
    contains(uiSource, 'function togglePortal(', "the switch has its own handler");
    contains(uiSource, 'portal.switchOn', "the switch label comes from the dictionary");
    contains(pageHtml, 'id="readOut"', "index.html has the safe-read output pane");
    for (const id of ["readHotspotExplain", "readHotspotStatus", "readDeviceStatus", "readCounters", "readDatapathProbe"]) {
      contains(uiSource, `["${id}"`, `ui.js wires the ${id} button`);
    }
    contains(uiSource, "api.quotaActiveRate(record.mac)", "the device page reads the quota rate in force");
    check(!/runJob\([^)]*datapath_probe/.test(uiSource),
      "the probe report is a read, never dispatched as a job");

    // --- the raw output lives in Diagnostics now --------------------------
    check(!/data-tab="raw"/.test(pageHtml), "the Raw tab is gone from the bar");
    contains(pageHtml, 'id="rawFold"', "the raw output survives as a fold in Diagnostics");
    contains(pageHtml, 'id="capsOut"', "the raw capabilities block is still there");
    contains(pageHtml, 'id="quotaUsageOut"', "the raw quota usage line is still there");
    contains(uiSource, '$("failOpenCancel")?.focus()', "cancel takes focus in the fail-open dialog");

    // --- fail open asks before it runs ------------------------------------
    contains(pageHtml, 'id="failOpenDialog"', "index.html carries the fail-open dialog");
    contains(pageHtml, 'id="failOpenButton"', "index.html carries the fail-open button");
    check(!/\$\("failOpenButton"\)\?\.addEventListener\("click", async/.test(uiSource),
      "the fail-open button does not dispatch the job itself");
    contains(uiSource, 'runJob(t("job.failingOpen"), "qos_engine.sh", ["fail-open"])',
      "fail-open is dispatched from the confirm handler");
    contains(uiSource, 'failOpenDialog.hidden = false', "the button opens the dialog");

    // --- timer cancel, and one age on the device page ---------------------
    contains(uiSource, 'runJob(t("job.cancellingTimer"), "timers.sh", ["cancel", record.ip])',
      "the device page can cancel that device's timer");
    contains(uiSource, 'runJob(t("job.cancellingGlobalTimer"), "timers.sh", ["cancel", "global"])',
      "the dashboard can cancel the global timer");
    contains(pageHtml, 'id="cancelGlobalTimer"', "the global timer cancel is in the page");
    // The re-read and its MAC match are covered behaviourally in section 11b.
    // A grep for the call passes whether or not the code acts on the answer,
    // which is how a stale identity survived a green suite once already.

    // --- maintenance is printed, never dispatched -------------------------
    contains(pageHtml, 'id="maintenanceList"', "index.html has the maintenance list");
    for (const verb of ["cleanup", "emergency-cleanup", "rollback-sweep", "prune", "init", "repair", "migrate"]) {
      contains(uiSource, `"${verb}"`, `the maintenance list carries ${verb}`);
    }
    contains(uiSource, "navigator.clipboard.writeText", "the maintenance command can be copied");
    check(!/runJob\([^)]*"(cleanup|emergency-cleanup|rollback-sweep|prune|init|repair|migrate)"/.test(uiSource),
      "no maintenance verb is ever dispatched from the page");
    check(!/api\.(runStatus|job)\([^)]*"(cleanup|emergency-cleanup|rollback-sweep|prune|repair|migrate)"/.test(uiSource),
      "no maintenance verb is run as a read either");

    // --- the weekly per-device read: MAC in the MAC slot -------------------
    contains(apiSource, '["history", "devices-weekly", assertMAC(mac)]',
      "the per-device weekly read passes the MAC where the script reads one");
    contains(apiSource, '["history", "devices-weekly"]',
      "the all-devices weekly read passes no filter at all");
    check(!/devices-weekly", String\(n\)/.test(apiSource),
      "the weekly read never passes a day count where the MAC belongs");
    check(!/devices-weekly", String\(n\), assertMAC/.test(apiSource),
      "the weekly read never puts a day count before the MAC");
    // --- the allowlist and the exports stay tidy --------------------------
    const allowLine = /const ALLOWED_SCRIPTS = new Set\(\[([^\]]*)\]\)/.exec(apiSource);
    check(allowLine !== null, "api.js declares the read allowlist");
    if (allowLine) {
      const scripts = allowLine[1].split(",").map(part => part.trim()).filter(Boolean);
      eq(scripts.length, new Set(scripts).size, "the read allowlist has no duplicate entry");
      check(scripts.includes('"quotas.sh"'), "quotas.sh is on the read allowlist once");
    }
    check(!apiSource.includes("export //"),
      "no export keyword is separated from its function by a comment");
    contains(apiSource, "export function assertDirection(", "assertDirection is exported deliberately");
    contains(apiSource, "export function assertInterface(", "assertInterface keeps its export");

    // --- quota actions ship with their allowlist line ---------------------
    contains(jobSource, "quotas.sh", "the job allowlist carries quotas.sh");
    contains(apiSource, '"quotas.sh"', "the client read allowlist carries quotas.sh");
    contains(uiSource, 'runJob(t("job.settingQuota"), "quotas.sh"', "quota set goes out as a job, not a read");
    contains(uiSource, 'runJob(t("job.grantingQuota"), "quotas.sh"', "quota grant goes out as a job");
    contains(uiSource, 'runJob(t("job.clearingQuota"), "quotas.sh"', "quota clear goes out as a job");
    contains(pageHtml, 'class="read-grid"', "the reads card lays its buttons on one grid");
    contains(uiSource, 't("device.uploadNotReported")',
      "the device page says a per-device upload limit is not reported instead of borrowing one");
    check(!/device\.fields\.uploadLimit", record\.policy/.test(uiSource),
      "the device page never fills the upload limit with the download policy");
    const running = "Interface: wlan0\nMode: devices-only\nSupervisor: running (heartbeat 3s ago)\n";
    const unknown = "Interface: wlan0\nMode: devices-only\nSupervisor: running (heartbeat unknown)\n";
    const justStarted = "Interface: wlan0\nMode: devices-only\nSupervisor: running (heartbeat 0s ago)\n";
    const midText = "Interface: wlan0\nMode: none\nSaved policy: 512\nSupervisor: running (heartbeat 12s ago)\n";
    const stale = "Interface: wlan0\nMode: devices-only\nSupervisor: stale (heartbeat 999s ago)\n";
    const stopped = "Interface: wlan0\nMode: devices-only\nSupervisor: not running\n";
    const noLine = "Interface: wlan0\nMode: devices-only\n";
    const tc1 = { tc_available: "1" };
    const tc0 = { tc_available: "0" };
    // The verdict is a state code, not a sentence: the label is looked up in
    // the dictionaries at render time (tests/test_webui_i18n.sh asserts both
    // languages define service.health.*), so the dot colour and the state
    // comparison never depend on translated text.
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
    rmSync(uiWork, { recursive: true, force: true });
  }
}

// --- 11b. the device page follows its row (behavioural) ----------------
// Drives the real openDevice / refreshDeviceDetail from ui.js against a fake
// api. Two things have to hold: the identity half follows a row that changed
// under the MAC, and a device that dropped off the list takes the notFound
// path instead of keeping the IP it had when the page opened. The text greps
// this replaces passed whether or not the code acted on what it read.
function makeStubDom() {
  const elements = new Map();
  const makeElement = tag => ({
    tagName: String(tag).toUpperCase(),
    id: "", className: "", textContent: "", value: "", checked: false,
    disabled: false, hidden: false, placeholder: "", type: "", title: "",
    children: [], dataset: {}, style: {},
    classList: { add() {}, remove() {}, toggle() {}, contains() { return false; } },
    appendChild(child) { this.children.push(child); return child; },
    append(...kids) { for (const kid of kids) this.children.push(kid); },
    replaceChildren(...kids) { this.children = [...kids]; },
    insertBefore(child) { this.children.push(child); return child; },
    setAttribute(name, value) { this[name] = value; },
    getAttribute(name) { return this[name] === undefined ? null : this[name]; },
    removeAttribute(name) { delete this[name]; },
    addEventListener() {}, removeEventListener() {},
    querySelector() { return null; }, querySelectorAll() { return []; },
    closest() { return null; }, focus() {}, remove() {},
    getContext: () => ({
      clearRect() {}, fillRect() {}, beginPath() {}, moveTo() {}, lineTo() {},
      stroke() {}, fill() {}, fillText() {}, setLineDash() {}, arc() {}, closePath() {},
      measureText: () => ({ width: 0 }),
      createLinearGradient: () => ({ addColorStop() {} }),
      set fillStyle(_) {}, set strokeStyle(_) {}, set lineWidth(_) {},
      set font(_) {}, set textAlign(_) {}, set textBaseline(_) {}
    }),
    getBoundingClientRect: () => ({ width: 320, height: 120, top: 0, left: 0 })
  });
  const document = {
    documentElement: makeElement("html"),
    body: makeElement("body"),
    getElementById(id) {
      if (!elements.has(id)) {
        const element = makeElement("div");
        element.id = id;
        elements.set(id, element);
      }
      return elements.get(id);
    },
    createElement: tag => makeElement(tag),
    createTextNode: text => ({ textContent: String(text), children: [] }),
    querySelectorAll: () => [],
    querySelector: () => null,
    addEventListener() {}, removeEventListener() {}
  };
  const textOf = id => {
    const walk = element => `${element.textContent || ""} ${(element.children || []).map(walk).join(" ")}`;
    return walk(document.getElementById(id)).replace(/\s+/g, " ").trim();
  };
  return { document, textOf };
}

{
  const uiWork = mkdtempSync(join(tmpdir(), "scgkeg-ui-device-"));
  try {
    cpSync(join(projectRoot, "webroot/js"), join(uiWork, "js"), { recursive: true });
    writeFileSync(join(uiWork, "package.json"), JSON.stringify({ type: "module" }));
    // Replace the bridge client with one that answers from test state, so the
    // page's own code runs unchanged and nothing reaches a device.
    writeFileSync(join(uiWork, "js/api.js"), `
const state = () => globalThis.__fakeApiState;
const ok = stdout => ({ ok: true, stdout, code: 0 });
export function assertRate(value) { return String(value); }
export function assertDuration(value) { return String(value); }
export function assertMAC(value) { return String(value); }
export function assertGroupName(value) { return String(value); }
export async function run() { return { ok: false, stdout: "", code: 1, stderr: "no device" }; }
export function parseJobStatus(value) { return value; }
export function setTranslator() {}
export function bridgeBusy() { return false; }
const stubbed = async () => ({ ok: false, stdout: "", code: 1 });
const base = {
  bridgeInfo: async () => ({ ok: true, manager: "KernelSU", callForm: "callback", returnShape: "object" }),
  capabilities: async () => ({}),
  status: async () => ok("Interface: wlan0\\nMode: devices-only\\n"),
  devices: async () => state().rows,
  timers: async () => [],
  kernelState: async () => ok(""),
  quotaActiveRate: async () => ({ ok: false, stdout: "", code: 1 }),
  quotaBaseRate: async () => ({ ok: false, stdout: "", code: 1 }),
  getSetting: async () => ""
};
export default new Proxy(base, { get: (target, prop) => (prop in target ? target[prop] : stubbed) });
`);
    globalThis.getComputedStyle = () => ({ getPropertyValue: () => "" });
    if (typeof globalThis.addEventListener !== "function") globalThis.addEventListener = () => {};
    if (typeof globalThis.removeEventListener !== "function") globalThis.removeEventListener = () => {};
    const dom = makeStubDom();
    globalThis.document = dom.document;
    const header = ["id", "ip", "mac", "state", "iface", "policy", "quota", "lastSeen", "timer", "vendor", "name", "badge"];
    globalThis.__fakeApiState = {
      rows: [header, ["7", "192.168.1.5", "aa:bb:cc:dd:ee:07", "online", "wlan0", "none", "", "1700000000", "-", "Apple", "phone", ""]]
    };
    const uiDevice = await import(pathToFileURL(join(uiWork, "js/ui.js")).href);
    await uiDevice.openDevice(uiDevice.normalizeDevice(globalThis.__fakeApiState.rows[1]));
    contains(dom.textOf("deviceBody"), "192.168.1.5", "device page: the row it opened with is drawn");

    // The IP moves under the MAC while the page is open.
    globalThis.__fakeApiState.rows[1] = ["7", "192.168.1.9", "aa:bb:cc:dd:ee:07", "online", "wlan0", "none", "", "1700000060", "-", "Apple", "phone", ""];
    await uiDevice.refreshDeviceDetail();
    const redrawn = dom.textOf("deviceBody");
    contains(redrawn, "192.168.1.9", "re-read: the identity half follows a changed row");
    check(!redrawn.includes("192.168.1.5"), "re-read: the old IP is gone from the page", redrawn.slice(0, 200));

    // The device leaves the list entirely.
    globalThis.__fakeApiState.rows = [header, ["8", "192.168.1.20", "aa:bb:cc:dd:ee:08", "online", "wlan0", "none", "", "1700000060", "-", "Apple", "other", ""]];
    await uiDevice.refreshDeviceDetail();
    contains(dom.textOf("deviceTitle"), "no longer in the list", "gone: the title says the device left the list");
    check(!dom.textOf("deviceBody").includes("192.168.1.9"), "gone: the stale IP is not left on the page");
    contains(dom.textOf("notice"), "no longer in the list", "gone: the notice says why the page is empty");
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
