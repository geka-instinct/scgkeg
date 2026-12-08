/* SCGKEG WebUI controller
 * Author: GEKA (@GEKA_EP)
 * Channel: https://t.me/SCGKEG
 *
 * The only place that binds events. index.html loads this file and nothing
 * else, so there is exactly one handler per control (the previous inline
 * script duplicated the whole controller in api.js/ui.js and drifted).
 */

import api, { assertRate, assertDuration, parseJobStatus } from "./api.js";
import { parseDaily, formatBytes, bindResponsive } from "./charts.js";

const $ = id => document.getElementById(id);

function notice(message, kind = "") {
  const box = $("notice");
  if (!box) return;
  box.textContent = message || "";
  box.className = `notice ${kind}`;
  box.hidden = !message;
}

function noticeError(error) {
  // A timeout is a "still running" state, not a failure: neutral styling
  // so the user does not read it as "the command failed".
  notice(error.message, error && error.timedOut ? "" : "error");
}

function setText(id, value) {
  const element = $(id);
  if (element) element.textContent = value === undefined || value === null || value === "" ? "—" : String(value);
}

function busy(button, isBusy) {
  if (!button) return;
  if (isBusy) {
    button.dataset.label = button.textContent;
    button.textContent = "Working…";
    button.disabled = true;
  } else {
    button.textContent = button.dataset.label || button.textContent;
    button.disabled = false;
  }
}

function statusField(text, field) {
  const match = String(text || "").match(new RegExp(`${field}:\\s*(.+)`));
  return match ? match[1].trim() : "";
}

export function serviceHealthState(iface, caps, qosText) {
  const supervisor = statusField(qosText, "Supervisor");
  const tcOk = caps ? caps.tc_available === "1" : false;
  const baseOk = Boolean(iface) && tcOk;
  if (baseOk && supervisor.startsWith("running")) return "Active";
  if (baseOk) return "Supervisor not running";
  return "Needs attention";
}

let capabilities = {};

// --- async backend jobs ---------------------------------------------------
// Long actions (apply, proof, doctor, export) run in the background on the
// device: the bridge call that starts one returns in milliseconds, so the
// page never freezes while the shell works. The poll below is one `cat` of
// a small job file — cheap enough to run every second while a countdown
// keeps ticking next to it. The notice shows the elapsed time so a slow
// action (the state lock can hold an apply for up to 20 s while the
// supervisor holds it) reads as progress, not a hang.
async function runJob(label, scriptName, args = [], timeoutMs = 120000) {
  const id = await api.startJob(scriptName, args);
  const started = Date.now();
  try {
    for (;;) {
      const parsed = parseJobStatus(await api.jobStatus(id));
      if (parsed.status === "done") {
        if (parsed.code !== 0) throw new Error(parsed.output || `${label} failed (exit ${parsed.code}).`);
        return parsed.output;
      }
      if (parsed.status !== "running") throw new Error(parsed.output || `${label} failed: ${parsed.status}.`);
      if (Date.now() - started > timeoutMs) throw new Error(`${label} timed out after ${Math.floor(timeoutMs / 1000)}s.`);
      notice(`${label}… ${Math.floor((Date.now() - started) / 1000)}s`, "");
      await new Promise(resolve => setTimeout(resolve, 1000));
    }
  } finally {
    await api.forgetJob(id);
  }
}

// --- live countdowns ------------------------------------------------------
// Timers are stored as absolute epochs on the device; the page re-renders
// the remaining time from that epoch once a second instead of waiting for a
// manual Refresh. When a countdown reaches zero the displayed state is
// re-fetched (the limit may have changed), and one delayed re-fetch covers
// the supervisor tick that restores the previous limit up to a cycle later.
// One shared 1 s interval drives every countdown on the page.
const countdowns = new Map();
let countdownTimer = null;
let delayedRefresh = null;

function formatRemaining(total) {
  const left = Math.max(0, Math.floor(total));
  if (left >= 3600) return `${Math.floor(left / 3600)}h${String(Math.floor((left % 3600) / 60)).padStart(2, "0")}m`;
  if (left >= 60) return `${Math.floor(left / 60)}m${String(left % 60).padStart(2, "0")}s`;
  return `${left}s`;
}

function relativeTime(epochSeconds) {
  const epoch = Number(epochSeconds || 0);
  if (!epoch) return "unknown";
  const ago = Math.max(0, Math.floor(Date.now() / 1000) - epoch);
  if (ago < 60) return "just now";
  if (ago < 3600) return `${Math.floor(ago / 60)}m ago`;
  if (ago < 86400) return `${Math.floor(ago / 3600)}h ago`;
  return `${Math.floor(ago / 86400)}d ago`;
}

