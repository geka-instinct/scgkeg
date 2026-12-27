/* SCGKEG WebUI API client
 * Author: GEKA (@GEKA_EP)
 * Channel: https://t.me/SCGKEG
 *
 * Talks to the module scripts through the root manager's WebUI bridge.
 * The bridge is not one API: KernelSU returns {errno, stdout, stderr},
 * APatch/MMRL return {out, err, code}, and older ReSukiSU/APatch builds
 * return a bare stdout string. Every exec result is passed through
 * normalizeExecResult() before any parsing, and the bridge shape is
 * detected once per session by probeBridge() (return shape, call form,
 * argument order / errno convention, exit marker). A bridge whose shape
 * cannot be verified is reported as unknown and refused — a wrong-order
 * bridge that silently misreports failures is worse than one that fails
 * loudly.
 *
 * Two bridge behaviours shape everything else here: sync exec() blocks
 * the page's JavaScript while it runs, and exec() runs in a temporary
 * root shell that is destroyed when the command returns — so a daemon
 * started from the WebUI must use setsid (see startDetached()) and
 * persist its output to a file under the state root.
 */

const MODULE_ID = "scgkeg";
const MODULE_CANDIDATES = [
  `/data/adb/modules/${MODULE_ID}`,
  `/data/adb/modules_update/${MODULE_ID}`
];

// State roots per root manager, in the order the shell side prefers them.
// The shell-side default is the KernelSU root; C-C1 owns resolving it on
// the shell side, and the JS side mirrors the same candidates here so the
// log tail (and any future file read) follows the detected manager instead
// of the hardcoded KernelSU path.
const STATE_ROOT_CANDIDATES = [
  "/data/adb/ksu/scgkeg",     // KernelSU (also the shell-side default)
  "/data/adb/ap/scgkeg",      // APatch
  "/data/adb/magisk/scgkeg"   // Magisk
];

const MANAGER_DIRS = [
  { dir: "/data/adb/ksu", name: "ksu", label: "KernelSU" },
  { dir: "/data/adb/ap", name: "ap", label: "APatch" },
  { dir: "/data/adb/magisk", name: "magisk", label: "Magisk" }
];

// Per-command timeouts (audit 14.4): a status read must answer quickly,
// while doctor, proof and a diagnostic export legitimately take longer.
// A timeout is a "still running" state, never an error that implies the
// command failed — see run().
const TIMEOUT_STATUS_MS = 60000;
const TIMEOUT_DOCTOR_MS = 120000;
const TIMEOUT_DIAG_MS = 180000;
// One root call answers every startup read. Its own budget is far below the
// sum of the per-call timeouts it replaces (each read used to get 60s), and
// the aggregator inside it caps each read separately.
const BOOTSTRAP_TIMEOUT_MS = 25000;

let moduleDir = null;
let bridgeInfo = null;
let managerLabel = null;
let stateRoot = null;
let activeExecCalls = 0;
// The raw return shape the last callback delivered ("kernelsu-object" for
// the (errno, stdout, stderr) triple, else the sync-style shape). Read by
// probeBridge() right after its own probe call, while it is still fresh.
let callbackRawShape = "unknown";

function bridge() {
  const ksu = globalThis.ksu;
  if (!ksu || typeof ksu.exec !== "function") return null;
  return ksu;
}

/* Normalise a bridge exec result to the KernelSU shape
 * {stdout, stderr, errno} (plus timedOut when set by the caller).
 *   string           -> {stdout: <string>, stderr: "", errno: 0}
 *   {out, err, code} -> {stdout: out, stderr: err, errno: code}
 *   {stdout, stderr, errno} -> unchanged (values coerced, defaults filled)
 * Anything else (null, a number, an object with neither stdout nor out)
 * is an error, never a silent success: errno 1 with the reason in stderr.
 */
/* ---- the words this client throws ---------------------------------------
 * api.js reports its own failures, so it cannot assume the dictionary has
 * loaded: these messages exist for the case where something is broken. Each
 * one carries the English text it will use when no translator is installed
 * or the key is missing, so the notice always renders something true. ui.js
 * installs the translator once at load; anything else using this client
 * (the node harness, a bare page) keeps the English.
 */
let translator = null;

export function setTranslator(fn) {
  translator = typeof fn === "function" ? fn : null;
}

function say(key, english, params) {
  if (translator) {
    try {
      const text = translator(key, params);
      if (text && text !== key) return text;
    } catch (_) { /* the dictionary itself is what failed: use the English */ }
  }
  if (!params) return english;
  return english.replace(/\{(\w+)\}/g, (whole, name) =>
    Object.prototype.hasOwnProperty.call(params, name) ? String(params[name]) : whole);
}

export function normalizeExecResult(result) {
  if (result === null || result === undefined) {
    return { stdout: "", stderr: "The WebUI bridge returned no result.", errno: 1 };
  }
  if (typeof result === "string" || typeof result === "number" || typeof result === "boolean") {
    // Bare-string bridge (older ReSukiSU / APatch): stdout only, no exit
    // code travels with it. The sync path still gets the exit code from
    // its __SCGKEG_EXIT__ marker, so this errno 0 is only the "the bridge
    // itself did not report a failure" convention, not a command verdict.
    return { stdout: String(result), stderr: "", errno: 0 };
  }
  if (typeof result === "object") {
    if (result.timedOut) {
      return { stdout: "", stderr: "", errno: 1, timedOut: true };
    }
    const asText = value => (typeof value === "string" || typeof value === "number") ? String(value) : null;
    if (result.stdout !== undefined) {
      const stdout = asText(result.stdout);
      const stderr = result.stderr == null ? "" : asText(result.stderr);
      if (stdout === null || stderr === null) {
        return { stdout: "", stderr: "The WebUI bridge returned an unrecognised result shape.", errno: 1 };
      }
      return { stdout, stderr, errno: result.errno == null ? 0 : (Number(result.errno) || 0) };
    }
    if (result.out !== undefined) {
      const stdout = asText(result.out);
      const stderr = result.err == null ? "" : asText(result.err);
      if (stdout === null || stderr === null) {
        return { stdout: "", stderr: "The WebUI bridge returned an unrecognised result shape.", errno: 1 };
      }
      return { stdout, stderr, errno: result.code == null ? 0 : (Number(result.code) || 0) };
    }
  }
  return { stdout: "", stderr: "The WebUI bridge returned an unrecognised result shape.", errno: 1 };
}

