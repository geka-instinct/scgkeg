/* SCGKEG WebUI API client
 * Author: GEKA (@GEKA_EP)
 * Channel: https://t.me/SCGKEG
 *
 * Talks to the module scripts through the KernelSU WebUI bridge. Two bridge
 * shapes exist in the wild: a callback form (exec(cmd, options, cb)) and a
 * synchronous form (exec(cmd) -> stdout). Both are supported; the shape is
 * detected once with a cheap probe, and the synchronous path wraps the command
 * so exit status and stderr still come back.
 */

const MODULE_ID = "scgkeg";
const MODULE_CANDIDATES = [
  `/data/adb/modules/${MODULE_ID}`,
  `/data/adb/modules_update/${MODULE_ID}`
];

let moduleDir = null;
let bridgeMode = null;

function bridge() {
  const ksu = globalThis.ksu;
  if (!ksu || typeof ksu.exec !== "function") return null;
  return ksu;
}

function callbackExec(command, timeoutMs) {
  const ksu = bridge();
  return new Promise(resolve => {
    const name = `__scgkeg_cb_${Date.now()}_${Math.floor(Math.random() * 1e6)}`;
    let settled = false;
    const finish = result => {
      if (settled) return;
      settled = true;
      try { delete globalThis[name]; } catch (_) { /* ignore */ }
      resolve(result);
    };
    globalThis[name] = (errno, stdout, stderr) =>
      finish({ errno: Number(errno) || 0, stdout: stdout || "", stderr: stderr || "" });
    setTimeout(() => finish(null), timeoutMs);
    try {
      ksu.exec(command, JSON.stringify({}), name);
    } catch (error) {
      finish({ errno: 127, stdout: "", stderr: String(error) });
    }
  });
}

function syncExec(command) {
  const ksu = bridge();
  const marker = "__SCGKEG_EXIT__";
  let raw;
  try {
    raw = String(ksu.exec(`{ ${command} ; } 2>&1; echo "${marker}$?"`) ?? "");
  } catch (error) {
    return { errno: 127, stdout: "", stderr: String(error) };
  }
  const match = raw.match(new RegExp(`${marker}(\\d+)\\s*$`));
  const errno = match ? Number(match[1]) : 0;
  const stdout = match ? raw.slice(0, match.index) : raw;
  return { errno, stdout, stderr: errno === 0 ? "" : stdout };
}

async function detectMode() {
  if (bridgeMode) return bridgeMode;
  if (!bridge()) throw new Error("KernelSU WebUI bridge is unavailable. Open this page from KernelSU Manager.");
  const probe = await callbackExec("echo scgkeg", 1500);
  bridgeMode = probe && probe.stdout.includes("scgkeg") ? "callback" : "sync";
  return bridgeMode;
}

async function execRaw(command) {
  const mode = await detectMode();
  if (mode === "callback") {
    const result = await callbackExec(command, 60000);
    return result || { errno: 1, stdout: "", stderr: "The WebUI bridge did not answer in time." };
  }
  return syncExec(command);
}