function registerCountdown(scope, element, base, expiryEpochMs, onZero) {
  if (!element || !expiryEpochMs) return;
  countdowns.set(element, { scope, base: base || "", expiry: expiryEpochMs, onZero, fired: false });
  if (!countdownTimer) countdownTimer = setInterval(tickCountdowns, 1000);
}

function resetCountdowns(scope) {
  countdowns.forEach((entry, element) => {
    if (entry.scope === scope) countdowns.delete(element);
  });
}

function tickCountdowns() {
  const now = Date.now();
  countdowns.forEach((entry, element) => {
    const left = Math.floor((entry.expiry - now) / 1000);
    if (left > 0) {
      element.textContent = entry.base ? `${entry.base} (ends in ${formatRemaining(left)})` : `ends in ${formatRemaining(left)}`;
      return;
    }
    if (entry.fired) return;
    entry.fired = true;
    element.textContent = entry.base ? `${entry.base} (restoring…)` : "restoring…";
    if (typeof entry.onZero === "function") entry.onZero();
  });
}

function scheduleDelayedRefresh(delayMs, refreshFn) {
  if (delayedRefresh) clearTimeout(delayedRefresh);
  delayedRefresh = setTimeout(() => { delayedRefresh = null; refreshFn(); }, delayMs);
}

// Every refresh stamps the time the displayed data was fetched, so "is this
// current?" has an answer on screen instead of a guess. The stamp is UTC:
// the module stores absolute UTC epochs, and the WebView locale/timezone
// can differ from the system timezone.
function stampUpdated(ok = true) {
  const element = $("lastUpdated");
  if (!element) return;
  const time = new Date().toLocaleTimeString([], { hour: "2-digit", minute: "2-digit", second: "2-digit", timeZone: "UTC" });
  element.textContent = ok ? `Updated ${time} UTC` : `Refresh failed at ${time} UTC`;
}

function warnings() {
  const list = [];
  if (capabilities.tc_available === "0") list.push("No tc binary found: bandwidth limits cannot be applied on this device.");
  else if (capabilities.tc_htb === "0") list.push("Only BusyBox tc is available: the global limit works, per-device shaping needs iproute2 tc in bin/tc.");
  return list;
}

async function refreshDashboard() {
  resetCountdowns("dashboard");
  try {
    const [iface, qos, devices] = await Promise.all([
      api.interfaceName(),
      api.qosStatus(),
      api.devices()
    ]);
    setText("iface", iface || "no hotspot");
    setText("mode", statusField(qos, "Mode"));
    const limitBase = statusField(qos, "Saved policy");
    let limitText = limitBase;
    try {
      const timer = (await api.timers()).find(row => row[0] === "global");
      if (timer) {
        const left = Number(timer[2]);
        if (left > 0) {
          limitText += ` (ends in ${formatRemaining(left)})`;
          registerCountdown("dashboard", $("limit"), limitBase, Date.now() + left * 1000, () => {
            refreshDashboard();
            scheduleDelayedRefresh(15000, refreshDashboard);
          });
        } else {
          limitText += " (restoring…)";
          scheduleDelayedRefresh(10000, refreshDashboard);
        }
      }
    } catch (_) { /* the timer note is optional */ }
    setText("limit", limitText);
    setText("upLimit", statusField(qos, "Upload limit"));
    // "Connected devices" counts live devices only. Offline rows are records
    // of devices seen earlier (one of them from the previous subnet), not
    // connections; counting them made the dashboard disagree with the
    // device list's live states.
    const records = devices.slice(1);
    const live = records.filter(row => row[3] !== "offline").length;
    const offline = records.length - live;
    setText("deviceCount", offline > 0 ? `${live} (+${offline} offline)` : String(live));
    const rootQdisc = statusField(qos, "Root qdisc");
    const owned = statusField(qos, "Owned");
    const state = $("serviceState");
    if (state) {
      const health = serviceHealthState(iface, capabilities, qos);
      const dot = document.createElement("span");
      dot.className = `dot ${health === "Active" ? "good" : "bad"}`;
      state.replaceChildren(dot, document.createTextNode(health));
    }
    setText("rootQdisc", rootQdisc ? `${rootQdisc}${owned === "yes" ? " (owned)" : ""}` : "—");
    const warn = warnings();
    const lastError = statusField(qos, "Last error");
    if (lastError) warn.push(lastError);
    notice(warn.join(" "), warn.length ? "error" : "");
    $("notice").hidden = warn.length === 0;
    stampUpdated();
  } catch (error) {
    const state = $("serviceState");
    if (state) {
      const dot = document.createElement("span");
      dot.className = "dot bad";
      // The bridge can be fine while a status read fails (module not mounted,
      // script missing, status.sh erroring). Blaming the bridge here made
      // the Service card contradict the bridge line above it; the notice
      // carries the actual reason.
      state.replaceChildren(dot, document.createTextNode("Status unavailable"));
    }
    noticeError(error);
  }
}