// The raw return shape of one sync exec call, for the probe report only:
// "string" (bare stdout), "kernelsu-object" ({stdout,...}),
// "apatch-object" ({out,...}) or "unknown".
function rawReturnShape(result) {
  if (typeof result === "string") return "string";
  if (result && typeof result === "object") {
    if (typeof result.stdout === "string" || typeof result.stdout === "number") return "kernelsu-object";
    if (typeof result.out === "string" || typeof result.out === "number") return "apatch-object";
  }
  return "unknown";
}

function callbackExec(command, timeoutMs) {
  const ksu = bridge();
  return new Promise(resolve => {
    const name = `__scgkeg_cb_${Date.now()}_${Math.floor(Math.random() * 1e6)}`;
    let settled = false;
    let timer = null;
    const finish = result => {
      if (settled) return;
      settled = true;
      if (timer !== null) clearTimeout(timer);
      try { delete globalThis[name]; } catch (_) { /* ignore */ }
      resolve(result);
    };
    // KernelSU calls back as (errno, stdout, stderr). Some bridges call
    // back with a single result object instead — normalise that too.
    // stdout/stderr are coerced to strings: a wrong-order bridge passes
    // the exit code where stdout belongs, and that must not crash the
    // probe (it must be detected as a wrong-order bridge instead).
    // The raw shape the callback delivered is recorded for the probe:
    // the (errno, stdout, stderr) triple is the KernelSU object
    // convention, a single object is shaped like the sync return.
    globalThis[name] = (first, stdout, stderr) => {
      if (first && typeof first === "object") {
        callbackRawShape = rawReturnShape(first);
        finish(normalizeExecResult(first));
        return;
      }
      callbackRawShape = "kernelsu-object";
      finish({
        errno: Number(first) || 0,
        stdout: stdout == null ? "" : String(stdout),
        stderr: stderr == null ? "" : String(stderr)
      });
    };
    timer = setTimeout(() => finish({ errno: 1, stdout: "", stderr: "", timedOut: true }), timeoutMs);
    try {
      ksu.exec(command, JSON.stringify({}), name);
    } catch (error) {
      finish({ errno: 127, stdout: "", stderr: String(error) });
    }
  });
}

// Exported for the node test harness (tests/webui_bridge_test.mjs).
export function syncExec(command) {
  const ksu = bridge();
  const marker = "__SCGKEG_EXIT__";
  let raw;
  try {
    raw = ksu.exec(`{ ${command} ; } 2>&1; echo "${marker}$?"`);
  } catch (error) {
    return { errno: 127, stdout: "", stderr: String(error) };
  }
  // Normalise BEFORE parsing: on an APatch/MMRL bridge the raw result is
  // an object, and String() of it would be "[object Object]" — the marker
  // regex would then fail and errno would wrongly default to 0.
  const result = normalizeExecResult(raw);
  const match = result.stdout.match(new RegExp(`${marker}(\\d+)\\s*$`));
  if (!match) {
    // A missing marker means "unknown bridge", never success: errno must
    // not default to 0 on a failed parse — a failed command would look
    // successful and a truncating bridge would look healthy.
    return { errno: 1, stdout: result.stdout, stderr: "The WebUI bridge returned output without an exit marker (unknown bridge shape).", unknownBridge: true };
  }
  const errno = Number(match[1]);
  const stdout = result.stdout.slice(0, match.index);
  return { errno, stdout, stderr: errno === 0 ? result.stderr : (result.stderr || stdout) };
}

// The probe command exits 3 inside a subshell, so the exit code travels
// with the result while the wrapping shell survives to print the sync
// exit marker. (A bare `echo scgkeg; exit 3` would kill the shell before
// the marker echo runs, and the sync probe would always report "unknown".)
const PROBE_COMMAND = "(echo scgkeg; exit 3)";

/* Runtime bridge probe, cached for the session. Detects, in order:
 *   1. the raw sync return shape (string vs object, which keys),
 *   2. the callback form AND its argument order / errno convention —
 *      the probe must come back as errno 3 with "scgkeg" in stdout. A
 *      bridge that answers with the right text but the wrong errno is a
 *      wrong-order bridge: untrusted, not "working" (audit 14.2),
 *   3. the sync form and its exit marker, verified on the probe call
 *      too — a missing marker means "unknown bridge", not success
 *      (audit 14.3).
 * The result is {ok, manager, callForm, returnShape, detail}. When the
 * bridge cannot be verified, ok is false and execRaw() refuses to run
 * commands rather than risk misreporting failures. The shell/CLI keeps
 * working in that case (gate G16).
 */
export async function probeBridge() {
  if (bridgeInfo) return bridgeInfo;
  const ksu = bridge();
  if (!ksu) {
    bridgeInfo = {
      ok: false, manager: "none", callForm: "none", returnShape: "none",
      detail: say("bridge.missing", "No WebUI bridge found (window.ksu is missing). Open this page from the manager's WebUI button; the shell/CLI still works.")
    };
    return bridgeInfo;
  }
  let returnShape = "unknown";
  try {
    const raw = ksu.exec("echo scgkeg");
    returnShape = rawReturnShape(raw);
    if (returnShape !== "unknown" && !normalizeExecResult(raw).stdout.includes("scgkeg")) returnShape = "unknown";
  } catch (_) { /* the sync form is unavailable; the callback probe decides */ }
  let callForm = "unknown";
  const cb = await callbackExec(PROBE_COMMAND, 1500);
  if (cb && !cb.timedOut && cb.stdout.includes("scgkeg") && cb.errno === 3) {
    callForm = "callback";
    // The callback's own raw shape is the authoritative one for the
    // report: on KernelSU the sync call returns a bare string, while the
    // callback delivers the {errno, stdout, stderr} object.
    if (callbackRawShape !== "unknown") returnShape = callbackRawShape;
  } else if (cb && !cb.timedOut && cb.stdout.includes("scgkeg")) {
    callForm = "callback-wrong-order";
  }
  let syncVerified = false;
  const sync = syncExec(PROBE_COMMAND);
  if (!sync.unknownBridge && sync.stdout.includes("scgkeg") && sync.errno === 3) {
    syncVerified = true;
    if (callForm === "unknown") callForm = "sync";
  }
  if (callForm === "callback" || (callForm === "sync" && syncVerified)) {
    bridgeInfo = { ok: true, manager: "unknown", callForm, returnShape, detail: "" };
  } else {
    bridgeInfo = {
      ok: false, manager: "unknown", callForm, returnShape,
      detail: say("bridge.unknown", "Unknown WebUI bridge (call form: {callForm}, return shape: {returnShape}). The bridge answered but its exit-code convention could not be verified, so the WebUI refuses to run commands rather than risk misreporting failures. The shell/CLI still works.", { callForm, returnShape })
    };
  }
  return bridgeInfo;
}

