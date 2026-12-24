// Node harness for the WebUI cold-load cost.
// Run by tests/test_webui_bridge.sh; never runs on the device.
// Usage: node webui_startup_test.mjs <project-root>
//
// What this measures, and what it cannot:
//   * it counts the root execs the page issues before its first paint, and
//     the script invocations those execs carry. Both are deterministic and
//     are asserted here.
//   * it does NOT measure wall-clock time. One su costs whatever the device's
//     root manager charges, and no harness can stand in for that. The seconds
//     only come from a real phone.
//
// The startup sequence below mirrors the tail of init() in webroot/js/ui.js:
// the bundle fetch, the bridge report, capabilities, the dashboard reads,
// kernel state, the offload pair and the two settings reads. If init() gains
// a startup read, add it here or the count stops describing the page.

import { copyFileSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

const projectRoot = process.argv[2];
if (!projectRoot) {
  console.error("usage: node webui_startup_test.mjs <project-root>");
  process.exit(2);
}

const work = mkdtempSync(join(tmpdir(), "scgkeg-webui-startup-"));
const apiPath = join(work, "api-under-test.mjs");
copyFileSync(join(projectRoot, "webroot/js/api.js"), apiPath);
const apiModule = await import(pathToFileURL(apiPath).href);
const api = apiModule.default;
const { parseBundle } = apiModule;

let passed = 0;
let failed = 0;
function check(condition, label, extra = "") {
  if (condition) { passed++; console.log(`PASS: ${label}`); }
  else { failed++; console.log(`FAIL: ${label}${extra ? ` (${extra})` : ""}`); }
}
function eq(actual, expected, label) {
  check(actual === expected, label, `expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)}`);
}

const MODULE_DIR = "/data/adb/modules/scgkeg";
const STATE_ROOT = "/data/adb/ksu/scgkeg";

// One framed section, byte length included: this is the contract the shell
// side and api.js share.
function frame(name, status, payload) {
  return `@@S ${name} ${status} ${Buffer.byteLength(payload, "utf8")}\n${payload}\n`;
}

// A healthy bundle, in the order webui_status.sh emits it.
function bundle(overrides = {}) {
  const sections = [
    ["meta", 0, `state_root=${STATE_ROOT}\nmodule_dir=${MODULE_DIR}\nmanager=KernelSU\n`],
    ["iface", 0, "wlan0\n"],
    ["capabilities", 0, "tc_available=1\ntc_htb=1\n"],
    ["qos", 0, "Mode=global\nSaved policy=20000\n"],
    ["devices", 0, ""],
    ["timers", 0, ""],
    ["kernel", 0, "upload=in place\ndownload=in place\n"],
    ["offload", 1, ""],
    ["connectivity", 0, "ok|reachable\n"],
    ["settings", 0, "interval=15\nallow_replace_foreign=0\nmanage_offload=1\nstrict_dual_stack=0\nrollback_auto=1\nportal_registration_days=30\n"]
  ];
  return sections.map(([name, status, payload]) => {
    const override = overrides[name];
    if (!override) return frame(name, status, payload);
    return frame(name, override.status ?? status, override.payload ?? payload);
  }).join("");
}

// Minimal shell emulator: records every command string the bridge is given.
// `seen` is the whole point of this file: it is the count.
function makeShell({ bundleText = null } = {}) {
  const seen = [];
  const scripts = [];
  function runCmd(rawCmd) {
    seen.push(rawCmd);
    const cmd = rawCmd.replace(/'/g, "");
    if (cmd === "(echo scgkeg; exit 3)") return { stdout: "scgkeg\n", code: 3 };
    if (cmd === "echo scgkeg") return { stdout: "scgkeg\n", code: 0 };
    const wrapped = cmd.match(/^\{ (.*) ; \} 2>&1; echo "__SCGKEG_EXIT__\$\?"\s*$/);
    if (wrapped) {
      const inner = runCmd(wrapped[1]);
      return { stdout: `${inner.stdout}__SCGKEG_EXIT__${inner.code}\n`, code: inner.code };
    }
    // The one-shot bootstrap: find the module dir and hand over to the
    // aggregator in the same call.
    if (/webui_status\.sh/.test(cmd)) {
      if (bundleText === null) return { stdout: "", code: 127 };
      return { stdout: bundleText, code: 0 };
    }
    if (cmd.startsWith("test ")) {
      const out = [];
      for (const part of cmd.split("; ")) {
        const tm = part.match(/^test -(f|d) (\S+) && echo (\S+)$/);
        if (!tm) return { stdout: "", code: 1 };
        const wanted = tm[2];
        const hit = wanted === `${MODULE_DIR}/module.prop`
          || wanted.startsWith(STATE_ROOT)
          || wanted === "/data/adb/ksu"
          || wanted === `${MODULE_DIR}/log/service.log`;
        if (hit) out.push(tm[3]);
      }
      return { stdout: out.length ? `${out.join("\n")}\n` : "", code: out.length ? 0 : 1 };
    }
    const script = cmd.match(/^\/system\/bin\/sh (\S+)\/scripts\/(\S+?)(?: |$)(.*)$/);
    if (script) {
      scripts.push(`${script[2]} ${script[3]}`.trim());
      if (script[2] === "qos_engine.sh" && /capabilities/.test(cmd)) return { stdout: "tc_available=1\ntc_htb=1\n", code: 0 };
      if (script[2] === "offload.sh" && /restart-needed/.test(cmd)) return { stdout: "", code: 1 };
      if (script[2] === "hotspot.sh") return { stdout: "wlan0\n", code: 0 };
      if (script[2] === "qos_engine.sh" && /kernel-state/.test(cmd)) return { stdout: "upload=in place\ndownload=in place\n", code: 0 };
      if (script[2] === "connectivity.sh") return { stdout: "ok|reachable\n", code: 0 };
      if (script[2] === "database.sh") {
        const key = script[3].split(" ").pop();
        const values = { interval: "15", allow_replace_foreign: "0", manage_offload: "1", strict_dual_stack: "0", rollback_auto: "1", portal_registration_days: "30" };
        return { stdout: `${values[key] ?? ""}\n`, code: 0 };
      }
      return { stdout: "", code: 0 };
    }
    return { stdout: "", code: 127 };
  }
  return { seen, scripts, runCmd };
}

// KernelSU: sync exec returns a bare stdout string, callback form calls back
// as (errno, stdout, stderr). The probe settles on the callback form, which is
// the reference device's shape.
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

// The startup sequence from the tail of init() in ui.js. Every step is caught:
// one failing read must not stop the count, which is the property the batched
// path has to keep at the page level.
async function runStartupSequence() {
  const steps = [
    ["startup", () => api.startup()],
    ["bridgeInfo", () => api.bridgeInfo()],
    ["capabilities", () => api.capabilities()],
    ["interfaceName", () => api.interfaceName()],
    ["qosStatus", () => api.qosStatus()],
    ["devices", () => api.devices()],
    ["timers", () => api.timers()],
    ["kernelState", () => api.kernelState("wlan0")],
    ["offloadRestartNeeded", () => api.offloadRestartNeeded()],
    ["connectivity", () => api.connectivity()],
    ["getSetting.interval", () => api.getSetting("interval")],
    ["getSetting.allow_replace_foreign", () => api.getSetting("allow_replace_foreign")],
    ["getSetting.manage_offload", () => api.getSetting("manage_offload")],
    ["getSetting.strict_dual_stack", () => api.getSetting("strict_dual_stack")],
    ["getSetting.rollback_auto", () => api.getSetting("rollback_auto")],
    ["getSetting.portal_registration_days", () => api.getSetting("portal_registration_days")]
  ];
  const errors = [];
  const raw = [];
  const values = {};
  for (const [name, fn] of steps) {
    try { values[name] = await fn(); } catch (error) { errors.push(`${name}: ${error.message}`); raw.push({ name, error }); }
  }
  return { errors, raw, values };
}

function install(bundleText) {
  const shell = makeShell({ bundleText });
  globalThis.ksu = kernelSUBridge(shell);
  apiModule.resetBridgeState();
  return shell;
}

// ---- fixture 1: the bundle is unavailable (older manager, bridge refusal) --
// The page must be exactly as it was: every read issues its own command.
{
  const shell = install(null);
  const { errors, values } = await runStartupSequence();
  const rootExecs = shell.seen.length;
  const bootstraps = shell.seen.filter(c => /webui_status\.sh/.test(c)).length;
  console.log(`\n[fallback] root execs: ${rootExecs}, script invocations: ${shell.scripts.length}`);
  eq(bootstraps, 1, "fallback: exactly one bundle attempt is made");
  check(rootExecs >= 16, `fallback: the per-read path still runs (${rootExecs} execs)`);
  eq(errors.length, 0, "fallback: no read fails on a working device");
  eq(values.interfaceName, "wlan0", "fallback: the interface still resolves");
  eq(values["getSetting.interval"], "15", "fallback: settings still resolve");
}

// ---- fixture 2: a healthy bundle ----------------------------------------
{
  const shell = install(bundle());
  const { errors, values } = await runStartupSequence();
  const rootExecs = shell.seen.length;
  console.log(`\n[batched] root execs: ${rootExecs}, script invocations inside the bundle: 0 (one call)`);
  for (const command of shell.seen) console.log(`  exec: ${command.slice(0, 110)}`);
  eq(errors.length, 0, "batched: no read fails");
  check(rootExecs <= 5, `batched: the cold load is probe + one call (${rootExecs} <= 5)`);
  eq(values.interfaceName, "wlan0", "batched: the interface comes from the bundle");
  eq(values.qosStatus, "Mode=global\nSaved policy=20000\n", "batched: qos status is the section payload");
  eq(values["getSetting.interval"], "15", "batched: settings come from the bundle");
  eq(values["getSetting.allow_replace_foreign"], "0", "batched: both settings come from one section");
  eq(values["getSetting.manage_offload"], "1", "batched: offload management setting comes from the bundle");
  eq(values["getSetting.strict_dual_stack"], "0", "batched: strict dual-stack setting comes from the bundle");
  eq(values["getSetting.rollback_auto"], "1", "batched: rollback setting comes from the bundle");
  eq(values["getSetting.portal_registration_days"], "30", "batched: portal retention comes from the bundle");
  eq(values.offloadRestartNeeded.code, 1, "batched: the offload exit code is the answer");
  eq(values.kernelState.stdout, "upload=in place\ndownload=in place\n", "batched: kernel state is the section payload");

  // One-shot: a later refresh must issue its own command again.
  const before = shell.seen.length;
  await api.qosStatus();
  eq(shell.seen.length, before + 1, "batched: a later refresh goes back to its own exec");
}

// ---- fixture 3: one section failed inside the bundle --------------------
// The failing read must fail the way it would have failed on its own, and the
// other panels must still have their data.
{
  const shell = install(bundle({ qos: { status: 1, payload: "qos_engine: no such device\n" } }));
  const { errors, raw, values } = await runStartupSequence();
  console.log(`\n[degraded] root execs: ${shell.seen.length}`);
  // The failure is data the page wraps in its own translated sentence: the
  // script's message stays verbatim as the detail, and api.js carries no prose.
  const qosFailure = (raw.find(entry => entry.name === "qosStatus") || {}).error;
  check(qosFailure && qosFailure.sectionReadFailed === true, "degraded: the failure is marked as a section read failure");
  eq(qosFailure && qosFailure.section, "qos", "degraded: the failure names the section that failed");
  eq(qosFailure && qosFailure.detail, "qos_engine: no such device", "degraded: the script's own message is kept as the detail");
  eq(errors.length, 1, "degraded: exactly one read fails");
  check(errors[0].startsWith("qosStatus: "), "degraded: the failing read is the one whose section failed", errors[0] || "");
  check(errors[0].includes("no such device"), "degraded: the failure carries the section's own message", errors[0] || "");
  eq(values.interfaceName, "wlan0", "degraded: the interface still resolves");
  eq(values.kernelState.stdout, "upload=in place\ndownload=in place\n", "degraded: kernel state still resolves");
  eq(values["getSetting.interval"], "15", "degraded: settings still resolve");
  // The failed section is not retried behind the page's back: the panel shows
  // the failure until the next refresh, exactly as before.
  check(shell.seen.length <= 5, "degraded: a failed section does not trigger a retry storm");
}

// ---- fixture 3b: a section that fails with no output at all ------------
// The case that was broken before the marker existed: the old code built its
// message from the section text and threw a bare Error, so this path produced
// a notice with no words the page could translate.
{
  const shell = install(bundle({ qos: { status: 1, payload: "" } }));
  const { raw } = await runStartupSequence();
  const qosFailure = (raw.find(entry => entry.name === "qosStatus") || {}).error;
  console.log(`\n[silent-failure] root execs: ${shell.seen.length}`);
  check(qosFailure && qosFailure.sectionReadFailed === true, "silent failure: still marked as a section read failure");
  eq(qosFailure && qosFailure.detail, "", "silent failure: there is no script message to show");
  eq(qosFailure && qosFailure.message, "exit 1", "silent failure: the error carries the exit code, not an empty message");
}

// ---- fixture 4: a malformed bundle -------------------------------------
// Garbage from the bridge must cost the shortcut, never the page.
{
  const shell = install("this is not a bundle at all\n");
  const { errors, values } = await runStartupSequence();
  eq(errors.length, 0, "malformed: no read fails on a working device");
  eq(values.interfaceName, "wlan0", "malformed: reads fall back and still resolve");
  check(shell.seen.length >= 16, "malformed: the per-read path runs", String(shell.seen.length));
}

// ---- fixture 5: a payload that contains the marker and the exit marker ---
// This is the failure mode that would ship quietly: the length prefix has to
// make both harmless.
{
  const hostile = "@@S devices 0 4\nnope\n__SCGKEG_EXIT__0\n@@S qos 0 2\nno\n";
  const text = frame("meta", 0, `state_root=${STATE_ROOT}\nmodule_dir=${MODULE_DIR}\nmanager=KernelSU\n`)
    + frame("qos", 0, hostile)
    + frame("settings", 0, "interval=15\n");
  const parsed = parseBundle(text);
  check(parsed.ok, "framing: a hostile payload still parses");
  if (parsed.ok) {
    eq(parsed.sections.get("qos").text, hostile, "framing: the hostile payload survives byte for byte");
    eq(parsed.sections.size, 3, "framing: the marker inside a payload does not invent a section");
    eq(parsed.sections.get("settings").text, "interval=15\n", "framing: the section after the hostile one is intact");
  }
  const arabic = frame("meta", 0, `state_root=${STATE_ROOT}\nmanager=KernelSU\n`) + frame("qos", 0, "الوضع=عام\n");
  const arabicParsed = parseBundle(arabic);
  check(arabicParsed.ok && arabicParsed.sections.get("qos").text === "الوضع=عام\n",
    "framing: a UTF-8 payload is sliced by bytes, not characters");
  const truncated = parseBundle(frame("meta", 0, "manager=KernelSU\n").slice(0, -6));
  eq(truncated.ok, false, "framing: a truncated bundle is rejected rather than half-read");
}

delete globalThis.ksu;
rmSync(work, { recursive: true, force: true });

console.log(`\n${passed} passed, ${failed} failed`);
process.exit(failed === 0 ? 0 : 1);