// Column names come from the devices table's own header, the same source
// fillTable reads, so renaming a column cannot leave the stacked phone
// layout labelling values with a name the table no longer shows.
function deviceRow(row, labels = []) {
  const [id, ip, mac, state, iface, policy, quota, lastSeen, timer, vendor, name, badge] = row;
  const tr = document.createElement("tr");
  if (state === "offline") tr.className = "offline";
  const shownPolicy = policy === "1kps" ? "soft-blocked (1 kbit/s)" : policy;

  // Device: the id on the first line, the identification under it. The
  // vendor is certain only for a real MAC with an OUI hit; a randomized MAC
  // is labelled as such and never guessed, and the model is only the DHCP
  // name (a guess), never the codename.
  const deviceCell = document.createElement("td");
  deviceCell.dataset.label = labels[0] || "";
  deviceCell.textContent = orUnknown(id);
  const identityParts = [];
  if (vendor && vendor !== "Unknown") identityParts.push(vendor);
  if (name) identityParts.push(name);
  let identity = identityParts.join(" · ");
  if (badge && badge !== "unknown") identity += identity ? ` (${badge})` : `(${badge})`;
  const sub = document.createElement("span");
  sub.className = "device-sub";
  sub.textContent = identity || "Unknown device";
  deviceCell.appendChild(sub);

  const stateText = state === "offline" ? `offline · last seen ${relativeTime(lastSeen)}` : state;
  const cells = [deviceCell];
  [ip, mac, stateText, iface, shownPolicy].forEach((value, index) => {
    const td = document.createElement("td");
    td.dataset.label = labels[index + 1] || "";
    td.textContent = orUnknown(value);
    cells.push(td);
  });
  // The quota column: device_manager.sh list has always sent this field and
  // the page used to drop it on the floor. Empty means no quota is set, which
  // is a fact, not a missing reading.
  const quotaCell = document.createElement("td");
  quotaCell.dataset.label = labels[6] || "";
  const quotaText = String(quota ?? "").trim();
  quotaCell.textContent = !quotaText || quotaText === "-" || quotaText === "none" ? "no quota" : quotaText;
  cells.push(quotaCell);
  // The timer cell is filled by the backend once; the countdown ticker takes
  // it over below (refreshDevices registers it from timers.sh list).
  const timerCell = document.createElement("td");
  timerCell.dataset.label = labels[7] || "";
  const timerText = String(timer ?? "").trim();
  timerCell.textContent = !timerText || timerText === "-" ? "no timer" : timerText;
  cells.push(timerCell);
  cells.forEach(td => tr.appendChild(td));
  tr._timerCell = timerCell;
  tr._ip = ip;

  const action = document.createElement("td");
  action.className = "actions";
  action.dataset.label = labels[8] || "";
  const input = document.createElement("input");
  input.placeholder = "512 or 1M";
  input.inputMode = "numeric";
  input.className = "rate-inline";
  const forInput = document.createElement("input");
  forInput.placeholder = "30m (opt.)";
  forInput.className = "rate-inline";
  const block = document.createElement("button");
  block.type = "button";
  block.textContent = "Soft-block";
  const apply = document.createElement("button");
  apply.type = "button";
  apply.textContent = "Apply";
  const remove = document.createElement("button");
  remove.type = "button";
  remove.textContent = "Remove";
  remove.className = "danger";

  apply.addEventListener("click", async () => {
    try {
      const rate = assertRate(input.value);
      busy(apply, true);
      if (forInput.value.trim()) {
        notice(await runJob("Applying timed device limit", "timers.sh", ["device", ip, rate, assertDuration(forInput.value)]), "ok");
      } else {
        notice(await runJob("Applying device limit", "device_manager.sh", ["apply", ip, rate]), "ok");
      }
      await refreshDevices({ fresh: false });
    } catch (error) {
      noticeError(error);
    } finally {
      busy(apply, false);
    }
  });

  remove.addEventListener("click", async () => {
    try {
      busy(remove, true);
      await runJob("Removing device limit", "device_manager.sh", ["remove", ip]);
      notice(`Limit removed from ${ip}.`, "ok");
      await refreshDevices({ fresh: false });
    } catch (error) {
      noticeError(error);
    } finally {
      busy(remove, false);
    }
  });

  block.addEventListener("click", async () => {
    try {
      busy(block, true);
      const args = ["block", ip];
      if (forInput.value.trim()) args.push(assertDuration(forInput.value));
      notice(await runJob("Soft-blocking device", "timers.sh", args), "ok");
      await refreshDevices({ fresh: false });
    } catch (error) {
      noticeError(error);
    } finally {
      busy(block, false);
    }
  });

  action.append(input, forInput, apply, block, remove);
  tr.appendChild(action);
  return tr;
}