function shellQuote(value) {
  return `'${String(value).replaceAll("'", `'\\''`)}'`;
}

async function resolveModuleDir() {
  if (moduleDir) return moduleDir;
  for (const candidate of MODULE_CANDIDATES) {
    const result = await execRaw(`test -f ${shellQuote(`${candidate}/module.prop`)} && echo ok`);
    if (result.stdout.trim() === "ok") {
      moduleDir = candidate;
      return moduleDir;
    }
  }
  throw new Error("SCGKEG module files were not found on this device.");
}

// The allowlist is checked here and again by webui_job.sh on the device;
// the server-side check is the authoritative one.
const ALLOWED_SCRIPTS = new Set(["hotspot.sh", "qos_engine.sh", "device_manager.sh", "timers.sh", "proof.sh", "offload.sh", "analytics.sh", "database.sh", "doctor.sh", "diag_export.sh", "webui_job.sh", "quotas.sh"]);

async function run(scriptName, args = []) {
  const dir = await resolveModuleDir();
  if (!ALLOWED_SCRIPTS.has(scriptName)) throw new Error("Unsupported backend script.");
  const command = ["/system/bin/sh", shellQuote(`${dir}/scripts/${scriptName}`), ...args.map(shellQuote)].join(" ");
  const result = await execRaw(command);
  if (result.errno !== 0) {
    throw new Error((result.stderr || result.stdout || `Backend command failed (${result.errno}).`).trim());
  }
  return result.stdout;
}

export function parseJobStatus(text) {
  const lines = String(text || "").split(/\r?\n/);
  const head = (lines[0] || "").split("|");
  const status = head[0] || "unknown";
  const code = Number(head[1] || "0") || 0;
  return { status, code, output: lines.slice(1).join("\n").trim() };
}

export function assertRate(rate) {
  const value = String(rate ?? "").trim();
  if (!/^[0-9]+(\.[0-9]+)?[kKmM]?$/.test(value)) throw new Error("Rate must look like 512, 512k or 1.5M.");
  return value;
}

export function assertDuration(text) {
  const value = String(text ?? "").trim();
  if (!/^[0-9]+[smhdSMHD]?$/.test(value)) throw new Error("Duration must look like 30m, 2h or 1d.");
  return value;
}

export function assertIPv4(ip) {
  const value = String(ip ?? "").trim();
  if (!/^[0-9]{1,3}(\.[0-9]{1,3}){3}$/.test(value)) throw new Error("A valid IPv4 address is required.");
  if (value.split(".").some(octet => Number(octet) > 255)) throw new Error("IPv4 address has an invalid octet.");
  return value;
}

export function assertInterface(iface) {
  const value = String(iface ?? "").trim();
  if (value && !/^[A-Za-z0-9_.:-]+$/.test(value)) throw new Error("Invalid interface name.");
  return value;
}

export function assertMAC(mac) {
  const value = String(mac ?? "").trim().toLowerCase();
  if (!/^([0-9a-f]{2}:){5}[0-9a-f]{2}$/.test(value)) throw new Error("A MAC address like aa:bb:cc:dd:ee:01 is required.");
  return value;
}

export function assertBytes(bytes) {
  const value = String(bytes ?? "").trim();
  if (!/^[0-9]+$/.test(value)) throw new Error("Bytes must be a whole number (0 = unlimited).");
  return value;
}

export function assertPeriod(period) {
  const value = String(period ?? "").trim();
  if (!["daily", "weekly", "monthly"].includes(value)) throw new Error("Period must be daily, weekly or monthly.");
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

export const api = {
  async capabilities() {
    return parseKeyValues(await run("qos_engine.sh", ["capabilities"]));
  },
  // The supervisor reconciles the interface every cycle and caches it in
  // run/active_iface. Reading that file is one `cat`; a full detect re-runs
  // the whole evidence scan (several `iw` and `ip route table all` calls)
  // and does not belong on every refresh. Detect is the cold-start fallback.
  async interfaceName() {
    try {
      const cached = (await run("hotspot.sh", ["active"])).trim();
      if (cached) return cached;
    } catch (_) { /* fall through to a full detect */ }
    try { return (await run("hotspot.sh", ["detect"])).trim(); } catch (_) { return ""; }
  },
  // Start a backend command in the background and return its job id
  // immediately; the command's own output is read later with jobStatus().
  // The start call itself is one mkdir plus a spawn, so the page never
  // freezes on it. The target script is allowlisted here and again by
  // webui_job.sh on the device.
  async startJob(scriptName, args = []) {
    if (!ALLOWED_SCRIPTS.has(scriptName) || scriptName === "webui_job.sh") {
      throw new Error("Unsupported backend script.");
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
    return run("qos_engine.sh", ["status"]);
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
    if (!["restore", "remove"].includes(action)) throw new Error("Unsupported timer action.");
    return run("timers.sh", ["device", assertIPv4(ip), assertRate(rate), assertDuration(duration), action]);
  },
  async softBlock(ip, duration = "") {
    const args = ["block", assertIPv4(ip)];
    if (String(duration).trim()) args.push(assertDuration(duration));
    return run("timers.sh", args);
  },
  async timers() {
    return parseRecords(await run("timers.sh", ["list"]));
  },
  async proof(seconds = 10) {
    const n = Number(seconds);
    if (!Number.isInteger(n) || n < 3 || n > 50) throw new Error("Seconds must be between 3 and 50.");
    return run("proof.sh", [String(n)]);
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
    return parseRecords(await run("device_manager.sh", ["list"]));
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
    if (!["daily", "raw"].includes(format)) throw new Error("Unsupported history format.");
    return run("analytics.sh", ["history", format]);
  },
  async quotas() {
    return parseRecords(await run("quotas.sh", ["list"]));
  },
  async quota(mac) {
    return parseRecords(await run("quotas.sh", ["get", assertMAC(mac)]));
  },
  async quotaUsage(mac) {
    return parseRecords(await run("quotas.sh", ["usage", assertMAC(mac)]));
  },
  async setQuota(mac, period, downBytes, upBytes, action, throttleKbps = "", cycleStartDay = "") {
    if (!["throttle", "soft-block"].includes(action)) throw new Error("Quota action must be throttle or soft-block.");
    if (action === "throttle" && !String(throttleKbps).trim()) throw new Error("Throttle rate is required for the throttle action.");
    let day = 1;
    if (String(cycleStartDay).trim()) {
      day = Number(cycleStartDay);
      if (!Number.isInteger(day) || day < 1 || day > 31) throw new Error("Cycle start day must be 1-31.");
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
  async logs(lines = 200) {
    const count = Number(lines);
    if (!Number.isInteger(count) || count < 1 || count > 1000) throw new Error("Invalid log line count.");
    const result = await execRaw(`tail -n ${count} ${shellQuote("/data/adb/ksu/scgkeg/log/service.log")} 2>/dev/null || true`);
    return result.stdout;
  },
  async exportDiagnostics() {
    return run("diag_export.sh", []);
  },
  async doctor() {
    const result = await execRaw(`/system/bin/sh ${shellQuote(`${await resolveModuleDir()}/scripts/doctor.sh`)} 2>&1 || true`);
    return result.stdout;
  },
  async backup() {
    return run("database.sh", ["backup"]);
  },
  async setSetting(key, value) {
    return run("database.sh", ["set", "settings", key, value]);
  },
  async getSetting(key) {
    try {
      return (await run("database.sh", ["get", "settings", key])).trim();
    } catch (_) {
      return "";
    }
  }
};

export default api;