// Test / re-probe hook: forget the cached probe, manager, state root and
// module dir so the next call re-detects the bridge from scratch.
export function resetBridgeState() {
  bridgeInfo = null;
  managerLabel = null;
  stateRoot = null;
  moduleDir = null;
  callbackRawShape = "unknown";
}

export function getBridgeInfo() {
  return bridgeInfo;
}

/* Which root manager is this device running under? The manager's own
 * directory is the evidence; the bridge return shape is only the fallback
 * when no directory answers. KernelSU-Next / SukiSU share /data/adb/ksu
 * and the KernelSU object shape, so they report as "KernelSU" — they
 * cannot be told apart by path or bridge shape.
 */
async function detectManager() {
  if (managerLabel) return managerLabel;
  const info = await probeBridge();
  let dirs = "";
  try {
    const probe = MANAGER_DIRS.map(m => `test -d ${m.dir} && echo ${m.name}`).join("; ");
    const result = await execRaw(probe);
    dirs = result.stdout || "";
  } catch (_) { /* no directory evidence; fall back to the bridge shape */ }
  const has = name => dirs.split(/\r?\n/).map(line => line.trim()).includes(name);
  if (has("ap") && (info.returnShape === "apatch-object" || info.returnShape === "string")) managerLabel = "APatch";
  else if (has("ksu")) managerLabel = "KernelSU";
  else if (has("ap")) managerLabel = "APatch";
  else if (has("magisk")) managerLabel = "Magisk";
  else if (info.returnShape === "apatch-object") managerLabel = "APatch / MMRL (inferred from bridge shape)";
  else if (info.returnShape === "string") managerLabel = "ReSukiSU / older APatch (inferred from bridge shape)";
  else if (info.returnShape === "kernelsu-object") managerLabel = "KernelSU-compatible";
  else managerLabel = "unknown";
  return managerLabel;
}

/* Resolve the module's state root the same way the shell side does: try
 * each manager's candidate and take the first whose service log exists.
 * When no log exists yet (fresh install, supervisor not started), fall
 * back to the detected manager's conventional root — the KernelSU root
 * for the reference device, which is the path the old code hardcoded.
 */
export async function resolveStateRoot() {
  if (stateRoot) return stateRoot;
  const manager = await detectManager();
  const preferred = manager === "APatch" ? "/data/adb/ap/scgkeg" : manager === "Magisk" ? "/data/adb/magisk/scgkeg" : "/data/adb/ksu/scgkeg";
  const ordered = [...STATE_ROOT_CANDIDATES].sort((a, b) => (a === preferred ? -1 : b === preferred ? 1 : 0));
  for (const root of ordered) {
    try {
      const result = await execRaw(`test -f ${shellQuote(`${root}/log/service.log`)} && echo ok`);
      if (result.stdout.trim() === "ok") { stateRoot = root; return stateRoot; }
    } catch (_) { /* try the next candidate */ }
  }
  stateRoot = preferred;
  return stateRoot;
}

export function bridgeBusy() {
  return activeExecCalls > 0;
}

export async function execRaw(command, timeoutMs = TIMEOUT_STATUS_MS) {
  activeExecCalls++;
  try {
    const info = await probeBridge();
    if (!info.ok) throw new Error(info.detail);
    if (info.callForm === "callback") return await callbackExec(command, timeoutMs);
    return syncExec(command);
  } finally {
    activeExecCalls--;
  }
}