// Table placeholders are built as nodes with textContent: device names and
// bridge messages are data, and data never becomes markup.
function tableMessage(text) {
  const tr = document.createElement("tr");
  const td = document.createElement("td");
  td.colSpan = 9;
  td.textContent = text;
  tr.appendChild(td);
  return tr;
}

// fresh=true re-runs hotspot discovery first (the Refresh button and the
// first visit to the tab); after an apply the records were already refreshed
// by the apply itself, so a plain list is enough — and a list no longer
// triggers a reconcile of its own.
async function refreshDevices({ fresh = false } = {}) {
  resetCountdowns("devices");
  const body = $("deviceRows");
  if (body) body.replaceChildren(tableMessage("Loading…"));
  try {
    const rows = await api.devices({ refresh: fresh });
    if (!body) return;
    body.replaceChildren();
    if (rows.length < 2) {
      body.replaceChildren(tableMessage("No devices seen yet. Connect a phone to the hotspot and refresh."));
      return;
    }
    // Live devices first, offline records last (muted, with last seen).
    // An offline row is a device seen earlier — one of them from the
    // previous subnet — not a connection.
    const records = rows.slice(1);
    const live = records.filter(row => row[3] !== "offline");
    const offline = records.filter(row => row[3] === "offline");
    const labels = tableLabels(body);
    const rendered = [...live, ...offline].map(row => deviceRow(row, labels));
    rendered.forEach(tr => body.appendChild(tr));
    // Device countdowns tick live from timers.sh list (one cheap read);
    // the backend list only prints the remaining time at fetch time.
    try {
      const timers = await api.timers();
      const byIp = new Map(timers.filter(row => row[0] === "device").map(row => [row[1], Number(row[2])]));
      rendered.forEach(tr => {
        const left = byIp.get(tr._ip);
        if (tr._timerCell && left > 0) {
          registerCountdown("devices", tr._timerCell, "", Date.now() + left * 1000, () => {
            refreshDevices({ fresh: false });
            scheduleDelayedRefresh(15000, () => refreshDevices({ fresh: false }));
          });
        }
      });
    } catch (_) { /* device countdowns are optional */ }
    stampUpdated();
  } catch (error) {
    if (body) {
      body.replaceChildren();
      const tr = document.createElement("tr");
      const td = document.createElement("td");
      td.colSpan = 9;
      td.textContent = error.message;
      tr.appendChild(td);
      body.appendChild(tr);
    }
  }
}

let drawChart = null;

async function refreshAnalytics() {
  try {
    const [status, daily] = await Promise.all([api.analyticsStatus(), api.analyticsHistory("daily")]);
    setText("analyticsStatus", status);
    const rows = parseDaily(daily);
    if (!drawChart) drawChart = bindResponsive($("trafficChart"), async () => parseDaily(await api.analyticsHistory("daily")));
    await drawChart();
    const table = $("dailyRows");
    if (table) {
      table.replaceChildren();
      rows.slice(-14).reverse().forEach(row => {
        const tr = document.createElement("tr");
        [row.day, row.iface, formatBytes(row.rx), formatBytes(row.tx)].forEach(value => {
          const td = document.createElement("td");
          td.textContent = value;
          tr.appendChild(td);
        });
        table.appendChild(tr);
      });
    }
    stampUpdated();
  } catch (error) {
    noticeError(error);
  }
}

async function refreshAdmin() {
  try {
    const [qos, logs] = await Promise.all([api.qosStatus(), api.logs(200)]);
    setText("qosStatus", qos);
    setText("serviceLog", logs);
    const caps = Object.entries(capabilities).map(([key, value]) => `${key}=${value}`).join("\n");
    setText("capsOut", caps);
    stampUpdated();
  } catch (error) {
    noticeError(error);
  }
}

async function runDoctor() {
  const button = $("runDoctor");
  try {
    busy(button, true);
    setText("doctorOut", "Running checks…");
    setText("doctorOut", await runJob("Running doctor", "doctor.sh", []));
  } catch (error) {
    setText("doctorOut", error.message);
  } finally {
    busy(button, false);
  }
}

function activateTab(name) {
  document.querySelectorAll(".tab").forEach(tab => tab.classList.toggle("active", tab.dataset.tab === name));
  document.querySelectorAll("section").forEach(section => section.classList.toggle("active", section.id === name));
  if (name === "devices") { refreshDevices({ fresh: true }); refreshClients(); }
  if (name === "analytics") { refreshAnalytics(); refreshTrafficDevices(); }
  if (name === "quotas") refreshQuotas();
  if (name === "admin") { refreshAdmin(); refreshEnvironment(); }
  if (name === "raw") { refreshAdmin(); refreshQuotas(); }
}

/* ---------- shared formatting for measured values ---------- */

const UNKNOWN = "unknown";

// A value that was not measured is "unknown", never blank and never zero.
// A byte count that was not printed is unknown, never "0 B": a missing
// field must not read as "this device used nothing".
export function bytesCell(value) {
  const text = String(value ?? "").trim();
  if (!text || text === "-" || !/^\d+$/.test(text)) return UNKNOWN;
  return formatBytes(Number(text));
}

export function orUnknown(value) {
  const text = String(value ?? "").trim();
  return text ? text : UNKNOWN;
}

// Every reading carries its age: a number with no age on it is how a stale
// reading turns into a false statement.
export function ageText(epochMs) {
  if (!epochMs) return "not read yet";
  const seconds = Math.max(0, Math.round((Date.now() - epochMs) / 1000));
  if (seconds < 5) return "read just now";
  if (seconds < 90) return `read ${seconds}s ago`;
  const minutes = Math.round(seconds / 60);
  if (minutes < 90) return `read ${minutes}m ago`;
  return `read ${Math.round(minutes / 60)}h ago`;
}

function setAge(id, epochMs) {
  setText(id, ageText(epochMs));
}

// Column names come from the table's own header row, so the stacked phone
// layout can put a name in front of every value without a second list of
// labels to keep in step with the markup.
function tableLabels(body) {
  const table = body.closest("table");
  if (!table) return [];
  return Array.from(table.querySelectorAll("thead th")).map(th => th.textContent.trim());
}

// fillTable(tbodyId, rows, emptyText, columnCount, mapRow)
function fillTable(tbodyId, rows, emptyText, columns, mapRow) {
  const body = $(tbodyId);
  if (!body) return;
  body.replaceChildren();
  if (!rows.length) {
    body.replaceChildren(tableMessage(emptyText));
    return;
  }
  const labels = tableLabels(body);
  rows.forEach(row => {
    const tr = document.createElement("tr");
    const cells = mapRow(row);
    for (let i = 0; i < columns; i += 1) {
      const td = document.createElement("td");
      td.dataset.label = labels[i] || "";
      td.textContent = orUnknown(cells[i]);
      tr.appendChild(td);
    }
    body.appendChild(tr);
  });
}

/* ---------- kernel state: what the kernel holds, per direction ---------- */

// "kept upload=in-place download=in-place", or one of none / broken / unknown.
export function parseKernelState(text) {
  const line = String(text || "").trim();
  const parsed = { verdict: UNKNOWN, upload: UNKNOWN, download: UNKNOWN };
  if (!line) return parsed;
  const head = line.split(/\s+/)[0];
  if (["kept", "none", "broken", "unknown"].includes(head)) parsed.verdict = head;
  const up = line.match(/upload=([a-z-]+)/);
  if (up) parsed.upload = up[1];
  const down = line.match(/download=([a-z-]+)/);
  if (down) parsed.download = down[1];
  return parsed;
}

async function refreshKernel() {
  const iface = String($("iface")?.textContent || "").trim();
  if (!iface || iface === "no hotspot" || iface === "—") {
    setText("kernelUp", UNKNOWN);
    setText("kernelDown", UNKNOWN);
    setText("kernelStateVerdict", "no hotspot interface to read");
    setAge("kernelReadAt", 0);
    return;
  }
  try {
    const result = await api.kernelState(iface);
    const parsed = parseKernelState(result.stdout);
    setText("kernelUp", parsed.upload);
    setText("kernelDown", parsed.download);
    setText("kernelStateVerdict", parsed.verdict);
    setAge("kernelReadAt", Date.now());
  } catch (error) {
    setText("kernelUp", UNKNOWN);
    setText("kernelDown", UNKNOWN);
    setText("kernelStateVerdict", error.message || UNKNOWN);
    setAge("kernelReadAt", 0);
  }
}