function shellQuote(value) {
  return `'${String(value).replaceAll("'", `'\\''`)}'`;
}

async function resolveModuleDir() {
  if (moduleDir) return moduleDir;
  for (const candidate of MODULE_CANDIDATES) {
    const result = await execRaw(`test -f ${shellQuote(`${candidate}/module.prop`)} && echo ok`);
    if (result.timedOut) {
      const error = new Error(say("api.noAnswer", "The WebUI bridge did not answer in time."));
      error.timedOut = true;
      throw error;
    }
    if (result.stdout.trim() === "ok") {
      moduleDir = candidate;
      return moduleDir;
    }
  }
  throw new Error(say("api.filesMissing", "SCGKEG module files were not found on this device."));
}

// Two allowlists guard a script: this one, and the one inside webui_job.sh,
// which is the authoritative check for a detached job. They are deliberately
// not the same set: webui_job.sh does not carry discovery.sh, connectivity.sh
// or quotas.sh, so the state reads that need those go through the bridge
// directly (runStatus) and never through a job.
const ALLOWED_SCRIPTS = new Set(["hotspot.sh", "qos_engine.sh", "device_manager.sh", "timers.sh", "proof.sh", "offload.sh", "analytics.sh", "database.sh", "doctor.sh", "diag_export.sh", "webui_job.sh", "quotas.sh", "discovery.sh", "connectivity.sh", "datapath_probe.sh", "portal.sh", "groups.sh", "audit.sh", "schedules.sh", "schedule_tick.sh", "reports.sh", "transfer.sh", "coverage.sh", "fairshare.sh", "backup.sh"]);

export async function run(scriptName, args = [], timeoutMs = TIMEOUT_STATUS_MS) {
  const dir = await resolveModuleDir();
  if (!ALLOWED_SCRIPTS.has(scriptName)) throw new Error(say("api.scriptNotAllowed", "Unsupported backend script."));
  const command = ["/system/bin/sh", shellQuote(`${dir}/scripts/${scriptName}`), ...args.map(shellQuote)].join(" ");
  const result = await execRaw(command, timeoutMs);
  if (result.timedOut) {
    const error = new Error(say("api.stillRunning", "The command is still running on the device (no answer within {seconds}s). It may still complete — check the status again instead of re-applying.", { seconds: Math.round(timeoutMs / 1000) }));
    error.timedOut = true;
    throw error;
  }
  if (result.errno !== 0) {
    throw new Error((result.stderr || result.stdout || say("api.commandFailed", "Backend command failed ({errno}).", { errno: result.errno })).trim());
  }
  return result.stdout;
}

/* Same call path as run(), but the exit code is data rather than a failure.
 * Five backend commands answer with the exit code and print nothing on the
 * other branch (offload restart-needed, quotas active-rate and base-rate,
 * hotspot gateway, and quotas usage for a MAC with no quota). Wrapping them
 * in run() would either throw on a normal state or hand the page an empty
 * string it would render as blank. This returns both, so the page can say
 * "unknown" or "no" instead of showing nothing.
 */
export async function runStatus(scriptName, args = [], timeoutMs = TIMEOUT_STATUS_MS) {
  const dir = await resolveModuleDir();
  if (!ALLOWED_SCRIPTS.has(scriptName)) throw new Error(say("api.scriptNotAllowed", "Unsupported backend script."));
  const command = ["/system/bin/sh", shellQuote(`${dir}/scripts/${scriptName}`), ...args.map(shellQuote)].join(" ");
  const result = await execRaw(command, timeoutMs);
  if (result.timedOut) {
    const error = new Error(say("api.stillRunningShort", "The command is still running on the device (no answer within {seconds}s).", { seconds: Math.round(timeoutMs / 1000) }));
    error.timedOut = true;
    throw error;
  }
  return {
    ok: result.errno === 0,
    code: result.errno,
    stdout: result.stdout,
    stderr: result.stderr
  };
}

export function parseJobStatus(text) {
    const lines = String(text || "").split(/\r?\n/);
    const head = (lines[0] || "").split("|");
    const status = head[0] || "unknown";
    const code = Number(head[1] || "0") || 0;
    return {status, code, output: lines.slice(1).join("\n").trim()};
}

/* Start an allowlisted backend script detached from the bridge's
 * temporary root shell: exec() runs in a shell that is destroyed when the
 * command returns, so a naive `cmd &` dies with it. setsid() puts the
 * child in a new session (nohup alone does not detach it from the dying
 * shell) and its output goes to a file under the state root for the WebUI
 * to read back. Returns {id, log}. This is the primitive the async job
 * runner (PR #4's webui_job.sh) will use at rebase time; no button calls
 * it yet.
 */
export async function startDetached(scriptName, args = []) {
  if (!ALLOWED_SCRIPTS.has(scriptName)) throw new Error(say("api.scriptNotAllowed", "Unsupported backend script."));
  const dir = await resolveModuleDir();
  const root = await resolveStateRoot();
  const id = `w${Date.now().toString(36)}${Math.floor(Math.random() * 0xffffff).toString(36)}`;
  const log = `${root}/log/webui-${id}.log`;
  const command = `setsid /system/bin/sh ${shellQuote(`${dir}/scripts/${scriptName}`)} ${args.map(shellQuote).join(" ")} >${shellQuote(log)} 2>&1 < /dev/null & echo ${id}`;
  const result = await execRaw(command);
  if (result.timedOut) {
    const error = new Error(say("api.detachedTimeout", "The detached start did not answer in time."));
    error.timedOut = true;
    throw error;
  }
  if (result.errno !== 0) {
    throw new Error((result.stderr || result.stdout || say("api.detachedFailed", "Detached start failed ({errno}).", { errno: result.errno })).trim());
  }
  return { id, log };
}

export function assertRate(rate) {
  const value = String(rate ?? "").trim();
  if (!/^[0-9]+(\.[0-9]+)?[kKmM]?$/.test(value)) throw new Error(say("api.rate", "Rate must look like 512, 512k or 1.5M."));
  return value;
}

export function assertDuration(text) {
  const value = String(text ?? "").trim();
  if (!/^[0-9]+[smhdSMHD]?$/.test(value)) throw new Error(say("api.duration", "Duration must look like 30m, 2h or 1d."));
  return value;
}

export function assertIPv4(ip) {
  const value = String(ip ?? "").trim();
  if (!/^[0-9]{1,3}(\.[0-9]{1,3}){3}$/.test(value)) throw new Error(say("api.ipv4", "A valid IPv4 address is required."));
  if (value.split(".").some(octet => Number(octet) > 255)) throw new Error(say("api.ipv4Octet", "IPv4 address has an invalid octet."));
  return value;
}

// The quota helpers take a direction word, not a rate: only these two exist.
export function assertDirection(value) {
  const text = String(value ?? "").trim().toLowerCase();
  if (text !== "down" && text !== "up") throw new Error(say("api.direction", "Direction must be down or up."));
  return text;
}

export function assertInterface(iface) {
  const value = String(iface ?? "").trim();
  if (value && !/^[A-Za-z0-9_.:-]+$/.test(value)) throw new Error(say("api.interface", "Invalid interface name."));
  return value;
}

export function assertMAC(mac) {
  const value = String(mac ?? "").trim().toLowerCase();
  if (!/^([0-9a-f]{2}:){5}[0-9a-f]{2}$/.test(value)) throw new Error(say("api.mac", "A MAC address like aa:bb:cc:dd:ee:01 is required."));
  return value;
}

export function assertGroupName(name) {
  const value = String(name ?? "").trim();
  if (!/^[A-Za-z0-9_-]{1,24}$/.test(value)) throw new Error(say("api.groupName", "A group name is 1-24 letters, digits, dash or underscore."));
  return value;
}

export function assertBytes(bytes) {
  const value = String(bytes ?? "").trim();
  if (!/^[0-9]+$/.test(value)) throw new Error(say("api.bytes", "Bytes must be a whole number (0 = unlimited)."));
  return value;
}

export function assertPeriod(period) {
  const value = String(period ?? "").trim();
  if (!["daily", "weekly", "monthly"].includes(value)) throw new Error(say("api.period", "Period must be daily, weekly or monthly."));
  return value;
}

export function parseRecords(text) {
  const body = String(text || "").trim();
  return body ? body.split(/\r?\n/).filter(Boolean).map(line => line.split("|")) : [];
}

function parseKeyValues(text) {
  const out = {};
  String(text || "").split(/\r?\n/).forEach(line => {
    const index = line.indexOf("=");
    if (index > 0) out[line.slice(0, index)] = line.slice(index + 1);
  });
  return out;
}

/* ---- startup bundle ------------------------------------------------------
 * A cold load used to issue one root exec per read, sixteen of them on the
 * reference device, and every exec is a fresh su that blocks the page's
 * JavaScript while it runs: that is the long hang when the WebUI opens.
 * startup() asks the bridge once and webui_status.sh answers every startup
 * read inside that one call. Each read below takes its section from the
 * bundle exactly once and falls back to its own exec on every later refresh,
 * so the steady state is unchanged.
 *
 * The framing is length-prefixed: "@@S <name> <status> <bytes>\n" followed by
 * exactly that many bytes of payload. The count is what makes a payload that
 * happens to contain the marker text harmless, and it is why the parse slices
 * bytes rather than characters: the payloads are UTF-8 and the dictionary is
 * Arabic.
 *
 * Failure isolation is the design constraint. A section carries its own exit
 * status, so a read that failed in the bundle throws here exactly as the
 * per-call path would and only that panel degrades. If the bundle never
 * arrives, no section is stored and every read does what it did before.
 */
const SECTION_PREFIX = "@@S ";
const NO_MODULE_MARKER = "@@SCGKEG_NO_MODULE";

let startupSections = null;
let startupSettings = null;

/* Parse the bundle. Returns {ok:true, sections} or {ok:false, reason}; never
 * throws, because a malformed bundle must cost the page its shortcut, not its
 * first paint. */
export function parseBundle(text) {
  const bytes = new TextEncoder().encode(String(text || ""));
  const decoder = new TextDecoder();
  const sections = new Map();
  let pos = 0;
  while (pos < bytes.length) {
    if (bytes[pos] === 0x0a) { pos += 1; continue; }
    const end = bytes.indexOf(0x0a, pos);
    if (end < 0) return { ok: false, reason: "truncated section header" };
    const header = decoder.decode(bytes.slice(pos, end));
    pos = end + 1;
    if (!header.startsWith(SECTION_PREFIX)) return { ok: false, reason: `unexpected line: ${header.slice(0, 40)}` };
    const parts = header.slice(SECTION_PREFIX.length).split(" ");
    if (parts.length !== 3) return { ok: false, reason: "malformed section header" };
    const [name, statusText, lengthText] = parts;
    const status = Number(statusText);
    const length = Number(lengthText);
    if (!Number.isInteger(status) || !Number.isInteger(length) || length < 0) {
      return { ok: false, reason: "malformed section header" };
    }
    if (pos + length > bytes.length) return { ok: false, reason: `truncated payload for ${name}` };
    const payload = decoder.decode(bytes.slice(pos, pos + length));
    pos += length;
    if (bytes[pos] === 0x0a) pos += 1;
    sections.set(name, { status, text: payload });
  }
  if (!sections.has("meta")) return { ok: false, reason: "no meta section" };
  return { ok: true, sections };
}

function takeSection(name) {
  if (!startupSections) return null;
  const section = startupSections.get(name);
  if (!section) return null;
  startupSections.delete(name);
  return section;
}

// Mirrors run(): a non-zero section status is a failure, thrown with the same
// message the per-call path would have produced.
function takeRun(name) {
  const section = takeSection(name);
  if (!section) return null;
  if (section.status !== 0) {
    // The script's own message is data, not the page's words: it travels
    // verbatim as the technical detail. The sentence the page puts around it
    // is the page's and lives in the dictionary, because api.js has no
    // translator (and must not grow one).
    const detail = String(section.text || "").trim();
    const error = new Error(detail || `exit ${section.status}`);
    error.errno = section.status;
    error.section = name;
    error.sectionReadFailed = true;
    error.detail = detail;
    throw error;
  }
  return section.text;
}

// Mirrors runStatus(): the exit code is data, not a failure.
function takeRunStatus(name) {
  const section = takeSection(name);
  if (!section) return null;
  return {
    ok: section.status === 0,
    code: section.status,
    stdout: section.text,
    stderr: section.status === 0 ? "" : section.text
  };
}

/* Fetch the whole startup set in one root exec. Best effort by design: on any
 * failure it returns {ok:false, reason} and every read falls back to its own
 * exec, which is the page's behavior before this existed. Never throws. */
export async function startup() {
  startupSections = null;
  startupSettings = null;
  if (!bridge()) return { ok: false, reason: "no bridge" };
  const candidates = MODULE_CANDIDATES.map(shellQuote).join(" ");
  const command = `for d in ${candidates}; do if [ -f "$d/module.prop" ]; then /system/bin/sh "$d/scripts/webui_status.sh"; exit $?; fi; done; echo "${NO_MODULE_MARKER}"; exit 3`;
  let result;
  try {
    result = await execRaw(command, BOOTSTRAP_TIMEOUT_MS);
  } catch (error) {
    return { ok: false, reason: error.message };
  }
  if (String(result.stdout || "").includes(NO_MODULE_MARKER)) {
    return { ok: false, reason: "SCGKEG module files were not found on this device.", code: "no-module" };
  }
  const parsed = parseBundle(result.stdout);
  if (!parsed.ok) return { ok: false, reason: parsed.reason };
  const meta = parseKeyValues(parsed.sections.get("meta").text);
  if (meta.module_dir) moduleDir = meta.module_dir;
  if (meta.state_root) stateRoot = meta.state_root;
  if (meta.manager) managerLabel = meta.manager;
  const settings = parsed.sections.get("settings");
  if (settings) {
    startupSettings = parseKeyValues(settings.text);
    parsed.sections.delete("settings");
  }
  startupSections = parsed.sections;
  return { ok: true, manager: meta.manager || "unknown", sections: [...parsed.sections.keys()] };
}

export const api = {
  // Fill the section cache with one root exec; every read below consumes its
  // own section once and then goes back to issuing its own command.
  async startup() {
    return startup();
  },
  async capabilities() {
    const bundled = takeRun("capabilities");
    return parseKeyValues(bundled !== null ? bundled : await run("qos_engine.sh", ["capabilities"]));
  },
  // The supervisor reconciles the interface every cycle and caches it in
  // run/active_iface. Reading that file is one `cat`; a full detect re-runs
  // the whole evidence scan (several `iw` and `ip route table all` calls)
  // and does not belong on every refresh. Detect is the cold-start fallback.
  async interfaceName() {
    const bundled = takeSection("iface");
    if (bundled) return bundled.status === 0 ? bundled.text.trim() : "";
    try {
      const cached = (await run("hotspot.sh", ["active"])).trim();
      if (cached) return cached;
    } catch (_) { /* fall through to a full detect */ }
    try { return (await run("hotspot.sh", ["detect"])).trim(); } catch (_) { return ""; }
  },
  // The gate's state, the devices it has let through, and the clients held at
  // the gate that never pressed the button. webui_status.sh builds all three
  // into one section, so the first read after a page load costs nothing extra;
  // the section is spent by that read and the same call issues the three reads
  // itself afterwards (the Refresh button, and every tick of the panel).
  async portal() {
    const bundled = takeSection("portal");
    if (bundled) {
      const lines = String(bundled.text || "").split(/\r?\n/).filter(Boolean);
      const strip = prefix => lines.filter(line => line.startsWith(prefix))
        .map(line => line.slice(prefix.length)).join("\n");
      return {
        ok: bundled.status === 0,
        detail: bundled.status === 0 ? "" : String(bundled.text || "").trim(),
        status: lines.find(line => !line.startsWith("client|") && !line.startsWith("pending|")) || "",
        list: strip("client|"),
        pending: strip("pending|")
      };
    }
    // No bundle (or the section is gone): the three reads on their own. A read
    // that fails does not hide the other two — the panel shows what came back
    // and puts the reason where the missing table would be.
    const out = { ok: true, detail: "", status: "", list: "", pending: "" };
    const grab = async (args, key) => {
      try { out[key] = String(await run("portal.sh", args) || ""); }
      catch (error) { out.ok = false; out.detail = error.message || String(error); }
    };
    await grab(["status"], "status");
    await grab(["list"], "list");
    await grab(["pending"], "pending");
    return out;
  },
  // Start a backend command in the background and return its job id
  // immediately; the command's own output is read later with jobStatus().
  // The start call itself is one mkdir plus a spawn, so the page never
  // freezes on it. The target script is allowlisted here and again by
  // webui_job.sh on the device.
  async startJob(scriptName, args = []) {
    if (!ALLOWED_SCRIPTS.has(scriptName) || scriptName === "webui_job.sh") {
      throw new Error(say("api.scriptNotAllowed", "Unsupported backend script."));
    }
    const id = `j${Date.now().toString(36)}${Math.floor(Math.random() * 0xffffff).toString(36)}`;
    return (await run("webui_job.sh", ["start", id, scriptName, ...args])).trim();
  },
  async jobStatus(id) {
    return run("webui_job.sh", ["status", id]);
  },
  async forgetJob(id) {
    try { await run("webui_job.sh", ["forget", id]); } catch (_) { /* already gone */ }
  },
  async hotspotStatus() {
    return run("hotspot.sh", ["status"]);
  },
  async qosStatus() {
    const bundled = takeRun("qos");
    return bundled !== null ? bundled : run("qos_engine.sh", ["status"]);
  },
  async applyGlobal(rate, iface = "") {
    const args = ["apply-global", assertRate(rate)];
    const validated = assertInterface(iface);
    if (validated) args.push(validated);
    return run("qos_engine.sh", args);
  },
  async applyGlobalFor(rate, duration) {
    return run("timers.sh", ["global", assertRate(rate), assertDuration(duration)]);
  },
  async applyDeviceFor(ip, rate, duration, action = "restore") {
    if (!["restore", "remove"].includes(action)) throw new Error(say("api.timerAction", "Unsupported timer action."));
    return run("timers.sh", ["device", assertIPv4(ip), assertRate(rate), assertDuration(duration), action]);
  },
  async softBlock(ip, duration = "") {
    const args = ["block", assertIPv4(ip)];
    if (String(duration).trim()) args.push(assertDuration(duration));
    return run("timers.sh", args);
  },
  async timers() {
    const bundled = takeRun("timers");
    return parseRecords(bundled !== null ? bundled : await run("timers.sh", ["list"]));
  },
  async proof(seconds = 10) {
    const n = Number(seconds);
    if (!Number.isInteger(n) || n < 3 || n > 50) throw new Error(say("api.seconds", "Seconds must be between 3 and 50."));
    // The measurement itself takes `n` seconds, so the bridge timeout is
    // the measurement plus a margin — a fixed 60 s would cut a 50 s proof
    // short on a slow bridge.
    return run("proof.sh", [String(n)], (n + 30) * 1000);
  },
  async offloadStatus() {
    return run("offload.sh", ["status"]);
  },
  async clearGlobal() {
    return run("qos_engine.sh", ["clear-global"]);
  },
  // Emergency cleanup (V2-N4): removes the module's own rules and the
  // policy files that describe them. Manual only, and long-running: the
  // dashboard button for it waits for PR #4's async job runner, so it
  // does not freeze the page the way a sync apply used to.
  async emergencyCleanup() {
    return run("qos_engine.sh", ["emergency-cleanup"]);
  },
  async applyGlobalUpload(rate, iface = "") {
    const args = ["apply-global-up", assertRate(rate)];
    const validated = assertInterface(iface);
    if (validated) args.push(validated);
    return run("qos_engine.sh", args);
  },
  async clearGlobalUpload() {
    return run("qos_engine.sh", ["clear-global-up"]);
  },
  async devices({ refresh = false } = {}) {
    if (refresh) await run("device_manager.sh", ["refresh"]);
    const bundled = refresh ? null : takeRun("devices");
    return parseRecords(bundled !== null ? bundled : await run("device_manager.sh", ["list"]));
  },
  async applyDevice(ip, rate, iface = "") {
    const args = ["apply", assertIPv4(ip), assertRate(rate)];
    const validated = assertInterface(iface);
    if (validated) args.push(validated);
    return run("device_manager.sh", args);
  },
  async removeDevice(ip) {
    return run("device_manager.sh", ["remove", assertIPv4(ip)]);
  },
  async clearDevices() {
    return run("device_manager.sh", ["clear"]);
  },
  async analyticsStatus() {
    return run("analytics.sh", ["status"]);
  },
  async analyticsHistory(format = "daily") {
    if (!["daily", "raw"].includes(format)) throw new Error(say("api.historyFormat", "Unsupported history format."));
    return run("analytics.sh", ["history", format]);
  },
  async quotas() {
    return parseRecords(await run("quotas.sh", ["list"]));
  },
  async quota(mac) {
    return parseRecords(await run("quotas.sh", ["get", assertMAC(mac)]));
  },
  // The audit trail, newest first. Read-only: it prints what the module
  // already recorded and never changes a limit.
  async auditTrail(lines = 50) {
    const count = Number(lines);
    if (!Number.isInteger(count) || count < 1 || count > 500) throw new Error(say("api.auditCount", "Invalid audit line count."));
    return runStatus("audit.sh", ["show", String(count)]);
  },
  // What the undo point holds, and taking it back. Both go through the
  // engine, so the restore and the reconcile are the same code the command
  // line uses.
  async undoInfo() {
    return runStatus("qos_engine.sh", ["undo-info"]);
  },
  async undoLast() {
    return run("qos_engine.sh", ["undo"]);
  },
  async groups() {
    return runStatus("groups.sh", ["list"]);
  },
  async groupRate(name) {
    return runStatus("groups.sh", ["rate", assertGroupName(name)]);
  },
  async groupMembers(name) {
    return runStatus("groups.sh", ["members", assertGroupName(name)]);
  },
  async createGroup(name) {
    return run("groups.sh", ["create", assertGroupName(name)]);
  },
  async deleteGroup(name) {
    return run("groups.sh", ["delete", assertGroupName(name)]);
  },
  async setGroupRate(name, rate) {
    return run("groups.sh", ["set-rate", assertGroupName(name), assertRate(rate)]);
  },
  async applyGroup(name) {
    return run("groups.sh", ["apply", assertGroupName(name)]);
  },
  async addGroupMember(name, mac) {
    return run("groups.sh", ["add", assertGroupName(name), assertMAC(mac)]);
  },
  async removeGroupMember(name, mac) {
    return run("groups.sh", ["remove", assertGroupName(name), assertMAC(mac)]);
  },
  async quotaUsage(mac) {
    return parseRecords(await run("quotas.sh", ["usage", assertMAC(mac)]));
  },
  async setQuota(mac, period, downBytes, upBytes, action, throttleKbps = "", cycleStartDay = "") {
    if (!["throttle", "soft-block"].includes(action)) throw new Error(say("api.quotaAction", "Quota action must be throttle or soft-block."));
    if (action === "throttle" && !String(throttleKbps).trim()) throw new Error(say("api.throttleRequired", "Throttle rate is required for the throttle action."));
    let day = 1;
    if (String(cycleStartDay).trim()) {
      day = Number(cycleStartDay);
      if (!Number.isInteger(day) || day < 1 || day > 31) throw new Error(say("api.cycleDay", "Cycle start day must be 1-31."));
    }
    const args = ["set", assertMAC(mac), assertPeriod(period), assertBytes(downBytes), assertBytes(upBytes), action,
      String(throttleKbps).trim() ? assertRate(throttleKbps) : "0", String(day)];
    return run("quotas.sh", args);
  },
  async grantQuota(mac, downBytes, upBytes) {
    return run("quotas.sh", ["grant", assertMAC(mac), assertBytes(downBytes), assertBytes(upBytes)]);
  },
  async clearQuota(mac) {
    return run("quotas.sh", ["clear", assertMAC(mac)]);
  },
  async sampleNow() {
    return run("analytics.sh", ["sample"]);
  },
  // Schedules: the records and which one is in force right now. Adding and
  // removing are state changes; reading is not.
  async schedules() {
    return runStatus("schedules.sh", ["list"]);
  },
  async scheduleActive() {
    return runStatus("schedules.sh", ["active"]);
  },
  async scheduleAdd(name, days, start, end, down, up) {
    return run("schedules.sh", ["add", String(name), String(days), String(start), String(end), String(down), String(up || "0")]);
  },
  async scheduleRemove(name) {
    return run("schedules.sh", ["remove", String(name)]);
  },
  async scheduleEnable(name) {
    return run("schedules.sh", ["enable", String(name)]);
  },
  async scheduleDisable(name) {
    return run("schedules.sh", ["disable", String(name)]);
  },
  async scheduleStatus() {
    return runStatus("schedule_tick.sh", ["status"]);
  },
  // The heaviest devices over a window. Read-only, straight from the
  // recorded per-device rows.
  async reportTop(days = 7, count = 10) {
    return runStatus("reports.sh", ["top", String(days), String(count)]);
  },
  // Carrying the setup off this phone. The bundle is written by the script,
  // so the page only reports the path it wrote; importing needs a file this
  // page has no way to receive.
  async transferExport() {
    return run("transfer.sh", ["export"]);
  },
  // What this device can enforce, one line per feature. Read-only.
  async coverage() {
    return runStatus("coverage.sh", []);
  },
  // Fair share: the plan, what is applied, and applying it. The plan is a
  // read; the apply changes every device's limit, so the page arms first.
  async fairsharePlan(rate) {
    return runStatus("fairshare.sh", ["plan", String(rate || "")]);
  },
  async fairshareStatus() {
    return runStatus("fairshare.sh", ["status"]);
  },
  async fairshareApply(rate) {
    return run("fairshare.sh", ["apply", String(rate || "")]);
  },
  async logs(lines = 200) {
    const count = Number(lines);
    if (!Number.isInteger(count) || count < 1 || count > 1000) throw new Error(say("api.logCount", "Invalid log line count."));
    // The log lives under the resolved state root, not a hardcoded
    // KernelSU path: on APatch/Magisk the old path silently showed
    // nothing.
    const root = await resolveStateRoot();
    const result = await execRaw(`tail -n ${count} ${shellQuote(`${root}/log/service.log`)} 2>/dev/null || true`);
    return result.stdout;
  },
  async exportDiagnostics() {
    return run("diag_export.sh", [], TIMEOUT_DIAG_MS);
  },
  async doctor() {
    const result = await execRaw(`/system/bin/sh ${shellQuote(`${await resolveModuleDir()}/scripts/doctor.sh`)} 2>&1 || true`, TIMEOUT_DOCTOR_MS);
    if (result.timedOut) {
      const error = new Error(say("api.doctorRunning", "Doctor is still running on the device (no answer within 120s). It may still complete — check again instead of re-running."));
      error.timedOut = true;
      throw error;
    }
    return result.stdout;
  },
  // The detected bridge/manager for the status display: which manager was
  // found and which bridge shape it speaks. Unknown manager ⇒ the WebUI
  // refuses its own features; the shell/CLI keeps working.
  async bridgeInfo() {
    const info = await probeBridge();
    if (!info.ok) return info;
    return { ...info, manager: await detectManager() };
  },
  async startDetached(scriptName, args = []) {
    return startDetached(scriptName, args);
  },
  // --- Structured reads the page shows as fields, not as raw dumps. ---
  // kernelState: what the kernel holds, per direction, and whether it can
  // honour the recorded rate. One line: "kept upload=in-place download=in-place".
  async kernelState(iface) {
    const bundled = takeRunStatus("kernel");
    if (bundled) return bundled;
    return runStatus("qos_engine.sh", ["kernel-state", assertInterface(iface)]);
  },
  async deviceCounters(iface) {
    return runStatus("qos_engine.sh", ["device-counters", assertInterface(iface)]);
  },
  async analyticsDevices() {
    return runStatus("analytics.sh", ["history", "devices"]);
  },
  // analytics.sh history devices-weekly takes an optional MAC and no day
  // count: the window is the retained per-device daily rows, already weekly.
  async analyticsDevicesWeekly() {
    return runStatus("analytics.sh", ["history", "devices-weekly"]);
  },
  async quotaList() {
    return runStatus("quotas.sh", ["list"]);
  },
  async quotaUsageRaw(mac) {
    return runStatus("quotas.sh", ["usage", assertMAC(mac)]);
  },
  async offloadRestartNeeded() {
    const bundled = takeRunStatus("offload");
    if (bundled) return bundled;
    return runStatus("offload.sh", ["restart-needed"]);
  },
  async hotspotClients() {
    return runStatus("hotspot.sh", ["list"]);
  },
  async hotspotGateway() {
    return runStatus("hotspot.sh", ["gateway"]);
  },
  async environment() {
    return runStatus("discovery.sh", ["show"]);
  },
  async connectivity() {
    const bundled = takeRunStatus("connectivity");
    if (bundled) return bundled;
    return runStatus("connectivity.sh", ["test"]);
  },
  // Reads the scripts have always offered and the page never asked for. Each
  // one only prints: none of these installs, clears or evaluates anything.
  async hotspotExplain() {
    return runStatus("hotspot.sh", ["explain"]);
  },
  async hotspotStatus() {
    return runStatus("hotspot.sh", ["status"]);
  },
  async deviceManagerStatus() {
    return runStatus("device_manager.sh", ["status"]);
  },
  // The maintenance card needs the real path so the command it hands over is
  // the one that runs on this device, not a path from a doc.
  async moduleDir() {
    return resolveModuleDir();
  },
  async datapathProbeReport() {
    return runStatus("datapath_probe.sh", ["show"]);
  },
  async quotaStatus(mac) {
    return runStatus("quotas.sh", ["status", assertMAC(mac)]);
  },
  async quotaActiveRate(mac, direction = "down") {
    return runStatus("quotas.sh", ["active-rate", assertMAC(mac), assertDirection(direction)]);
  },
  async quotaBaseRate(mac, direction = "down") {
    return runStatus("quotas.sh", ["base-rate", assertMAC(mac), assertDirection(direction)]);
  },
  async analyticsDeviceWeekly(mac) {
    return runStatus("analytics.sh", ["history", "devices-weekly", assertMAC(mac)]);
  },
  async backup() {
    return run("database.sh", ["backup"]);
  },
  async setSetting(key, value) {
    return run("database.sh", ["set", "settings", key, value]);
  },
  async getSetting(key) {
    if (startupSettings && Object.prototype.hasOwnProperty.call(startupSettings, key)) {
      const value = startupSettings[key];
      delete startupSettings[key];
      return String(value).trim();
    }
    try {
      return (await run("database.sh", ["get", "settings", key])).trim();
    } catch (_) {
      return "";
    }
  },

  // Backup: export writes one text file on the device, verify reads it back,
  // import restores it. The path is typed rather than browsed: this bridge
  // has no file picker, and pretending to have one would be worse.
  async backupExport(path) {
    return run("backup.sh", ["export", String(path)]);
  },
  async backupVerify(path) {
    return runStatus("backup.sh", ["verify", String(path)]);
  },
  async backupImport(path) {
    return run("backup.sh", ["import", String(path)]);
  },

};

export default api;