/* ---------- offload restart + connectivity verdict ---------- */
// Both answer with the exit code: 0 means "a restart is needed" for
// offload.sh restart-needed, and non-zero with no text means "no gateway".
async function refreshOffloadState() {
  try {
    const [restart, connectivity] = await Promise.all([api.offloadRestartNeeded(), api.connectivity()]);
    // offload.sh restart-needed answers with the exit code only: 0 = a restart
    // is needed, 1 = it is not, anything else (usage error, missing common.sh)
    // is not an answer and must not be shown as "no".
    setText("offloadRestart", restart.code === 0 ? "yes" : (restart.code === 1 ? "no" : UNKNOWN));
    const verdict = String(connectivity.stdout || "").trim();
    setText("connectivityOut", verdict ? verdict.replace(/\|/g, " — ") : (connectivity.ok ? UNKNOWN : "not tested"));
    setAge("offloadReadAt", Date.now());
  } catch (error) {
    setText("offloadRestart", UNKNOWN);
    setText("connectivityOut", UNKNOWN);
    setAge("offloadReadAt", 0);
  }
}

/* ---------- clients seen by the hotspot ---------- */
// hotspot.sh list: ip|mac|state|iface|family
async function refreshClients() {
  try {
    const result = await api.hotspotClients();
    const rows = String(result.stdout || "").trim().split(/\r?\n/).filter(Boolean).map(line => line.split("|"));
    fillTable("clientRows", rows, result.ok ? "no clients seen" : `not available (${orUnknown(result.stderr || result.code)})`, 5, row => row);
    setAge("clientReadAt", Date.now());
  } catch (error) {
    fillTable("clientRows", [], error.message || UNKNOWN, 5, row => row);
    setAge("clientReadAt", 0);
  }
}

/* ---------- quotas: the configured allowance, and the raw usage line ---------- */
// Usage costs one bridge call per quota, and refreshQuotas runs every time the
// Quotas or Raw tab opens. A phone with thirty quotas would make thirty calls
// on every tab switch, which feels broken even when every number is right. So
// usage is read for a first page, and the page says how many of how many it is
// showing, with the rest one button away.
const QUOTA_USAGE_PAGE = 10;
let quotaUsageLimit = QUOTA_USAGE_PAGE;

export function usageSubsetNote(shown, total) {
  if (!(total > shown)) return "";
  return `showing usage for the first ${shown} of ${total} quotas`;
}

// quotas.sh list prints the config rows: mac|period|down_bytes|up_bytes|action|throttle_kbps|cycle_day
// quotas.sh usage prints one line per device; it is shown verbatim rather than
// sliced into columns, so no field is guessed.
async function refreshQuotas() {
  try {
    const list = await api.quotaList();
    const rows = String(list.stdout || "").trim().split(/\r?\n/).filter(Boolean).map(line => line.split("|"));
    fillTable("quotaRows", rows, list.ok ? "no quotas set" : `not available (${orUnknown(list.stderr || list.code)})`, 7, row => [
      row[0], row[1], bytesCell(row[2]), bytesCell(row[3]), row[4], row[5], row[6]
    ]);
    const usageLines = [];
    const page = rows.slice(0, quotaUsageLimit);
    for (const row of page) {
      try {
        const usage = await api.quotaUsageRaw(row[0]);
        const text = String(usage.stdout || "").trim();
        if (text) usageLines.push(text);
        else if (!usage.ok) usageLines.push(`${row[0]}: no usage row (exit ${usage.code})`);
      } catch (error) {
        usageLines.push(`${row[0]}: ${error.message}`);
      }
    }
    setText("quotaUsageOut", usageLines.length ? usageLines.join("\n") : "no usage rows recorded yet");
    const note = usageSubsetNote(page.length, rows.length);
    setText("quotaUsageSubset", note || "usage for every quota");
    const more = $("quotaUsageMore");
    if (more) {
      more.hidden = !note;
      more.textContent = note ? `Show usage for all ${rows.length}` : "";
    }
    setAge("quotaReadAt", Date.now());
  } catch (error) {
    fillTable("quotaRows", [], error.message || UNKNOWN, 7, row => row);
    setAge("quotaReadAt", 0);
  }
}

/* ---------- per-device traffic: day|mac|down|up|dropped ---------- */
async function refreshTrafficDevices() {
  try {
    const result = await api.analyticsDevices();
    const rows = String(result.stdout || "").trim().split(/\r?\n/).filter(Boolean).map(line => line.split("|"));
    fillTable("trafficDeviceRows", rows.slice(-30).reverse(), result.ok ? "no device usage recorded yet" : `not available (${orUnknown(result.stderr || result.code)})`, 5, row => [
      row[0], row[1], bytesCell(row[2]), bytesCell(row[3]), row[4]
    ]);
    setAge("trafficDeviceReadAt", Date.now());
  } catch (error) {
    fillTable("trafficDeviceRows", [], error.message || UNKNOWN, 5, row => row);
    setAge("trafficDeviceReadAt", 0);
  }
}

/* ---------- environment: key=value facts recorded on the device ---------- */
async function refreshEnvironment() {
  try {
    const result = await api.environment();
    const rows = String(result.stdout || "")
      .split(/\r?\n/)
      .filter(line => line && !line.startsWith("#") && line.includes("="))
      .map(line => {
        const at = line.indexOf("=");
        return [line.slice(0, at), line.slice(at + 1)];
      });
    fillTable("envRows", rows, result.ok ? "nothing recorded yet" : `not available (${orUnknown(result.stderr || result.code)})`, 2, row => row);
    setAge("envReadAt", Date.now());
  } catch (error) {
    fillTable("envRows", [], error.message || UNKNOWN, 2, row => row);
    setAge("envReadAt", 0);
  }
}

function bind() {
  document.querySelectorAll(".tab").forEach(tab => tab.addEventListener("click", () => activateTab(tab.dataset.tab)));

  $("refreshClients")?.addEventListener("click", refreshClients);
  $("refreshQuotas")?.addEventListener("click", refreshQuotas);
  $("quotaUsageMore")?.addEventListener("click", () => {
    quotaUsageLimit = Number.POSITIVE_INFINITY;
    refreshQuotas();
  });
  $("refreshEnvironment")?.addEventListener("click", refreshEnvironment);
  $("refreshLog")?.addEventListener("click", refreshAdmin);

  document.querySelectorAll("[data-rate]").forEach(button =>
    button.addEventListener("click", () => { const input = $("rate"); if (input) input.value = button.dataset.rate; }));

  $("apply")?.addEventListener("click", async event => {
    const button = event.currentTarget;
    try {
      const rate = assertRate($("rate").value);
      busy(button, true);
      const forText = $("rateFor")?.value.trim();
      if (forText) {
        notice(await runJob("Applying timed global limit", "timers.sh", ["global", rate, assertDuration(forText)]), "ok");
      } else {
        notice(await runJob("Applying global limit", "qos_engine.sh", ["apply-global", rate]), "ok");
      }
      await refreshDashboard();
    } catch (error) {
      noticeError(error);
    } finally {
      busy(button, false);
    }
  });

  $("clearGlobal")?.addEventListener("click", async event => {
    const button = event.currentTarget;
    try {
      busy(button, true);
      await runJob("Clearing global limit", "qos_engine.sh", ["clear-global"]);
      notice("Global limit cleared.", "ok");
      await refreshDashboard();
    } catch (error) {
      noticeError(error);
    } finally {
      busy(button, false);
    }
  });

  document.querySelectorAll("[data-up-rate]").forEach(button => {
    button.addEventListener("click", () => {
      if ($("upRate")) $("upRate").value = button.dataset.upRate;
    });
  });

  $("applyUp")?.addEventListener("click", async event => {
    const button = event.currentTarget;
    try {
      const rate = assertRate($("upRate").value);
      busy(button, true);
      notice(await runJob("Applying upload limit", "qos_engine.sh", ["apply-global-up", rate]), "ok");
      await refreshDashboard();
    } catch (error) {
      noticeError(error);
    } finally {
      busy(button, false);
    }
  });

  $("clearUp")?.addEventListener("click", async event => {
    const button = event.currentTarget;
    try {
      busy(button, true);
      await runJob("Clearing upload limit", "qos_engine.sh", ["clear-global-up"]);
      notice("Upload limit cleared.", "ok");
      await refreshDashboard();
    } catch (error) {
      noticeError(error);
    } finally {
      busy(button, false);
    }
  });

  $("refreshDevices")?.addEventListener("click", () => refreshDevices({ fresh: true }));
  $("clearDevices")?.addEventListener("click", async event => {
    const button = event.currentTarget;
    try {
      busy(button, true);
      await runJob("Clearing all device limits", "device_manager.sh", ["clear"]);
      notice("All device limits cleared.", "ok");
      await refreshDevices({ fresh: false });
    } catch (error) {
      noticeError(error);
    } finally {
      busy(button, false);
    }
  });
  $("refreshAnalytics")?.addEventListener("click", refreshAnalytics);
  $("sampleNow")?.addEventListener("click", async event => {
    const button = event.currentTarget;
    try {
      busy(button, true);
      await runJob("Taking sample", "analytics.sh", ["sample"]);
      notice("Sample recorded.", "ok");
      await refreshAnalytics();
    } catch (error) {
      noticeError(error);
    } finally {
      busy(button, false);
    }
  });
  $("exportDiag")?.addEventListener("click", async () => {
    const button = $("exportDiag");
    try {
      busy(button, true);
      setText("diagOut", "Collecting…");
      setText("diagOut", await runJob("Exporting diagnostic bundle", "diag_export.sh", []));
      notice("Diagnostic bundle exported.", "ok");
    } catch (error) {
      setText("diagOut", error.message);
    } finally {
      busy(button, false);
    }
  });
  $("refreshAll")?.addEventListener("click", async () => {
    const button = $("refreshAll");
    try {
      busy(button, true);
      await refreshDashboard();
      const active = document.querySelector(".tab.active")?.dataset.tab;
      if (active === "devices") await refreshDevices({ fresh: true });
      else if (active === "analytics") await refreshAnalytics();
      else if (active === "admin") await refreshAdmin();
      else stampUpdated();
    } catch (error) {
      stampUpdated(false);
      noticeError(error);
    } finally {
      busy(button, false);
    }
  });
  $("refreshLog")?.addEventListener("click", refreshAdmin);
  $("runDoctor")?.addEventListener("click", runDoctor);
  $("runProof")?.addEventListener("click", async event => {
    const button = event.currentTarget;
    try {
      busy(button, true);
      setText("proofOut", "Measuring for 10 seconds…");
      setText("proofOut", await runJob("Measuring traffic", "proof.sh", ["10"]));
    } catch (error) {
      setText("proofOut", error.message);
    } finally {
      busy(button, false);
    }
  });
  $("showOffload")?.addEventListener("click", async () => {
    try {
      setText("proofOut", await api.offloadStatus());
    } catch (error) {
      setText("proofOut", error.message);
    }
  });
  $("backup")?.addEventListener("click", async event => {
    const button = event.currentTarget;
    try {
      busy(button, true);
      setText("backupResult", await runJob("Backing up state", "database.sh", ["backup"]));
    } catch (error) {
      setText("backupResult", error.message);
    } finally {
      busy(button, false);
    }
  });
  $("saveInterval")?.addEventListener("click", async () => {
    try {
      const value = String($("interval").value || "").trim();
      if (!/^[0-9]+$/.test(value) || Number(value) < 10 || Number(value) > 3600) {
        throw new Error("Interval must be a whole number of seconds between 10 and 3600.");
      }
      await api.setSetting("interval", value);
      notice(`Service interval saved: ${value}s (applies on the next service start).`, "ok");
    } catch (error) {
      noticeError(error);
    }
  });
  $("saveForeign")?.addEventListener("click", async () => {
    try {
      const value = $("allowForeign").checked ? "1" : "0";
      await api.setSetting("allow_replace_foreign", value);
      notice("Setting saved.", "ok");
    } catch (error) {
      noticeError(error);
    }
  });
}

async function init() {
  bind();
  // Report which root manager / bridge shape was found, not just "WebUI
  // unavailable": on APatch/MMRL the page used to fail without saying why.
  try {
    const info = await api.bridgeInfo();
    setText("bridgeInfo", info.ok ? `${info.manager} · ${info.callForm} bridge (${info.returnShape})` : info.detail);
    if (!info.ok) notice(info.detail, "error");
  } catch (error) {
    setText("bridgeInfo", error.message);
    noticeError(error);
  }
  try {
    capabilities = await api.capabilities();
  } catch (error) {
    noticeError(error);
  }
  await refreshDashboard();
  refreshKernel();
  refreshOffloadState();
  try {
    const interval = await api.getSetting("interval");
    if (interval && $("interval")) $("interval").value = interval;
    const foreign = await api.getSetting("allow_replace_foreign");
    if ($("allowForeign")) $("allowForeign").checked = foreign === "1";
  } catch (_) { /* settings are optional */ }
}

init();
