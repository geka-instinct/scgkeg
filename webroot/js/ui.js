/* SCGKEG WebUI controller
 * Author: GEKA (@GEKA_EP)
 * Channel: https://t.me/SCGKEG
 *
 * The only place that binds events. index.html loads this file and nothing
 * else, so there is exactly one handler per control (the previous inline
 * script duplicated the whole controller in api.js/ui.js and drifted).
 */

import api, { assertRate, assertDuration, assertMAC, assertGroupName, parseJobStatus, setTranslator, bridgeBusy } from "./api.js";
import { parseDaily, formatBytes, bindResponsive, redrawLast } from "./charts.js";
import { t, getLang, setLang, applyToDom, enumLabel } from "./i18n.js";

// api.js throws its own messages (a broken bridge is exactly when they matter),
// so it gets the dictionary once, here, and falls back to English without it.
setTranslator(t);

const $ = id => document.getElementById(id);

/* ---------- backup: save, check, restore ---------- */
// The bridge has no file picker, so the path is typed. Restore arms first and
// the label says what it will do: a restore is a state change, and the file it
// reads may not be the one the user thinks it is, so the check runs first.
function backupStamp() {
  const now = new Date();
  const pad = n => String(n).padStart(2, "0");
  return `${now.getFullYear()}${pad(now.getMonth() + 1)}${pad(now.getDate())}-${pad(now.getHours())}${pad(now.getMinutes())}`;
}

function backupPathValue() {
  const field = $("backupPath");
  return (field && field.value ? field.value : "").trim();
}

function notice(message, kind = "") {
  const box = $("notice");
  if (!box) return;
  box.textContent = message || "";
  box.className = `notice ${kind}`;
  box.hidden = !message;
}

function noticeError(error) {
  // A startup section that failed inside the bundle carries the script's own
  // message. The lead-in is the page's words and is translated; the script's
  // message stays verbatim underneath as the technical detail, so a reader in
  // either language sees a sentence they can understand before the raw text.
  if (error && error.sectionReadFailed) {
    // With no script message there is nothing to introduce, so the page says
    // the plain sentence instead of ending on a colon with nothing after it.
    const lead = t(error.detail ? "notice.sectionUnread" : "notice.sectionUnreadPlain");
    notice(error.detail ? `${lead}\n${error.detail}` : lead, "error");
    return;
  }
  // A timeout is a "still running" state, not a failure: neutral styling
  // so the user does not read it as "the command failed".
  notice(error.message, error && error.timedOut ? "" : "error");
}

function setText(id, value) {
  const element = $(id);
  if (element) element.textContent = value === undefined || value === null || value === "" ? t("common.dash") : String(value);
}

function busy(button, isBusy) {
  if (!button) return;
  if (isBusy) {
    button.dataset.label = button.textContent;
    button.textContent = t("common.working");
    button.disabled = true;
    button.setAttribute("aria-busy", "true");
  } else {
    button.textContent = button.dataset.label || button.textContent;
    button.disabled = false;
    button.removeAttribute("aria-busy");
  }
}

function statusField(text, field) {
  const match = String(text || "").match(new RegExp(`${field}:\\s*(.+)`));
  return match ? match[1].trim() : "";
}

// Returns a state code, not a sentence: the label is looked up at render
// time, so the health verdict follows the chosen language and the dot colour
// keeps comparing one stable value instead of translated text.
// The keys are listed rather than composed, so a reader (and the harness)
// can see which labels the health state can produce.
const HEALTH_LABEL = {
  active: "service.health.active",
  supervisorStopped: "service.health.supervisorStopped",
  needsAttention: "service.health.needsAttention"
};

export function serviceHealthState(iface, caps, qosText) {
  const supervisor = statusField(qosText, "Supervisor");
  const tcOk = caps ? caps.tc_available === "1" : false;
  const baseOk = Boolean(iface) && tcOk;
  if (baseOk && supervisor.startsWith("running")) return "active";
  if (baseOk) return "supervisorStopped";
  return "needsAttention";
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
        if (parsed.code !== 0) throw new Error(parsed.output || t("job.failedExit", { label, code: parsed.code }));
        return parsed.output;
      }
      if (parsed.status !== "running") throw new Error(parsed.output || t("job.failedStatus", { label, status: parsed.status }));
      if (Date.now() - started > timeoutMs) throw new Error(t("job.timedOut", { label, seconds: Math.floor(timeoutMs / 1000) }));
      notice(t("job.running", { label, seconds: Math.floor((Date.now() - started) / 1000) }), "");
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
  if (left >= 3600) return t("time.hoursMinutes", { h: Math.floor(left / 3600), m: String(Math.floor((left % 3600) / 60)).padStart(2, "0") });
  if (left >= 60) return t("time.minutesSeconds", { m: Math.floor(left / 60), s: String(left % 60).padStart(2, "0") });
  return t("time.seconds", { s: left });
}

function relativeTime(epochSeconds) {
  const epoch = Number(epochSeconds || 0);
  if (!epoch) return t("common.unknown");
  const ago = Math.max(0, Math.floor(Date.now() / 1000) - epoch);
  if (ago < 60) return t("time.justNow");
  if (ago < 3600) return t("time.minutesAgo", { n: Math.floor(ago / 60) });
  if (ago < 86400) return t("time.hoursAgo", { n: Math.floor(ago / 3600) });
  return t("time.daysAgo", { n: Math.floor(ago / 86400) });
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
      const remaining = formatRemaining(left);
      element.textContent = entry.base ? t("time.withEndsIn", { base: entry.base, time: remaining }) : t("time.endsIn", { time: remaining });
      return;
    }
    if (entry.fired) return;
    entry.fired = true;
    element.textContent = entry.base ? t("time.withRestoring", { base: entry.base }) : t("time.restoring");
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
  const time = new Date().toLocaleTimeString(getLang() === "ar" ? "ar-EG" : [], { hour: "2-digit", minute: "2-digit", second: "2-digit", hourCycle: "h23", timeZone: "UTC" });
  element.textContent = ok ? t("common.updated", { time }) : t("common.refreshFailedAt", { time });
}

function warnings() {
  const list = [];
  if (capabilities.tc_available === "0") list.push(t("warn.noTc"));
  else if (capabilities.tc_htb === "0") list.push(t("warn.busyboxTc"));
  return list;
}

// The interface the dashboard last read. refreshKernel used to compare the
// text in the iface slot against "no hotspot", which breaks the moment the
// page is translated; the read state is kept here instead.
let currentIface = "";

async function refreshDashboard() {
  resetCountdowns("dashboard");
  try {
    const [iface, qos, devices] = await Promise.all([
      api.interfaceName(),
      api.qosStatus(),
      api.devices()
    ]);
    currentIface = iface || "";
    setText("iface", currentIface || t("common.noHotspot"));
    setText("mode", statusField(qos, "Mode"));
    const limitBase = statusField(qos, "Saved policy");
    let limitText = limitBase;
    try {
      const timer = (await api.timers()).find(row => row[0] === "global");
      if (timer) {
        const left = Number(timer[2]);
        if (left > 0) {
          limitText = t("time.withEndsIn", { base: limitText, time: formatRemaining(left) });
          registerCountdown("dashboard", $("limit"), limitBase, Date.now() + left * 1000, () => {
            refreshDashboard();
            scheduleDelayedRefresh(15000, refreshDashboard);
          });
        } else {
          limitText = t("time.withRestoring", { base: limitText });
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
    setText("deviceCount", offline > 0 ? t("dash.devicesOffline", { live, offline }) : String(live));
    const rootQdisc = statusField(qos, "Root qdisc");
    const owned = statusField(qos, "Owned");
    const state = $("serviceState");
    if (state) {
      const health = serviceHealthState(iface, capabilities, qos);
      const dot = document.createElement("span");
      dot.className = `dot ${health === "active" ? "good" : "bad"}`;
      state.replaceChildren(dot, document.createTextNode(t(HEALTH_LABEL[health] || HEALTH_LABEL.needsAttention)));
    }
    setText("rootQdisc", rootQdisc ? `${rootQdisc}${owned === "yes" ? ` ${t("common.owned")}` : ""}` : t("common.dash"));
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
      state.replaceChildren(dot, document.createTextNode(t("service.unavailable")));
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
  // One record, two render paths: this row and the detail page both draw the
  // record that normalizeDevice() built, so the list and the page cannot
  // disagree about what the backend said.
  const record = normalizeDevice(row);
  const shownPolicy = devicePolicyText(record);

  // Device: the id opens the detail page, the identification sits under it.
  // The vendor is certain only for a real MAC with an OUI hit; a randomized
  // MAC is labelled as such and never guessed, and the model is only the DHCP
  // name (a guess), never the codename.
  const deviceCell = document.createElement("td");
  deviceCell.dataset.label = labels[0] || "";
  const openButton = document.createElement("button");
  openButton.type = "button";
  openButton.className = "linkish";
  openButton.textContent = orUnknown(id);
  openButton.setAttribute("aria-label", t("device.openAria", { device: orUnknown(id) }));
  openButton.addEventListener("click", () => openDevice(record));
  const sub = document.createElement("span");
  sub.className = "device-sub";
  sub.textContent = deviceIdentityText(record);
  deviceCell.append(openButton, sub);

  const stateText = state === "offline" ? t("devices.offlineLastSeen", { age: relativeTime(lastSeen) }) : state;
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
  quotaCell.textContent = deviceQuotaText(record);
  cells.push(quotaCell);
  // The timer cell is filled by the backend once; the countdown ticker takes
  // it over below (refreshDevices registers it from timers.sh list).
  const timerCell = document.createElement("td");
  timerCell.dataset.label = labels[7] || "";
  const timerText = String(timer ?? "").trim();
  timerCell.textContent = deviceTimerText(record);
  cells.push(timerCell);
  cells.forEach(td => tr.appendChild(td));
  tr._timerCell = timerCell;
  tr._ip = ip;

  const action = document.createElement("td");
  action.className = "actions";
  action.dataset.label = labels[8] || "";
  const input = document.createElement("input");
  input.placeholder = t("devices.ratePlaceholder");
  input.inputMode = "numeric";
  input.className = "rate-inline";
  const forInput = document.createElement("input");
  forInput.placeholder = t("devices.durationPlaceholder");
  forInput.className = "rate-inline";
  const block = document.createElement("button");
  block.type = "button";
  block.textContent = t("devices.softBlock");
  const apply = document.createElement("button");
  apply.type = "button";
  apply.textContent = t("common.apply");
  const remove = document.createElement("button");
  remove.type = "button";
  remove.textContent = t("common.remove");
  remove.className = "danger";

  apply.addEventListener("click", async () => {
    try {
      const rate = assertRate(input.value);
      busy(apply, true);
      if (forInput.value.trim()) {
        notice(await runJob(t("job.applyingTimedDeviceLimit"), "timers.sh", ["device", ip, rate, assertDuration(forInput.value)]), "ok");
      } else {
        notice(await runJob(t("job.applyingDeviceLimit"), "device_manager.sh", ["apply", ip, rate]), "ok");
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
      await runJob(t("job.removingDeviceLimit"), "device_manager.sh", ["remove", ip]);
      notice(t("devices.limitRemoved", { ip }), "ok");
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
      notice(await runJob(t("job.softBlocking"), "timers.sh", args), "ok");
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
  if (body) body.replaceChildren(tableMessage(t("common.loading")));
  try {
    const rows = await api.devices({ refresh: fresh });
    if (!body) return;
    body.replaceChildren();
    if (rows.length < 2) {
      body.replaceChildren(tableMessage(t("devices.empty")));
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

/* ---------- schedules: named windows with their own limits ---------- */
// schedules.sh list prints name|days|start|end|down|up|enabled, and
// schedule_tick.sh status says what is applied and until when. The page shows
// both: the records, and the window in force with its end in local time, so a
// user can tell what is happening without converting UTC in their head.
function localTimeOf(hhmm) {
  const match = /^(\d{2}):(\d{2})$/.exec(String(hhmm || ""));
  if (!match) return "";
  const now = new Date();
  const utc = new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate(), Number(match[1]), Number(match[2])));
  return `${String(utc.getHours()).padStart(2, "0")}:${String(utc.getMinutes()).padStart(2, "0")}`;
}

function scheduleDaysLabel(days) {
  if (days === "all") return t("sched.daysAll");
  return String(days || "").split(",").map(day => t(`sched.day.${day}`)).join(", ");
}

async function refreshSchedules() {
  const body = $("schedRows");
  const now = $("schedNow");
  if (body) body.replaceChildren(tableMessage(t("common.loading")));
  try {
    const [list, status] = await Promise.all([api.schedules(), api.scheduleStatus()]);
    if (body) {
      if (!list.ok) {
        body.replaceChildren(tableMessage(t("common.notAvailable", { detail: orUnknown(list.stderr || list.code) })));
      } else {
        const rows = String(list.stdout || "").trim().split(/\r?\n/).filter(Boolean).map(line => line.split("|"));
        if (!rows.length) {
          body.replaceChildren(tableMessage(t("sched.empty")));
        } else {
          body.replaceChildren(...rows.map(row => {
            const [name, days, start, end, down, up, enabled] = row;
            const tr = document.createElement("tr");
            for (const value of [name, scheduleDaysLabel(days), `${start}-${end} (${localTimeOf(start)}-${localTimeOf(end)} ${t("sched.local")})`, down, up, enabled === "1" ? t("sched.on") : t("sched.off")]) {
              const td = document.createElement("td");
              td.textContent = value;
              tr.appendChild(td);
            }
            const cell = document.createElement("td");
            const toggle = document.createElement("button");
            toggle.type = "button";
            toggle.textContent = enabled === "1" ? t("sched.disable") : t("sched.enable");
            toggle.addEventListener("click", async () => {
              try {
                busy(toggle, true);
                await runJob(t("job.scheduleToggle"), "schedules.sh", [enabled === "1" ? "disable" : "enable", name]);
                await refreshSchedules();
              } catch (error) {
                noticeError(error);
              } finally {
                busy(toggle, false);
              }
            });
            const remove = document.createElement("button");
            remove.type = "button";
            remove.className = "danger";
            remove.textContent = t("common.remove");
            remove.addEventListener("click", async () => {
              if (!remove.dataset.armed) {
                remove.dataset.armed = "1";
                remove.dataset.label = remove.textContent;
                remove.textContent = t("sched.confirmRemove", { name });
                clearTimeout(remove._disarmTimer);
                remove._disarmTimer = setTimeout(() => {
                  delete remove.dataset.armed;
                  if (remove.dataset.label) remove.textContent = remove.dataset.label;
                }, 6000);
                return;
              }
              clearTimeout(remove._disarmTimer);
              try {
                busy(remove, true);
                await runJob(t("job.scheduleRemove"), "schedules.sh", ["remove", name]);
                await refreshSchedules();
              } catch (error) {
                noticeError(error);
              } finally {
                busy(remove, false);
              }
            });
            cell.append(toggle, remove);
            tr.appendChild(cell);
            return tr;
          }));
        }
      }
    }
    if (now) {
      const text = status.ok ? String(status.stdout || "").trim() : "";
      const applied = /^name:\s*(.+)$/m.exec(text);
      const ends = /^ends_at:\s*(.+)$/m.exec(text);
      // A window that applied only partly is shown as such. The page must not
      // say "in force" when half of it never reached the kernel.
      const partly = /^partly applied:\s*(.+)$/m.exec(text);
      const line = applied
        ? t("sched.inForce", { name: applied[1], end: ends ? `${ends[1]} (${localTimeOf((ends[1].split(" ")[1] || "").slice(0, 5))} ${t("sched.local")})` : "?" })
        : t("sched.none");
      now.textContent = partly && applied ? `${line} ${t("sched.partly", { part: partly[1] })}` : line;
    }
  } catch (error) {
    if (body) body.replaceChildren(tableMessage(error.message));
  }
}

/* ---------- reports: the heaviest devices over a window ---------- */
// reports.sh top prints "device|down|up|drops" with a header line, sizes
// already formatted for a person. The page shows it as it comes: reformatting
// a number the report already rounded would be a second opinion nobody asked
// for.
async function refreshReport() {
  const body = $("reportRows");
  if (body) body.replaceChildren(tableMessage(t("common.loading")));
  try {
    const days = ($("reportDays") && $("reportDays").value) || "7";
    const read = await api.reportTop(days, 10);
    if (!body) return;
    if (!read.ok) {
      body.replaceChildren(tableMessage(t("common.notAvailable", { detail: orUnknown(read.stderr || read.code) })));
      return;
    }
    const lines = String(read.stdout || "").trim().split(/\r?\n/).filter(Boolean);
    const rows = lines.slice(1).map(line => line.split("|"));
    if (!rows.length) {
      body.replaceChildren(tableMessage(t("reports.empty")));
      return;
    }
    body.replaceChildren(...rows.map(row => {
      const tr = document.createElement("tr");
      for (const value of [row[0], row[1], row[2], row[3]]) {
        const td = document.createElement("td");
        td.textContent = value || "";
        tr.appendChild(td);
      }
      return tr;
    }));
  } catch (error) {
    if (body) body.replaceChildren(tableMessage(error.message));
  }
}

/* ---------- coverage: what this device can enforce ---------- */
// coverage.sh prints feature|state|detail, one line per feature. The state is
// translated, never shown as a raw token, and an unknown state is shown as
// unknown rather than folded into working.
async function refreshCoverage() {
  const body = $("coverageRows");
  if (body) body.replaceChildren(tableMessage(t("common.loading")));
  try {
    const read = await api.coverage();
    if (!body) return;
    if (!read.ok) {
      body.replaceChildren(tableMessage(t("common.notAvailable", { detail: orUnknown(read.stderr || read.code) })));
      return;
    }
    const rows = String(read.stdout || "").split(/\r?\n/).filter(Boolean).map(line => line.split("|"));
    if (!rows.length) {
      body.replaceChildren(tableMessage(t("coverage.empty")));
      return;
    }
    body.replaceChildren(...rows.map(row => {
      const tr = document.createElement("tr");
      const feature = document.createElement("td");
      feature.textContent = row[0] || "";
      const state = document.createElement("td");
      const stateKey = `coverage.state.${row[1] || "unknown"}`;
      state.textContent = t(stateKey);
      state.className = `coverage-${row[1] || "unknown"}`;
      const why = document.createElement("td");
      why.textContent = row[2] || "";
      tr.append(feature, state, why);
      return tr;
    }));
  } catch (error) {
    if (body) body.replaceChildren(tableMessage(error.message));
  }
}
/* ---------- fair share: the ceiling divided between online devices ---------- */
// fairshare.sh plan and status are reads; apply changes every device's limit,
// so the button arms first. The preview exists so a user can see the slice
// before it is real: the number that matters is what each phone gets, not the
// ceiling they typed.
// The sentence the card shows for a status read. Kept pure and exported so it
// can be tested without a browser: the card claimed "each to 2 devices" after a
// pass that reached one, and called a policy change a device change, and both
// were lines nobody could fail a test on.
export function fairshareStatusLine(text, t) {
  const body = String(text || "");
  const field = name => {
    const match = new RegExp(`^${name}:\\s*(.+)$`, "m").exec(body);
    return match ? match[1].trim() : "";
  };
  const carrying = field("carrying");
  const carryingCount = carrying ? carrying.split(" of ")[0] : field("devices");
  // When the policy carries a different rate from the one the state recorded,
  // the status names the applied rate and the recorded one separately. The
  // card shows the rate that is actually in the kernel, not the stale number.
  const applied = field("ceiling applied");
  const appliedRate = applied ? (applied.match(/^(\d+ kbit\/s)/) || [])[1] : "";
  const ceilingShown = appliedRate || field("ceiling");
  const line = t("fair.inForce", {
    share: field("share"),
    carrying: carryingCount,
    count: field("devices"),
    ceiling: ceilingShown,
  });
  let reason = "";
  if (/^stale: the policy changed/m.test(body)) reason = t("fair.stalePolicy");
  else if (/^stale:/m.test(body)) reason = t("fair.stale");
  const above = field("above");
  if (!above) return reason ? `${line} ${reason}` : line;
  // The status prints "above: 1 device(s) keep a limit above the share, so the
  // total can exceed the ceiling": a whole sentence, not a count. Taking the
  // number out of it is what keeps the card from pasting the sentence into the
  // slot where the number goes.
  const aboveMatch = /^(\d+)/.exec(above);
  const aboveCount = aboveMatch ? aboveMatch[1] : above;
  // Two facts decide the sentence, the same two the status reads off its
  // table: whether a policy is in force, and therefore whether anything applies
  // the ceiling at all. A policy ceiling is applied to traffic without its own
  // device limit, and a device with its own limit can exceed it; a ceiling with
  // no policy behind it is only a division target and is applied to nothing.
  // Three cases, the same two facts the status uses: a ceiling applied from a
  // policy that matches the recorded one ("ceiling applies:"), a policy rate
  // that differs from the recorded ceiling ("ceiling applied:"), and no policy
  // at all. The first two are applied ceilings and take the applied sentence;
  // the third is only a division target. Matching only "applies:" left the
  // differing-rate case printing the division-target sentence beside a status
  // that said the ceiling was applied.
  const appliedCeiling = /^ceiling applies: traffic without its own device limit/m.test(body) ||
    /^ceiling applied:/m.test(body);
  const capSentence = appliedCeiling ? t("fair.ceilingBinds") : t("fair.divisionTarget");
  const note = ` ${t("fair.aboveShare", { count: aboveCount })} ${capSentence}`;
  return reason ? `${line} ${reason}${note}` : `${line}${note}`;
}

async function refreshFairshare() {
  const now = $("fairNow");
  if (!now) return;
  try {
    const read = await api.fairshareStatus();
    if (!read.ok) {
      now.textContent = t("common.notAvailable", { detail: orUnknown(read.stderr || read.code) });
      return;
    }
    const text = String(read.stdout || "").trim();
    if (!text || text.indexOf("no fair share applied") === 0) {
      now.textContent = t("fair.none");
      return;
    }
    const field = name => {
      const match = new RegExp(`^${name}:\\s*(.+)$`, "m").exec(text);
      return match ? match[1].trim() : "";
    };
    const carrying = field("carrying");
    const carryingCount = carrying ? carrying.split(" of ")[0] : field("devices");
    const line = t("fair.inForce", { share: field("share"), carrying: carryingCount, count: field("devices"), ceiling: field("ceiling") });
    // Two different staleness reasons, and the card says which one it has: a
    // device set that moved is not the same as a policy that moved, and the
    // old line blamed the devices for both.
    let reason = "";
    if (/^stale: the policy changed/m.test(text)) reason = t("fair.stalePolicy");
    else if (/^stale:/m.test(text)) reason = t("fair.stale");
    now.textContent = fairshareStatusLine(text, t);
  } catch (error) {
    now.textContent = error.message;
  }
}

async function previewFairshare() {
  const rate = ($("fairRate") && $("fairRate").value ? $("fairRate").value.trim() : "");
  const read = await api.fairsharePlan(rate);
  setText("fairOut", read.ok ? String(read.stdout || "") : t("common.notAvailable", { detail: orUnknown(read.stderr || read.code) }));
}

async function runDoctor() {
  const button = $("runDoctor");
  try {
    busy(button, true);
    setText("doctorOut", t("diag.runningChecks"));
    setText("doctorOut", await runJob(t("job.runningDoctor"), "doctor.sh", []));
  } catch (error) {
    setText("doctorOut", error.message);
  } finally {
    busy(button, false);
  }
}

// A section that has no pill of its own still belongs to one: the device page
// is reached from the device list, so Devices stays marked while it is open.
// Without that the page looks like it belongs to no section at all.
export function tabForSection(name) {
  return name === "device" ? "devices" : name;
}

// Refresh only the open page. A screen switch is navigation, not a refresh
// command; same-page reads share one in-flight promise so a timer and a tap
// cannot queue duplicate bridge calls.
const pageRefreshes = new Map();
let lightTimer = null;

function coalescedRefresh(key, task, options = {}) {
  const running = pageRefreshes.get(key);
  if (running) {
    if (options.freshDevices && !running.freshDevices) {
      const refreshAgain = () => coalescedRefresh(key, task, options);
      return running.promise.then(refreshAgain, refreshAgain);
    }
    return running.promise;
  }
  const entry = { freshDevices: Boolean(options.freshDevices), promise: null };
  const promise = Promise.resolve().then(task).finally(() => {
    if (pageRefreshes.get(key) === entry) pageRefreshes.delete(key);
  });
  entry.promise = promise;
  pageRefreshes.set(key, entry);
  return promise;
}

function refreshPage(name, { automatic = false, freshDevices = false } = {}) {
  if (automatic && name === "admin") return Promise.resolve();
  return coalescedRefresh(name, async () => {
    if (name === "dashboard") {
      await refreshDashboard();
      await Promise.all([refreshKernel(), refreshOffloadState()]);
    } else if (name === "bandwidth") {
      await refreshUndo();
    } else if (name === "devices") {
      await refreshDevices({ fresh: freshDevices });
      await refreshClients();
    } else if (name === "portal") {
      await refreshPortal();
    } else if (name === "bandwidth") {
      await refreshFairshare();
    } else if (name === "analytics") {
      await Promise.all([refreshAnalytics(), refreshTrafficDevices(), refreshReport()]);
    } else if (name === "quotas") {
      await refreshQuotas();
    } else if (name === "groups") {
      await refreshGroups();
    } else if (name === "bandwidth") {
      await refreshSchedules();
    } else if (name === "admin") {
      await Promise.all([refreshAdmin(), refreshEnvironment(), refreshQuotas(), refreshAudit(), refreshCoverage()]);
    } else if (name === "display") {
      paintPrefControls();
    }
  }, { freshDevices });
}

function lightRefresh() {
  if (document.visibilityState !== "visible") return;
  if (bridgeBusy()) return;
  const section = document.querySelector("section.active");
  if (!section || ["bandwidth", "device", "admin", "settings", "display"].includes(section.id)) return;
  if (document.querySelector('[aria-busy="true"]')) return;
  void refreshPage(section.id, { automatic: true, freshDevices: false });
}

function startLightRefresh() {
  if (lightTimer) clearInterval(lightTimer);
  lightTimer = null;
  if (typeof document === "undefined" || !document.addEventListener) return;
  const seconds = Number(prefsApi().get().refreshSeconds || 0);
  if (!seconds) return;
  lightTimer = setInterval(lightRefresh, seconds * 1000);
  // The node harnesses import this module to test it. A live interval would
  // hold their event loop open, so the timer never keeps a non-browser process alive.
  if (lightTimer && typeof lightTimer.unref === "function") lightTimer.unref();
}

function activateTab(name) {
  const current = document.querySelector("section.active")?.id;
  const marked = tabForSection(name);
  const sectionSelect = document.querySelector("[data-tab-select]");
  if (sectionSelect && Array.from(sectionSelect.options).some(option => option.value === marked)) sectionSelect.value = marked;
  if (current === name) return;
  document.querySelectorAll(".tab").forEach(tab => {
    const active = tab.dataset.tab === marked;
    tab.classList.toggle("active", active);
    if (active) tab.setAttribute("aria-current", "page");
    else tab.removeAttribute("aria-current");
  });
  document.querySelectorAll("section").forEach(section => section.classList.toggle("active", section.id === name));
  const heading = document.querySelector(`#${name} .page-heading h2`);
  if (heading) {
    heading.setAttribute("tabindex", "-1");
    heading.focus();
  }
  void refreshPage(name, { freshDevices: false });
}

/* ---------- shared formatting for measured values ---------- */

// A token, not display text: the kernel and the backend answer with these
// words, the page translates them at render through kernelLabel() and
// common.unknown, and no parser ever compares a translated string.
const UNKNOWN = "unknown";

// A value that was not measured is "unknown", never blank and never zero.
// A byte count that was not printed is unknown, never "0 B": a missing
// field must not read as "this device used nothing".
export function bytesCell(value) {
  const text = String(value ?? "").trim();
  if (!text || text === "-" || !/^\d+$/.test(text)) return t("common.unknown");
  return formatBytes(Number(text));
}

export function orUnknown(value) {
  const text = String(value ?? "").trim();
  return text ? text : t("common.unknown");
}

// Every reading carries its age: a number with no age on it is how a stale
// reading turns into a false statement.
export function ageText(epochMs) {
  if (!epochMs) return t("age.notReadYet");
  const seconds = Math.max(0, Math.round((Date.now() - epochMs) / 1000));
  if (seconds < 5) return t("age.justNow");
  if (seconds < 90) return t("age.secondsAgo", { n: seconds });
  const minutes = Math.round(seconds / 60);
  if (minutes < 90) return t("age.minutesAgo", { n: minutes });
  return t("age.hoursAgo", { n: Math.round(minutes / 60) });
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

// The kernel answers with fixed tokens (kept / none / broken / unknown and
// in-place / broken / none / unknown). They stay tokens in the code and are
// translated only at render, so a translated page cannot change what the
// parser compares.
export function kernelLabel(token, kind = "value") {
  const text = String(token || "").trim();
  if (!text) return t("common.unknown");
  const key = `kernel.${kind}.${text}`;
  const label = t(key);
  return label === key ? text : label;
}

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
  const iface = currentIface;
  if (!iface) {
    setText("kernelUp", t("common.unknown"));
    setText("kernelDown", t("common.unknown"));
    setText("kernelStateVerdict", t("kernel.noHotspot"));
    setAge("kernelReadAt", 0);
    return;
  }
  try {
    const result = await api.kernelState(iface);
    const parsed = parseKernelState(result.stdout);
    setText("kernelUp", kernelLabel(parsed.upload));
    setText("kernelDown", kernelLabel(parsed.download));
    setText("kernelStateVerdict", kernelLabel(parsed.verdict, "verdict"));
    setAge("kernelReadAt", Date.now());
  } catch (error) {
    setText("kernelUp", t("common.unknown"));
    setText("kernelDown", t("common.unknown"));
    setText("kernelStateVerdict", error.message || t("common.unknown"));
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
    setText("offloadRestart", restart.code === 0 ? t("common.yes") : (restart.code === 1 ? t("common.no") : t("common.unknown")));
    const verdict = String(connectivity.stdout || "").trim();
    setText("connectivityOut", verdict ? verdict.replace(/\|/g, " — ") : (connectivity.ok ? t("common.unknown") : t("common.notTested")));
    setAge("offloadReadAt", Date.now());
  } catch (error) {
    setText("offloadRestart", t("common.unknown"));
    setText("connectivityOut", t("common.unknown"));
    setAge("offloadReadAt", 0);
  }
}

/* ---------- clients seen by the hotspot ---------- */
// hotspot.sh list: ip|mac|state|iface|family
async function refreshClients() {
  try {
    const result = await api.hotspotClients();
    const rows = String(result.stdout || "").trim().split(/\r?\n/).filter(Boolean).map(line => line.split("|"));
    fillTable("clientRows", rows, result.ok ? t("clients.empty") : t("common.notAvailable", { detail: orUnknown(result.stderr || result.code) }), 5, row => row);
    setAge("clientReadAt", Date.now());
  } catch (error) {
    fillTable("clientRows", [], error.message || t("common.unknown"), 5, row => row);
    setAge("clientReadAt", 0);
  }
}

/* ---------- captive portal: who is through the gate, and who is waiting ---- */

// portal.sh status answers one line of key=value pairs. Splitting on the first
// "=" only keeps a value that itself contains one.
function portalFields(text) {
  const out = {};
  String(text || "").trim().split(/\s+/).forEach(part => {
    const at = part.indexOf("=");
    if (at > 0) out[part.slice(0, at)] = part.slice(at + 1);
  });
  return out;
}

// A word the script prints, translated at render and never compared. An
// unknown word is shown as it came, which is what the engine does too.
function portalWord(value) {
  return enumLabel("portal.enum", value);
}

// The portal is off by default, so this is the control that puts the gate on a
// hotspot at all. It writes the setting and re-reads; the supervisor's next
// cycle arms the gate, which is why the button says "switch on" and not "armed".
async function togglePortal(button) {
  const wanted = button && button.dataset.next === "1" ? "1" : "0";
  try {
    busy(button, true);
    await api.setSetting("portal", wanted);
    notice(t(wanted === "1" ? "portal.switchedOn" : "portal.switchedOff"), "ok");
    await refreshPortal();
  } catch (error) {
    noticeError(error);
  } finally {
    busy(button, false);
  }
}

async function deletePortalDevice(mac, button) {
  try {
    busy(button, true);
    await runJob(t("job.deletingDevice"), "portal.sh", ["delete", assertMAC(mac)]);
    notice(t("portal.deleted", { mac }), "ok");
    await refreshPortal();
  } catch (error) {
    noticeError(error);
  } finally {
    busy(button, false);
  }
}

async function refreshPortal() {
  const stateCell = $("portalState");
  const rulesCell = $("portalRules");
  const serverCell = $("portalServer");
  const v6Cell = $("portalV6");
  const enabledCell = $("portalEnabled");

  // One call for all three reads. The first one after a page load comes out of
  // the bundled startup section, so opening the tab costs no extra root exec;
  // after that (the Refresh button) the same call issues the reads itself.
  let data;
  try {
    data = await api.portal();
  } catch (error) {
    data = { ok: false, detail: error.message || UNKNOWN, status: "", list: "", pending: "" };
  }
  const detail = data.detail || UNKNOWN;

  if (data.status) {
    const fields = portalFields(data.status);
    if (stateCell) stateCell.textContent = portalWord(fields.state || "down");
    if (rulesCell) rulesCell.textContent = portalWord(fields.rules || "unknown");
    if (serverCell) serverCell.textContent = portalWord(fields.server || "unknown");
    if (v6Cell) v6Cell.textContent = portalWord(fields.v6 || "unavailable");
    if (enabledCell) enabledCell.textContent = portalWord(fields.enabled || "no");
  } else {
    // The banner already says why in full; the row stays a word so the table
    // keeps its shape, with the reason one hover away. The fallback word comes
    // from the dictionary too: "unknown" left raw turned the Arabic page
    // half-English at the moment something was wrong.
    if (stateCell) { stateCell.textContent = portalWord("unavailable"); stateCell.title = detail; }
    if (rulesCell) rulesCell.textContent = portalWord("unknown");
    if (serverCell) serverCell.textContent = portalWord("unknown");
    if (v6Cell) v6Cell.textContent = portalWord("unknown");
    if (enabledCell) enabledCell.textContent = portalWord("unknown");
  }

  const rows = String(data.list || "").trim().split(/\r?\n/).filter(Boolean).map(line => line.split("|")).filter(row => row.length >= 5);
  const body = $("portalRows");
  if (body) {
    body.replaceChildren();
    if (!rows.length) {
      body.replaceChildren(tableMessage(data.ok ? t("portal.empty") : detail));
    } else {
      const labels = tableLabels(body);
      rows.forEach(row => {
        const [mac, label, first, last, state] = row;
        const tr = document.createElement("tr");
        if (state === "revoked") tr.className = "offline";
        [mac, label, ageText(Number(first) * 1000), ageText(Number(last) * 1000)].forEach((value, index) => {
          const td = document.createElement("td");
          td.dataset.label = labels[index] || "";
          td.textContent = orUnknown(value);
          tr.appendChild(td);
        });
        const stateTd = document.createElement("td");
        stateTd.dataset.label = labels[4] || "";
        stateTd.textContent = portalWord(state);
        tr.appendChild(stateTd);
        const actionTd = document.createElement("td");
        actionTd.dataset.label = labels[5] || "";
        // Delete removes the record outright, so it is offered on every
        // row, revoked ones included: those are exactly the rows a delete
        // exists to clear away.
        const button = document.createElement("button");
        button.type = "button";
        button.className = "danger";
        button.textContent = t("portal.delete");
        button.setAttribute("aria-label", t("portal.deleteAria", { mac }));
        button.addEventListener("click", () => deletePortalDevice(mac, button));
        actionTd.appendChild(button);
        tr.appendChild(actionTd);
        body.appendChild(tr);
      });
    }
  }

  // The state that matters when something looks wrong: a device on the hotspot
  // that has not pressed the button. It is its own answer here rather than
  // something the reader works out by comparing two tables.
  const pendingRows = String(data.pending || "").trim().split(/\r?\n/).filter(Boolean).map(line => line.split("|"));
  fillTable("portalPendingRows", pendingRows, data.ok ? t("portal.pendingEmpty") : detail, 3, row => [row[0], row[1], portalWord(row[2])]);

  // The switch shows the action, not the state: the state is the row above it.
  const toggle = $("portalToggle");
  if (toggle) {
    const on = data.status ? (portalFields(data.status).enabled || "no") === "yes" : false;
    toggle.dataset.next = on ? "0" : "1";
    toggle.textContent = t(on ? "portal.switchOff" : "portal.switchOn");
    if (!toggle.dataset.wired) {
      toggle.addEventListener("click", () => togglePortal(toggle));
      toggle.dataset.wired = "1";
    }
  }

  const status = portalFields(data.status);
  const preview = $("portalPreview");
  const trial = $("portalTrial");
  if (preview && trial) {
    preview.hidden = status.state !== "preview";
    const url = $("portalPreviewUrl");
    if (url) url.textContent = status.gateway && status.gateway !== "none" ? `http://${status.gateway}/cgi-bin/register` : "";
    const hint = $("portalTrialHint");
    if (hint) hint.hidden = status.trial !== "yes";
    const method = $("portalMethod");
    if (method) {
      const methods = ["redirect", "dnat-gateway", "dnat-loopback", "redirect-altport", "redirect-all", "probe", "probe-ips", "all-http-redirect"];
      if (methods.includes(status.method)) method.value = status.method;
      method.disabled = status.trial === "yes";
      const methodHint = $("portalMethodHint");
      const methodHints = {
        "redirect": "portal.methodHint.redirect",
        "dnat-gateway": "portal.methodHint.dnat-gateway",
        "dnat-loopback": "portal.methodHint.dnat-loopback",
        "redirect-altport": "portal.methodHint.redirect-altport",
        "redirect-all": "portal.methodHint.redirect-all",
        "probe": "portal.methodHint.probe",
        "probe-ips": "portal.methodHint.probe-ips",
        "all-http-redirect": "portal.methodHint.all-http-redirect",
      };
      if (methodHint) methodHint.textContent = t(methodHints[method.value] || methodHints.redirect);
      if (!method.dataset.wired) {
        method.addEventListener("change", async () => {
          try {
            await api.setSetting("portal_method", method.value);
            if (methodHint) methodHint.textContent = t(methodHints[method.value] || methodHints.redirect);
            notice(t("portal.methodSaved", { method: method.value }), "ok");
          } catch (error) {
            noticeError(error);
          }
        });
        method.dataset.wired = "1";
      }
    }
    const reply = $("portalReply");
    if (reply) {
      reply.value = status.reply === "302" ? "302" : "200";
      reply.disabled = status.trial === "yes";
      if (!reply.dataset.wired) {
        reply.addEventListener("change", async () => {
          try {
            await api.setSetting("portal_reply", reply.value);
            notice(t("portal.replySaved", { reply: reply.value }), "ok");
          } catch (error) {
            noticeError(error);
          }
        });
        reply.dataset.wired = "1";
      }
    }
    trial.textContent = t(status.trial === "yes" ? "portal.previewStop" : "portal.previewStart");
    trial.disabled = status.trial !== "yes" && (!status.receipt || status.receipt === "none");
    trial.onclick = async () => {
      try {
        busy(trial, true);
        const picked = $("portalMethod");
        const args = status.trial === "yes" ? ["trial-stop"] : ["trial", assertMAC(status.receipt), picked ? picked.value : "redirect"];
        await runJob(t(status.trial === "yes" ? "portal.previewStop" : "portal.previewStart"), "portal.sh", args);
        await refreshPortal();
      } catch (error) {
        busy(trial, false);
        noticeError(error);
      }
    };
  }
  setAge("portalReadAt", Date.now());
  if (preview && !preview.hidden) fillTrialReport();
}

// The trial report is the only thing that tells a failed interception apart
// from a trial that never ran, so it is shown where the button is, in three
// short lines rather than a wall of counters. It is read only when the preview
// block is visible, so nothing polls it elsewhere.
function parseReport(text) {
  const out = {};
  String(text || "").split("\n").forEach(line => {
    const at = line.indexOf("=");
    if (at > 0) out[line.slice(0, at)] = line.slice(at + 1);
  });
  return out;
}

function trialCounterValue(value) {
  const raw = String(value || "").trim();
  if (!raw || raw === "unavailable") return t("portal.trialCounterUnavailable");
  const match = raw.match(/^(\d+)\s+(\d+)$/);
  return match ? t("portal.trialCounterValue", { packets: match[1], bytes: match[2] }) : raw;
}

async function fillTrialReport() {
  const box = $("portalTrialReport");
  const live = $("portalTrialLive");
  const counters = $("portalTrialCounters");
  const macs = $("portalTrialMacs");
  if (!box || !live || !counters || !macs) return;
  let report;
  try {
    report = parseReport(await runJob(t("job.readingPortal"), "portal.sh", ["trial-report"]));
  } catch (error) {
    // Hiding the box on a failed read made a broken panel look like a quiet
    // one. Say what happened instead.
    box.hidden = false;
    live.textContent = t("portal.trialReadFailed", { detail: error.message });
    counters.textContent = "";
    macs.textContent = "";
    return;
  }
  const ruleLabel = value => t(value === "present" ? "portal.trialRulePresent" : value === "absent" ? "portal.trialRuleAbsent" : "portal.trialRuleUnknown");
  const armed = t(report.trial_armed === "yes" ? "portal.trialStateArmed" : "portal.trialStateNotArmed");
  const remaining = /^\d+$/.test(String(report.trial_seconds_left || ""))
    ? t("portal.trialSecondsLeft", { seconds: report.trial_seconds_left })
    : t(report.trial_seconds_left === "none" ? "portal.trialTimeNone" : "portal.trialTimeUnknown");
  live.textContent = t("portal.trialLiveStatus", {
    armed,
    rule: ruleLabel(report.trial_rule),
    control: ruleLabel(report.trial_control_rule),
    target: ruleLabel(report.trial_target_rule),
    remaining,
  });
  counters.textContent = t("portal.trialCounters", {
    raw: trialCounterValue(report.trial_raw),
    nat: trialCounterValue(report.trial_nat),
    redirect: trialCounterValue(report.trial_redirect),
    control: trialCounterValue(report.trial_control),
    dns: trialCounterValue(report.trial_dns),
    https: trialCounterValue(report.trial_https),
  });
  macs.textContent = t("portal.trialMacs", {
    receipt: report.receipt_mac || "-",
    trial: report.trial_mac || "-",
  }) + (report.trial_method && report.trial_method !== "none" ? " · " + report.trial_method : "")
    + (report.trial_reply && report.trial_reply !== "none" ? " · " + t("portal.trialReply", {
      reply: report.trial_reply,
      registered: report.trial_device_registered || "-",
    }) : "");
}

/* ---------- undo: the point the last change left behind ---------- */
// qos_engine.sh undo-info prints four lines: change, age, state, files. The
// card shows them as one sentence, and the button arms before it runs: an
// undo is a state change, so it never happens on a single tap.
function undoPointFrom(text) {
  const out = { change: "", age: "", state: "", files: "" };
  for (const line of String(text || "").split(/\r?\n/)) {
    const match = /^(change|age|state|files):\s?(.*)$/.exec(line);
    if (match) out[match[1]] = match[2];
  }
  return out;
}

async function refreshUndo() {
  const state = $("undoState");
  const button = $("undoLast");
  if (!state) return;
  try {
    const read = await api.undoInfo();
    if (!read.ok) {
      state.textContent = t("common.notAvailable", { detail: orUnknown(read.stderr || read.code) });
      if (button) button.disabled = true;
      return;
    }
    const point = undoPointFrom(read.stdout);
    if (!point.change) {
      state.textContent = t("undo.none");
      if (button) button.disabled = true;
      return;
    }
    state.textContent = t("undo.point", { change: point.change, age: point.age, state: point.state });
    if (button) {
      button.disabled = point.state.indexOf("expired") === 0;
      button.dataset.armed = "";
      button.textContent = t("undo.button");
    }
  } catch (error) {
    state.textContent = error.message;
  }
}

/* ---------- audit trail: what changed, and who asked ---------- */
// audit.sh show prints newest first: "[ts] source | action | detail".
// The page shows the trail as it is recorded and never writes to it.
const AUDIT_LINE = /^\[(.+?)\]\s+(\S+)\s+\|\s+(\S+)\s+\|\s?(.*)$/;

function parseAuditLine(line) {
  const match = AUDIT_LINE.exec(line);
  if (!match) return null;
  return { time: match[1], source: match[2], action: match[3], detail: match[4] };
}

async function refreshAudit() {
  const body = $("auditRows");
  if (body) body.replaceChildren(tableMessage(t("common.loading")));
  try {
    const out = await api.auditTrail(50);
    if (!body) return;
    const rows = String(out || "").split(/\r?\n/).map(parseAuditLine).filter(Boolean);
    if (!rows.length) {
      body.replaceChildren(tableMessage(t("diag.auditEmpty")));
      return;
    }
    body.replaceChildren(...rows.map(row => {
      const tr = document.createElement("tr");
      for (const value of [row.time, row.source, row.action, row.detail]) {
        const td = document.createElement("td");
        td.textContent = value;
        tr.appendChild(td);
      }
      return tr;
    }));
  } catch (error) {
    if (body) body.replaceChildren(tableMessage(error.message));
  }
}

/* ---------- groups: a named set of devices with one rate ---------- */
// groups.sh list prints name|members|created. The rate is a second read per
// group, because list does not carry it and a group with no rate is a real,
// valid group. Rows are built by hand rather than through fillTable: each row
// owns a rate input and three buttons, which a plain cell map cannot express.
async function refreshGroups() {
  const body = $("groupRows");
  if (body) body.replaceChildren(tableMessage(t("common.loading")));
  try {
    const list = await api.groups();
    if (!body) return;
    body.replaceChildren();
    if (!list.ok) {
      body.replaceChildren(tableMessage(t("common.notAvailable", { detail: orUnknown(list.stderr || list.code) })));
      return;
    }
    const rows = String(list.stdout || "").trim().split(/\r?\n/).filter(Boolean).map(line => line.split("|"));
    if (!rows.length) {
      body.replaceChildren(tableMessage(t("groups.empty")));
      return;
    }
    for (const row of rows) {
      const name = row[0];
      const count = row[1] || "0";
      let rate = "";
      try {
        const read = await api.groupRate(name);
        rate = String(read.stdout || "").trim();
      } catch (error) {
        rate = "";
      }
      const tr = document.createElement("tr");
      const nameCell = document.createElement("td");
      nameCell.textContent = name;
      const countCell = document.createElement("td");
      countCell.textContent = count;
      const rateCell = document.createElement("td");
      const rateInput = document.createElement("input");
      rateInput.className = "rate-inline";
      rateInput.placeholder = t("groups.ratePlaceholder");
      rateInput.value = rate;
      rateCell.appendChild(rateInput);
      const actionCell = document.createElement("td");
      const actionRow = document.createElement("div");
      actionRow.className = "row";
      const save = document.createElement("button");
      save.type = "button";
      save.className = "primary";
      save.textContent = t("groups.saveRate");
      save.addEventListener("click", async () => {
        try {
          busy(save, true);
          notice(await runJob(t("job.savingGroupRate", { name }), "groups.sh", ["set-rate", name, assertRate(rateInput.value)]), "ok");
          await refreshGroups();
        } catch (error) {
          noticeError(error);
        } finally {
          busy(save, false);
        }
      });
      const apply = document.createElement("button");
      apply.type = "button";
      apply.textContent = t("groups.apply");
      apply.addEventListener("click", async () => {
        try {
          busy(apply, true);
          notice(await runJob(t("job.applyingGroupRate", { name }), "groups.sh", ["apply", name]), "ok");
          await refreshGroups();
        } catch (error) {
          noticeError(error);
        } finally {
          busy(apply, false);
        }
      });
      const remove = document.createElement("button");
      remove.type = "button";
      remove.className = "danger";
      remove.textContent = t("common.remove");
      // Deleting a group is not a rate change: it drops the memberships too,
      // so it arms first and says what it removes, like the bulk clear.
      remove.addEventListener("click", async () => {
        if (!remove.dataset.armed) {
          remove.dataset.armed = "1";
          remove.dataset.label = remove.textContent;
          remove.textContent = t("groups.confirmDelete", { name, count });
          clearTimeout(remove._disarmTimer);
          remove._disarmTimer = setTimeout(() => {
            delete remove.dataset.armed;
            if (remove.dataset.label) remove.textContent = remove.dataset.label;
          }, 6000);
          return;
        }
        clearTimeout(remove._disarmTimer);
        delete remove.dataset.armed;
        if (remove.dataset.label) remove.textContent = remove.dataset.label;
        try {
          busy(remove, true);
          notice(await runJob(t("job.deletingGroup", { name }), "groups.sh", ["delete", name]), "ok");
          await refreshGroups();
        } catch (error) {
          noticeError(error);
        } finally {
          busy(remove, false);
        }
      });
      actionRow.append(save, apply, remove);
      actionCell.appendChild(actionRow);
      tr.append(nameCell, countCell, rateCell, actionCell);
      body.appendChild(tr);
    }
    setAge("groupReadAt", Date.now());
  } catch (error) {
    if (body) body.replaceChildren(tableMessage(t("common.notAvailable", { detail: error.message })));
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
  return t("quotas.usageSubset", { shown, total });
}

// quotas.sh list prints the config rows: mac|period|down_bytes|up_bytes|action|throttle_kbps|cycle_day
// quotas.sh usage prints one line per device; it is shown verbatim rather than
// sliced into columns, so no field is guessed.
async function refreshQuotas() {
  try {
    const list = await api.quotaList();
    const rows = String(list.stdout || "").trim().split(/\r?\n/).filter(Boolean).map(line => line.split("|"));
    fillTable("quotaRows", rows, list.ok ? t("quotas.empty") : t("common.notAvailable", { detail: orUnknown(list.stderr || list.code) }), 7, row => [
      row[0], enumLabel("quotas.period", row[1]), bytesCell(row[2]), bytesCell(row[3]), enumLabel("quotas.action", row[4]), row[5], row[6]
    ]);
    const usageLines = [];
    const page = rows.slice(0, quotaUsageLimit);
    for (const row of page) {
      try {
        const usage = await api.quotaUsageRaw(row[0]);
        const text = String(usage.stdout || "").trim();
        if (text) usageLines.push(text);
        else if (!usage.ok) usageLines.push(t("quotas.noUsageRow", { mac: row[0], code: usage.code }));
      } catch (error) {
        usageLines.push(`${row[0]}: ${error.message}`);
      }
    }
    setText("quotaUsageOut", usageLines.length ? usageLines.join("\n") : t("quotas.noUsageRows"));
    const note = usageSubsetNote(page.length, rows.length);
    setText("quotaUsageSubset", note || t("quotas.usageAll"));
    const more = $("quotaUsageMore");
    if (more) {
      more.hidden = !note;
      more.textContent = note ? t("quotas.showAll", { total: rows.length }) : "";
    }
    setAge("quotaReadAt", Date.now());
  } catch (error) {
    fillTable("quotaRows", [], error.message || t("common.unknown"), 7, row => row);
    setAge("quotaReadAt", 0);
  }
}

/* ---------- per-device traffic: day|mac|down|up|dropped ---------- */
async function refreshTrafficDevices() {
  try {
    const result = await api.analyticsDevices();
    const rows = String(result.stdout || "").trim().split(/\r?\n/).filter(Boolean).map(line => line.split("|"));
    fillTable("trafficDeviceRows", rows.slice(-30).reverse(), result.ok ? t("traffic.empty") : t("common.notAvailable", { detail: orUnknown(result.stderr || result.code) }), 5, row => [
      row[0], row[1], bytesCell(row[2]), bytesCell(row[3]), row[4]
    ]);
    setAge("trafficDeviceReadAt", Date.now());
  } catch (error) {
    fillTable("trafficDeviceRows", [], error.message || t("common.unknown"), 5, row => row);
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
    fillTable("envRows", rows, result.ok ? t("diag.envEmpty") : t("common.notAvailable", { detail: orUnknown(result.stderr || result.code) }), 2, row => row);
    setAge("envReadAt", Date.now());
  } catch (error) {
    fillTable("envRows", [], error.message || t("common.unknown"), 2, row => row);
    setAge("envReadAt", 0);
  }
}

/* ---------- display settings ---------- */
// Theme, language, visual identity, navigation pattern and glass effects are page state, kept in this app's own
// browser storage by prefs.js. Nothing here writes a module config file:
// display preferences are not module settings, and database.sh only accepts
// the module's own files.
function prefsApi() {
  return globalThis.__scgkegPrefs || {
    get: () => ({ theme: "dark", lang: "en", design: "legacy", navigation: "tabs", effects: "reduced", refreshSeconds: 30 }),
    set: () => ({})
  };
}

function updateHorizontalNavCue() {
  const nav = document.querySelector(".app-nav");
  const sidebar = nav?.closest(".sidebar");
  if (!nav || !sidebar) return;
  const navigation = prefsApi().get().navigation;
  if ((navigation !== "dock" && navigation !== "lanes") || nav.scrollWidth <= nav.clientWidth + 1) {
    sidebar.dataset.navMore = "none";
    return;
  }
  const tabs = nav.querySelectorAll(".tab");
  if (tabs.length < 2) {
    sidebar.dataset.navMore = "none";
    return;
  }
  const navRect = nav.getBoundingClientRect();
  const firstRect = tabs[0].getBoundingClientRect();
  const lastRect = tabs[tabs.length - 1].getBoundingClientRect();
  const rtl = document.documentElement.dir === "rtl";
  const canScrollStart = rtl ? firstRect.right > navRect.right + 1 : firstRect.left < navRect.left - 1;
  const canScrollEnd = rtl ? lastRect.left < navRect.left - 1 : lastRect.right > navRect.right + 1;
  sidebar.dataset.navMore = canScrollStart && canScrollEnd ? "both" : canScrollEnd ? "end" : canScrollStart ? "start" : "none";
}

function paintPrefControls() {
  const prefs = prefsApi().get();
  const lang = $("prefLang");
  if (lang) lang.value = prefs.lang;
  const autoRefresh = $("autoRefresh");
  if (autoRefresh) autoRefresh.value = String(prefs.refreshSeconds);
  document.querySelectorAll("[data-theme-choice]").forEach(button => {
    button.setAttribute("aria-pressed", button.dataset.themeChoice === prefs.theme ? "true" : "false");
  });
  document.querySelectorAll("[data-design-choice]").forEach(button => {
    button.setAttribute("aria-pressed", button.dataset.designChoice === prefs.design ? "true" : "false");
  });
  document.querySelectorAll("[data-navigation-choice]").forEach(button => {
    button.setAttribute("aria-pressed", button.dataset.navigationChoice === prefs.navigation ? "true" : "false");
  });
  document.querySelectorAll("[data-effects-choice]").forEach(button => {
    button.setAttribute("aria-pressed", button.dataset.effectsChoice === prefs.effects ? "true" : "false");
  });
  updateHorizontalNavCue();
}

function announceSaved() {
  const stamp = $("displaySaved");
  if (stamp) stamp.textContent = t("display.saved");
}

// A language change re-renders through the same functions that drew the page
// first: the static markup through applyToDom, and every live value by
// re-running the refresh for the tab on screen. Patching text in place would
// leave values rendered by the old language next to the new one.
async function relanguage() {
  const active = document.querySelector("section.active")?.id || "dashboard";
  applyToDom();
  paintPrefControls();
  if (active === "device") await refreshDeviceDetail();
  else await refreshPage(active, { freshDevices: false });
  redrawLast();
}

function bindDisplaySettings() {
  $("prefLang")?.addEventListener("change", async event => {
    const value = event.currentTarget.value;
    prefsApi().set({ lang: value });
    setLang(value);
    await relanguage();
    announceSaved();
  });
  document.querySelectorAll("[data-theme-choice]").forEach(button => {
    button.addEventListener("click", () => {
      prefsApi().set({ theme: button.dataset.themeChoice });
      paintPrefControls();
      redrawLast();
      announceSaved();
    });
  });
  document.querySelectorAll("[data-design-choice]").forEach(button => {
    button.addEventListener("click", () => {
      prefsApi().set({ design: button.dataset.designChoice });
      paintPrefControls();
      redrawLast();
      announceSaved();
    });
  });
  document.querySelectorAll("[data-navigation-choice]").forEach(button => {
    button.addEventListener("click", () => {
      prefsApi().set({ navigation: button.dataset.navigationChoice });
      paintPrefControls();
      redrawLast();
      announceSaved();
    });
  });
  document.querySelectorAll("[data-effects-choice]").forEach(button => {
    button.addEventListener("click", () => {
      prefsApi().set({ effects: button.dataset.effectsChoice });
      paintPrefControls();
      announceSaved();
    });
  });
  $("autoRefresh")?.addEventListener("change", event => {
    prefsApi().set({ refreshSeconds: Number(event.currentTarget.value) });
    startLightRefresh();
    paintPrefControls();
    announceSaved();
  });
}

/* ---------- device detail page ---------- */
// normalizeDevice() is the single place a device row becomes a record. The
// list row and this page both render that record, and the record holds raw
// values only: every word is looked up at render time, so switching language
// cannot leave a label from the previous language sitting in a stored record.
export function normalizeDevice(row) {
  const [id, ip, mac, state, iface, policy, quota, lastSeen, timer, vendor, name, badge] = row;
  const text = value => String(value ?? "").trim();
  return {
    id: text(id),
    ip: text(ip),
    mac: text(mac),
    state: text(state),
    offline: text(state) === "offline",
    iface: text(iface),
    policy: text(policy),
    quota: text(quota),
    timer: text(timer),
    lastSeen: Number(lastSeen || 0),
    vendor: text(vendor),
    name: text(name),
    badge: text(badge)
  };
}

export function deviceIdentityText(record) {
  const parts = [];
  if (record.vendor && record.vendor !== "Unknown") parts.push(record.vendor);
  if (record.name) parts.push(record.name);
  let text = parts.join(" · ");
  if (record.badge && record.badge !== "unknown") {
    const badge = enumLabel("devices.badge", record.badge);
    text += text ? ` (${badge})` : `(${badge})`;
  }
  return text || t("devices.unknownDevice");
}

export function devicePolicyText(record) {
  if (!record.policy) return t("common.unknown");
  return record.policy === "1kps" ? t("devices.softBlocked") : record.policy;
}

export function deviceQuotaText(record) {
  const value = record.quota;
  return !value || value === "-" || value === "none" ? t("devices.noQuota") : value;
}

export function deviceTimerText(record) {
  return !record.timer || record.timer === "-" ? t("devices.noTimer") : record.timer;
}

let currentDevice = null;

function detailField(labelKey, value) {
  const wrap = document.createElement("div");
  wrap.className = "detail-field";
  const k = document.createElement("span");
  k.className = "k";
  k.textContent = t(labelKey);
  const v = document.createElement("span");
  v.className = "v";
  v.textContent = value;
  wrap.append(k, v);
  return wrap;
}

function detailBlock(titleKey, id) {
  const box = document.createElement("div");
  box.className = "detail-block";
  const heading = document.createElement("h2");
  heading.className = "sub";
  heading.textContent = t(titleKey);
  box.appendChild(heading);
  if (id) box.id = id;
  return box;
}

function devicePage(record) {
  const body = $("deviceBody");
  if (!body) return;
  body.replaceChildren();
  const title = $("deviceTitle");
  if (title) title.textContent = record.id || record.mac || t("device.title");

  const identity = detailBlock("device.identity");
  const kv = document.createElement("div");
  kv.className = "kv";
  kv.append(
    detailField("device.fields.mac", orUnknown(record.mac)),
    detailField("device.fields.ip", orUnknown(record.ip)),
    detailField("device.fields.vendor", record.vendor && record.vendor !== "Unknown" ? record.vendor : t("common.unknown")),
    detailField("device.fields.name", record.name || t("common.unknown")),
    detailField("device.fields.badge", record.badge && record.badge !== "unknown" ? enumLabel("devices.badge", record.badge) : t("common.unknown")),
    detailField("device.fields.iface", orUnknown(record.iface)),
    detailField("device.fields.state", record.offline ? t("devices.offlineLastSeen", { age: relativeTime(record.lastSeen) }) : orUnknown(record.state))
  );
  identity.appendChild(kv);
  body.appendChild(identity);

  const policy = detailBlock("device.policy");
  const policyKv = document.createElement("div");
  policyKv.className = "kv";
  policyKv.append(
    detailField("device.fields.downloadLimit", devicePolicyText(record)),
    detailField("device.fields.uploadLimit", ""),
    detailField("device.fields.quota", deviceQuotaText(record))
  );
  policy.appendChild(policyKv);

  const uploadFact = document.createElement("p");
  uploadFact.className = "hint";
  uploadFact.textContent = t("device.uploadNotReported");
  policy.appendChild(uploadFact);

  const rate = document.createElement("input");
  rate.inputMode = "numeric";
  rate.className = "rate-inline";
  rate.placeholder = t("devices.ratePlaceholder");
  const duration = document.createElement("input");
  duration.className = "rate-inline";
  duration.placeholder = t("devices.durationPlaceholder");
  const applyDown = document.createElement("button");
  applyDown.type = "button";
  applyDown.className = "primary";
  applyDown.textContent = t("common.apply");
  const applyUp = document.createElement("button");
  applyUp.type = "button";
  applyUp.textContent = t("device.applyUpload");
  const clearUp = document.createElement("button");
  clearUp.type = "button";
  clearUp.textContent = t("device.clearUpload");
  const block = document.createElement("button");
  block.type = "button";
  block.textContent = t("devices.softBlock");
  const remove = document.createElement("button");
  remove.type = "button";
  remove.className = "danger";
  remove.textContent = t("common.remove");
  const actions = document.createElement("div");
  actions.className = "row";
  actions.append(rate, duration, applyDown, applyUp, clearUp, block, remove);
  policy.appendChild(actions);

  const uploadNote = document.createElement("p");
  uploadNote.className = "hint";
  uploadNote.textContent = t("device.uploadNote");
  policy.appendChild(uploadNote);
  body.appendChild(policy);

  applyDown.addEventListener("click", async () => {
    try {
      const value = assertRate(rate.value);
      busy(applyDown, true);
      if (duration.value.trim()) notice(await runJob(t("job.applyingTimedDeviceLimit"), "timers.sh", ["device", record.ip, value, assertDuration(duration.value)]), "ok");
      else notice(await runJob(t("job.applyingDeviceLimit"), "device_manager.sh", ["apply", record.ip, value]), "ok");
      await refreshDevices({ fresh: false });
      await refreshDeviceDetail();
    } catch (error) {
      noticeError(error);
    } finally {
      busy(applyDown, false);
    }
  });

  applyUp.addEventListener("click", async () => {
    try {
      const value = assertRate(rate.value);
      busy(applyUp, true);
      notice(await runJob(t("job.applyingDeviceUpload"), "qos_engine.sh", ["apply-device-up", record.ip, value]), "ok");
      await refreshDeviceDetail();
    } catch (error) {
      noticeError(error);
    } finally {
      busy(applyUp, false);
    }
  });

  clearUp.addEventListener("click", async () => {
    try {
      busy(clearUp, true);
      notice(await runJob(t("job.clearingDeviceUpload"), "qos_engine.sh", ["remove-device-up", record.ip]), "ok");
      await refreshDeviceDetail();
    } catch (error) {
      noticeError(error);
    } finally {
      busy(clearUp, false);
    }
  });

  block.addEventListener("click", async () => {
    try {
      busy(block, true);
      const args = ["block", record.ip];
      if (duration.value.trim()) args.push(assertDuration(duration.value));
      notice(await runJob(t("job.softBlocking"), "timers.sh", args), "ok");
      await refreshDevices({ fresh: false });
      await refreshDeviceDetail();
    } catch (error) {
      noticeError(error);
    } finally {
      busy(block, false);
    }
  });

  remove.addEventListener("click", async () => {
    try {
      busy(remove, true);
      await runJob(t("job.removingDeviceLimit"), "device_manager.sh", ["remove", record.ip]);
      notice(t("devices.limitRemoved", { ip: record.ip }), "ok");
      await refreshDevices({ fresh: false });
      await refreshDeviceDetail();
    } catch (error) {
      noticeError(error);
    } finally {
      busy(remove, false);
    }
  });

  const live = document.createElement("div");
  live.id = "deviceLive";
  body.appendChild(live);
}

export async function openDevice(record) {
  currentDevice = record;
  devicePage(record);
  activateTab("device");
  await refreshDeviceDetail();
}

// The device we opened is no longer in the list. Both halves have to go: the
// bug this covers was an identity half that kept drawing the IP the device had
// when the page opened, after the backend had stopped reporting it at all.
function deviceGone() {
  currentDevice = null;
  const body = $("deviceBody");
  if (body) body.replaceChildren();
  const title = $("deviceTitle");
  if (title) title.textContent = t("device.notFound");
  notice(t("device.notFound"), "");
}

// The live half of the detail page: what the backend reports now, for this
// device. Every block says where its number came from, and anything the
// backend does not report per device stays unknown rather than borrowed from
// an interface-wide reading.
export async function refreshDeviceDetail() {
  if (!currentDevice) return;
  // Re-read the row before drawing: the IP can change under a MAC while the
  // page is open, and the identity half must not be older than the live half.
  try {
    const rows = await api.devices({ refresh: false });
    const fresh = rows.slice(1).map(normalizeDevice)
      .find(candidate => candidate.mac && candidate.mac === currentDevice.mac);
    // No row for this MAC means the device left the list, and the page has
    // nothing left to vouch for. A failed read is a different thing and is
    // handled below: that one keeps the row we opened with.
    if (!fresh) {
      deviceGone();
      return;
    }
    if (JSON.stringify(fresh) !== JSON.stringify(currentDevice)) {
      currentDevice = fresh;
      devicePage(fresh);
    }
  } catch (_) { /* the row we opened with is still the best we have */ }
  const live = $("deviceLive");
  const record = currentDevice;
  if (!live || !record) return;
  live.replaceChildren();

  const timers = detailBlock("device.fields.timer");
  const timerKv = document.createElement("div");
  timerKv.className = "kv";
  timers.appendChild(timerKv);
  const timerRow = document.createElement("div");
  timerRow.className = "row";
  const cancelTimer = document.createElement("button");
  cancelTimer.type = "button";
  cancelTimer.textContent = t("device.cancelTimer");
  cancelTimer.disabled = true;
  timerRow.appendChild(cancelTimer);
  timers.appendChild(timerRow);
  live.appendChild(timers);

  cancelTimer.addEventListener("click", async () => {
    try {
      busy(cancelTimer, true);
      notice(await runJob(t("job.cancellingTimer"), "timers.sh", ["cancel", record.ip]), "ok");
      await refreshDevices({ fresh: false });
      await refreshDeviceDetail();
    } catch (error) {
      noticeError(error);
    } finally {
      busy(cancelTimer, false);
    }
  });

  const kernel = detailBlock("device.kernel");
  const kernelKv = document.createElement("div");
  kernelKv.className = "kv";
  kernel.appendChild(kernelKv);
  const kernelNote = document.createElement("p");
  kernelNote.className = "hint";
  kernelNote.textContent = t("device.kernelNote");
  kernel.appendChild(kernelNote);
  live.appendChild(kernel);

  const enforcement = detailBlock("device.quotaEnforcement");
  const enforcementKv = document.createElement("div");
  enforcementKv.className = "kv";
  enforcement.appendChild(enforcementKv);
  live.appendChild(enforcement);

  const traffic = detailBlock("device.traffic");
  const scroll = document.createElement("div");
  scroll.className = "scroll";
  const table = document.createElement("table");
  const thead = document.createElement("thead");
  const headRow = document.createElement("tr");
  ["traffic.col.day", "traffic.col.down", "traffic.col.up", "traffic.col.dropped"].forEach(key => {
    const th = document.createElement("th");
    th.textContent = t(key);
    headRow.appendChild(th);
  });
  thead.appendChild(headRow);
  const tbody = document.createElement("tbody");
  table.append(thead, tbody);
  scroll.appendChild(table);
  traffic.appendChild(scroll);
  const readAt = document.createElement("div");
  readAt.className = "age";
  traffic.appendChild(readAt);
  live.appendChild(traffic);

  try {
    const rows = await api.timers();
    const mine = rows.find(row => row[0] === "device" && row[1] === record.ip);
    cancelTimer.disabled = !mine;
    timerKv.appendChild(detailField("device.fields.timer", mine ? t("time.endsIn", { time: formatRemaining(Number(mine[2])) }) : deviceTimerText(record)));
  } catch (error) {
    timerKv.appendChild(detailField("device.fields.timer", error.message || t("common.unknown")));
  }

  try {
    const state = await api.kernelState(record.iface);
    const parsed = parseKernelState(state.stdout);
    kernelKv.append(
      detailField("dash.upload", kernelLabel(parsed.upload)),
      detailField("dash.download", kernelLabel(parsed.download)),
      detailField("dash.verdict", kernelLabel(parsed.verdict, "verdict"))
    );
  } catch (error) {
    kernelKv.append(
      detailField("dash.upload", t("common.unknown")),
      detailField("dash.download", t("common.unknown")),
      detailField("dash.verdict", error.message || t("common.unknown"))
    );
  }

  // What the quota is enforcing right now, and the rate a restore returns to.
  // Both helpers answer with the exit code when no quota action is in force,
  // so "no action" is said in words rather than printed as a blank.
  try {
    const [active, base] = await Promise.all([api.quotaActiveRate(record.mac), api.quotaBaseRate(record.mac)]);
    const activeText = String(active.stdout || "").trim();
    const baseText = String(base.stdout || "").trim();
    enforcementKv.append(
      detailField("device.fields.activeRate", active.ok && activeText ? activeText : t("device.rateNone")),
      detailField("device.fields.baseRate", base.ok && baseText ? baseText : t("common.unknown"))
    );
  } catch (error) {
    enforcementKv.append(
      detailField("device.fields.activeRate", error.message || t("common.unknown")),
      detailField("device.fields.baseRate", t("common.unknown"))
    );
  }

  // Setting a quota writes a policy file and re-evaluates it, so it goes out
  // as a job like the device limits above, not as a read. The script owns the
  // vocabulary: daily/weekly/monthly and throttle/soft-block, and it refuses
  // "block" outright because this engine has no drop path.
  //
  // Every control carries a visible label: this form writes policy, and a
  // placeholder stops naming the field the moment someone types in it.
  const quota = detailBlock("device.quotaTitle");
  const quotaFields = document.createElement("div");
  quotaFields.className = "quota-fields";
  const labelled = (labelKey, control) => {
    const wrap = document.createElement("label");
    wrap.className = "field";
    const text = document.createElement("span");
    text.textContent = t(labelKey);
    wrap.append(text, control);
    return wrap;
  };
  const period = document.createElement("select");
  period.id = "quotaPeriod";
  for (const value of ["daily", "weekly", "monthly"]) {
    const option = document.createElement("option");
    option.value = value;
    option.textContent = enumLabel("quotas.period", value);
    period.append(option);
  }
  const downMb = document.createElement("input");
  downMb.type = "number";
  downMb.min = "0";
  downMb.inputMode = "numeric";
  downMb.placeholder = "10";
  const upMb = document.createElement("input");
  upMb.type = "number";
  upMb.min = "0";
  upMb.inputMode = "numeric";
  upMb.placeholder = "5";
  const quotaAction = document.createElement("select");
  quotaAction.id = "quotaAction";
  for (const value of ["throttle", "soft-block"]) {
    const option = document.createElement("option");
    option.value = value;
    option.textContent = enumLabel("quotas.action", value);
    quotaAction.append(option);
  }
  const throttle = document.createElement("input");
  throttle.type = "number";
  throttle.min = "0";
  throttle.inputMode = "numeric";
  throttle.placeholder = "512";
  const cycleStartDay = document.createElement("input");
  cycleStartDay.type = "number";
  cycleStartDay.min = "1";
  cycleStartDay.max = "31";
  cycleStartDay.step = "1";
  cycleStartDay.inputMode = "numeric";
  cycleStartDay.value = "1";
  quotaFields.append(
    labelled("device.quotaPeriod", period),
    labelled("device.quotaDown", downMb),
    labelled("device.quotaUp", upMb),
    labelled("device.quotaAction", quotaAction),
    labelled("device.quotaRate", throttle),
    labelled("device.quotaCycleDay", cycleStartDay)
  );
  quota.append(quotaFields);

  const setQuota = document.createElement("button");
  setQuota.type = "button";
  setQuota.textContent = t("device.quotaApply");
  const grantQuota = document.createElement("button");
  grantQuota.type = "button";
  grantQuota.textContent = t("device.quotaGrant");
  const clearQuota = document.createElement("button");
  clearQuota.type = "button";
  clearQuota.className = "danger";
  clearQuota.textContent = t("device.quotaClear");
  const quotaButtons = document.createElement("div");
  quotaButtons.className = "row";
  quotaButtons.append(setQuota, grantQuota, clearQuota);
  quota.append(quotaButtons);

  const quotaNote = document.createElement("p");
  quotaNote.className = "hint";
  quotaNote.textContent = t("device.quotaNote");
  quota.append(quotaNote);
  live.appendChild(quota);

  // quotas.sh takes byte counts and reads 0 as unlimited, so the page does
  // the same rather than inventing a floor the script does not have.
  const megabytes = value => {
    const text = String(value ?? "").trim();
    const n = Number(text);
    if (!text || !Number.isFinite(n) || n < 0) throw new Error(t("device.quotaNeedMb"));
    return String(Math.round(n * 1048576));
  };

  setQuota.addEventListener("click", async () => {
    try {
      const args = ["set", record.mac, period.value, megabytes(downMb.value), megabytes(upMb.value), quotaAction.value];
      const dayText = String(cycleStartDay.value ?? "").trim();
      const day = Number(dayText);
      if (!/^\d+$/.test(dayText) || !Number.isInteger(day) || day < 1 || day > 31) {
        throw new Error(t("device.quotaCycleError"));
      }
      let rate = "0";
      if (quotaAction.value === "throttle") {
        rate = String(throttle.value ?? "").trim();
        if (!rate) throw new Error(t("device.quotaNeedRate"));
      }
      // The shell command keeps THROTTLE_KBPS before CYCLE_START_DAY; soft-block
      // therefore sends the neutral throttle placeholder before the day.
      args.push(rate, String(day));
      busy(setQuota, true);
      notice(await runJob(t("job.settingQuota"), "quotas.sh", args), "ok");
      await refreshDeviceDetail();
    } catch (error) {
      noticeError(error);
    } finally {
      busy(setQuota, false);
    }
  });

  grantQuota.addEventListener("click", async () => {
    try {
      busy(grantQuota, true);
      notice(await runJob(t("job.grantingQuota"), "quotas.sh", ["grant", record.mac, megabytes(downMb.value), megabytes(upMb.value)]), "ok");
      await refreshDeviceDetail();
    } catch (error) {
      noticeError(error);
    } finally {
      busy(grantQuota, false);
    }
  });

  clearQuota.addEventListener("click", async () => {
    try {
      busy(clearQuota, true);
      notice(await runJob(t("job.clearingQuota"), "quotas.sh", ["clear", record.mac]), "ok");
      await refreshDeviceDetail();
    } catch (error) {
      noticeError(error);
    } finally {
      busy(clearQuota, false);
    }
  });

  try {
    const result = await api.analyticsDevices();
    const rows = String(result.stdout || "").trim().split(/\r?\n/).filter(Boolean).map(line => line.split("|"))
      .filter(row => row[1] === record.mac);
    if (!rows.length) {
      fillTableIn(tbody, [], result.ok ? t("device.noTraffic") : t("common.notAvailable", { detail: orUnknown(result.stderr || result.code) }), 4, row => row);
    } else {
      fillTableIn(tbody, rows.slice(-14).reverse(), t("device.noTraffic"), 4, row => [
        row[0], bytesCell(row[2]), bytesCell(row[3]), row[4]
      ]);
    }
    readAt.textContent = ageText(Date.now());
  } catch (error) {
    fillTableIn(tbody, [], error.message || t("common.unknown"), 4, row => row);
    readAt.textContent = ageText(0);
  }
}

// fillTable() looks its tbody up by id; the detail page builds its table at
// render time, so it fills the node it just created instead of a second id.
function fillTableIn(body, rows, emptyText, columns, mapRow) {
  if (!body) return;
  body.replaceChildren();
  if (!rows.length) {
    const tr = document.createElement("tr");
    const td = document.createElement("td");
    td.colSpan = columns;
    td.textContent = emptyText;
    tr.appendChild(td);
    body.appendChild(tr);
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

// Maintenance verbs are destructive by nature, so the page never runs one:
// it prints the exact command for this device and copies it. A command whose
// arguments are not known here keeps them as placeholders and says so, rather
// than offering a line that would run with the wrong values.
const MAINTENANCE = [
  { key: "cleanup", script: "qos_engine.sh", args: ["cleanup"] },
  { key: "emergency", script: "qos_engine.sh", args: ["emergency-cleanup"] },
  { key: "sweep", script: "qos_engine.sh", args: ["rollback-sweep", "<trigger>", "<iface>"], placeholders: true },
  { key: "prune", script: "analytics.sh", args: ["prune"] },
  { key: "init", script: "database.sh", args: ["init"] },
  { key: "repair", script: "database.sh", args: ["repair"] },
  { key: "migrate", script: "database.sh", args: ["migrate"] },
  { key: "delete", script: "database.sh", args: ["delete", "<file>", "<key>"], placeholders: true }
];

async function renderMaintenance() {
  const list = $("maintenanceList");
  if (!list) return;
  let dir = "";
  try {
    dir = String(await api.moduleDir() || "").trim();
  } catch (error) {
    dir = "";
  }
  list.textContent = "";
  for (const entry of MAINTENANCE) {
    const item = document.createElement("div");
    item.className = "maint";
    const head = document.createElement("div");
    head.className = "maint-head";
    const title = document.createElement("strong");
    title.textContent = t(`maint.${entry.key}.title`);
    const copy = document.createElement("button");
    copy.type = "button";
    copy.textContent = t("maint.copy");
    head.append(title, copy);
    const note = document.createElement("p");
    note.className = "hint";
    note.textContent = t(`maint.${entry.key}.note`);
    const code = document.createElement("pre");
    code.className = "maint-cmd";
    // Without a resolved path there is no honest command to copy, so the card
    // says that instead of printing a guessed module directory.
    code.textContent = dir
      ? `/system/bin/sh ${dir}/scripts/${entry.script} ${entry.args.join(" ")}`
      : t("maint.noDir");
    if (!dir) copy.disabled = true;
    copy.addEventListener("click", async () => {
      try {
        await navigator.clipboard.writeText(code.textContent);
        copy.textContent = t("maint.copied");
      } catch (error) {
        copy.textContent = t("maint.copyFailed");
      }
      setTimeout(() => { copy.textContent = t("maint.copy"); }, 2000);
    });
    item.append(head, note, code);
    list.append(item);
  }
}

function bind() {
  bindDisplaySettings();
  renderMaintenance();
  const navigation = document.querySelector(".app-nav");
  if (navigation) {
    navigation.addEventListener("scroll", updateHorizontalNavCue, { passive: true });
    window.addEventListener("resize", updateHorizontalNavCue);
  }

  // Reads that only print. Each one is a single runStatus call, so a read
  // never queues behind a job and never changes anything on the device.
  const safeReads = [
    ["readHotspotExplain", () => api.hotspotExplain()],
    ["readHotspotStatus", () => api.hotspotStatus()],
    ["readDeviceStatus", () => api.deviceManagerStatus()],
    ["readCounters", () => api.deviceCounters(currentIface)],
    ["readDatapathProbe", () => api.datapathProbeReport()]
  ];
  // Fail open is the one action that must be read before it runs: the button
  // only opens the dialog, and the job is dispatched from the confirm button.
  const failOpenDialog = $("failOpenDialog");
  let failOpenReturnFocus = null;
  const closeFailOpen = () => {
    if (failOpenDialog) failOpenDialog.hidden = true;
    if (failOpenReturnFocus && typeof failOpenReturnFocus.focus === "function") failOpenReturnFocus.focus();
    failOpenReturnFocus = null;
  };
  $("failOpenButton")?.addEventListener("click", event => {
    if (!failOpenDialog) return;
    failOpenReturnFocus = event.currentTarget;
    failOpenDialog.hidden = false;
    // Cancel takes focus: the reflex Enter or a stray tap lands on the safe
    // side of the one dialog that removes all filtering.
    $("failOpenCancel")?.focus();
  });
  $("failOpenCancel")?.addEventListener("click", closeFailOpen);
  failOpenDialog?.addEventListener("click", event => {
    if (event.target === failOpenDialog) closeFailOpen();
  });
  document.addEventListener?.("keydown", event => {
    if (!failOpenDialog || failOpenDialog.hidden) return;
    if (event.key === "Escape") {
      closeFailOpen();
      return;
    }
    if (event.key !== "Tab") return;
    const focusable = Array.from(failOpenDialog.querySelectorAll('button:not([disabled]), [href], input:not([disabled]), select:not([disabled]), textarea:not([disabled]), [tabindex]:not([tabindex="-1"])'));
    if (!focusable.length) {
      event.preventDefault();
      return;
    }
    const first = focusable[0];
    const last = focusable[focusable.length - 1];
    if (event.shiftKey && (document.activeElement === first || !failOpenDialog.contains(document.activeElement))) {
      event.preventDefault();
      last.focus();
    } else if (!event.shiftKey && (document.activeElement === last || !failOpenDialog.contains(document.activeElement))) {
      event.preventDefault();
      first.focus();
    }
  });
  $("failOpenConfirm")?.addEventListener("click", async event => {
    const button = event.currentTarget;
    try {
      busy(button, true);
      notice(await runJob(t("job.failingOpen"), "qos_engine.sh", ["fail-open"]), "ok");
      closeFailOpen();
      await refreshStatus({ fresh: false });
    } catch (error) {
      noticeError(error);
    } finally {
      busy(button, false);
    }
  });

  safeReads.forEach(([id, call]) => {
    $(id)?.addEventListener("click", async event => {
      const button = event.currentTarget;
      try {
        busy(button, true);
        setText("readOut", t("common.loading"));
        const result = await call();
        const text = String(result.stdout || "").trim();
        if (text) setText("readOut", text);
        else setText("readOut", result.ok ? t("read.empty") : t("common.notAvailable", { detail: orUnknown(result.stderr || result.code) }));
      } catch (error) {
        setText("readOut", error.message || t("common.unknown"));
      } finally {
        busy(button, false);
      }
    });
  });
  $("refreshPortal")?.addEventListener("click", () => refreshPage("portal"));
  $("deviceBack")?.addEventListener("click", () => activateTab("devices"));
  $("brandHome")?.addEventListener("click", event => {
    event.preventDefault();
    activateTab("dashboard");
  });
  document.querySelectorAll(".tab").forEach(tab => tab.addEventListener("click", () => activateTab(tab.dataset.tab)));
  document.querySelector("[data-tab-select]")?.addEventListener("change", event => {
    const target = Array.from(document.querySelectorAll("section")).find(section => section.id === event.currentTarget.value);
    if (target) activateTab(target.id);
  });

  $("refreshClients")?.addEventListener("click", () => refreshPage("devices"));
  $("refreshQuotas")?.addEventListener("click", () => refreshPage("quotas"));
  $("quotaUsageMore")?.addEventListener("click", () => {
    quotaUsageLimit = Number.POSITIVE_INFINITY;
    refreshPage("quotas");
  });
  $("refreshEnvironment")?.addEventListener("click", () => refreshPage("admin"));

  document.querySelectorAll("[data-rate]").forEach(button =>
    button.addEventListener("click", () => { const input = $("rate"); if (input) input.value = button.dataset.rate; }));

  $("cancelGlobalTimer")?.addEventListener("click", async event => {
    const button = event.currentTarget;
    try {
      busy(button, true);
      notice(await runJob(t("job.cancellingGlobalTimer"), "timers.sh", ["cancel", "global"]), "ok");
      await refreshDashboard();
    } catch (error) {
      noticeError(error);
    } finally {
      busy(button, false);
    }
  });

  $("apply")?.addEventListener("click", async event => {
    const button = event.currentTarget;
    try {
      const rate = assertRate($("rate").value);
      busy(button, true);
      const forText = $("rateFor")?.value.trim();
      if (forText) {
        notice(await runJob(t("job.applyingTimedGlobal"), "timers.sh", ["global", rate, assertDuration(forText)]), "ok");
      } else {
        notice(await runJob(t("job.applyingGlobal"), "qos_engine.sh", ["apply-global", rate]), "ok");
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
      await runJob(t("job.clearingGlobal"), "qos_engine.sh", ["clear-global"]);
      notice(t("notice.globalCleared"), "ok");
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
      notice(await runJob(t("job.applyingUpload"), "qos_engine.sh", ["apply-global-up", rate]), "ok");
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
      await runJob(t("job.clearingUpload"), "qos_engine.sh", ["clear-global-up"]);
      notice(t("notice.uploadCleared"), "ok");
      await refreshDashboard();
    } catch (error) {
      noticeError(error);
    } finally {
      busy(button, false);
    }
  });

  $("refreshGroups")?.addEventListener("click", () => refreshPage("groups"));
  $("refreshAudit")?.addEventListener("click", () => refreshAudit());
  $("refreshCoverage")?.addEventListener("click", () => refreshCoverage());
  $("createGroup")?.addEventListener("click", async event => {
    const button = event.currentTarget;
    try {
      busy(button, true);
      const name = assertGroupName($("groupName")?.value);
      notice(await runJob(t("job.creatingGroup", { name }), "groups.sh", ["create", name]), "ok");
      if ($("groupName")) $("groupName").value = "";
      await refreshGroups();
    } catch (error) {
      noticeError(error);
    } finally {
      busy(button, false);
    }
  });
  $("addMember")?.addEventListener("click", async event => {
    const button = event.currentTarget;
    try {
      busy(button, true);
      const name = assertGroupName($("memberGroup")?.value);
      const mac = assertMAC($("memberMac")?.value);
      notice(await runJob(t("job.addingMember", { mac, name }), "groups.sh", ["add", name, mac]), "ok");
      await refreshGroups();
    } catch (error) {
      noticeError(error);
    } finally {
      busy(button, false);
    }
  });
  $("removeMember")?.addEventListener("click", async event => {
    const button = event.currentTarget;
    try {
      busy(button, true);
      const name = assertGroupName($("memberGroup")?.value);
      const mac = assertMAC($("memberMac")?.value);
      notice(await runJob(t("job.removingMember", { mac, name }), "groups.sh", ["remove", name, mac]), "ok");
      await refreshGroups();
    } catch (error) {
      noticeError(error);
    } finally {
      busy(button, false);
    }
  });
  $("refreshDevices")?.addEventListener("click", () => refreshPage("devices", { freshDevices: true }));
  // Undo arms first: it is a state change, and the label says what it will
  // take back before the second tap runs it.
  $("undoLast")?.addEventListener("click", async event => {
    const button = event.currentTarget;
    if (!button.dataset.armed) {
      button.dataset.armed = "1";
      button.dataset.label = button.textContent;
      button.textContent = t("undo.confirm");
      clearTimeout(button._disarmTimer);
      button._disarmTimer = setTimeout(() => {
        delete button.dataset.armed;
        if (button.dataset.label) button.textContent = button.dataset.label;
      }, 6000);
      return;
    }
    clearTimeout(button._disarmTimer);
    delete button.dataset.armed;
    if (button.dataset.label) button.textContent = button.dataset.label;
    try {
      busy(button, true);
      notice(await runJob(t("job.undoing"), "qos_engine.sh", ["undo"]), "ok");
      await Promise.all([refreshUndo(), refreshDashboard()]);
    } catch (error) {
      noticeError(error);
    } finally {
      busy(button, false);
    }
  });
  $("clearDevices")?.addEventListener("click", async event => {
    const button = event.currentTarget;
    try {
      busy(button, true);
      await runJob(t("job.clearingAllDeviceLimits"), "device_manager.sh", ["clear"]);
      notice(t("notice.allDevicesCleared"), "ok");
      await refreshDevices({ fresh: false });
    } catch (error) {
      noticeError(error);
    } finally {
      busy(button, false);
    }
  });
  $("refreshAnalytics")?.addEventListener("click", () => refreshPage("analytics"));
  $("sampleNow")?.addEventListener("click", async event => {
    const button = event.currentTarget;
    try {
      busy(button, true);
      await runJob(t("job.takingSample"), "analytics.sh", ["sample"]);
      notice(t("notice.sampleRecorded"), "ok");
      await refreshPage("analytics");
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
      setText("diagOut", t("diag.collecting"));
      setText("diagOut", await runJob(t("job.exportingDiag"), "diag_export.sh", []));
      notice(t("notice.diagExported"), "ok");
    } catch (error) {
      setText("diagOut", error.message);
    } finally {
      busy(button, false);
    }
  });
  $("exportState")?.addEventListener("click", async () => {
    const button = $("exportState");
    try {
      busy(button, true);
      setText("exportStateOut", t("transfer.working"));
      setText("exportStateOut", await runJob(t("job.transferExport"), "transfer.sh", ["export"]));
      notice(t("transfer.done"), "ok");
    } catch (error) {
      setText("exportStateOut", error.message);
    } finally {
      busy(button, false);
    }
  });
  $("backupExport")?.addEventListener("click", async event => {
    const button = event.currentTarget;
    const path = backupPathValue() || `/sdcard/Download/scgkeg-backup-${backupStamp()}.txt`;
    try {
      busy(button, true);
      const out = await runJob(t("job.backupExport"), "backup.sh", ["export", path]);
      if ($("backupPath") && !$("backupPath").value) $("backupPath").value = path;
      setText("backupOut", out || path);
    } catch (error) {
      setText("backupOut", error.message);
    } finally {
      busy(button, false);
    }
  });

  $("backupVerify")?.addEventListener("click", async event => {
    const button = event.currentTarget;
    const path = backupPathValue();
    if (!path) {
      setText("backupOut", t("backup.needPath"));
      return;
    }
    try {
      busy(button, true);
      const read = await api.backupVerify(path);
      setText("backupOut", read.ok ? String(read.stdout || "") : t("common.notAvailable", { detail: orUnknown(read.stderr || read.code) }));
    } catch (error) {
      setText("backupOut", error.message);
    } finally {
      busy(button, false);
    }
  });

  $("backupRestore")?.addEventListener("click", async event => {
    const button = event.currentTarget;
    const path = backupPathValue();
    if (!path) {
      setText("backupOut", t("backup.needPath"));
      return;
    }
    if (!button.dataset.armed) {
      button.dataset.armed = "1";
      button.dataset.label = button.textContent;
      button.textContent = t("backup.confirm");
      clearTimeout(button._disarmTimer);
      button._disarmTimer = setTimeout(() => {
        delete button.dataset.armed;
        if (button.dataset.label) button.textContent = button.dataset.label;
      }, 6000);
      return;
    }
    clearTimeout(button._disarmTimer);
    delete button.dataset.armed;
    if (button.dataset.label) button.textContent = button.dataset.label;
    try {
      busy(button, true);
      setText("backupOut", await runJob(t("job.backupImport"), "backup.sh", ["import", path]));
      await refreshDashboard();
    } catch (error) {
      setText("backupOut", error.message);
    } finally {
      busy(button, false);
    }
  });

  $("refreshAll")?.addEventListener("click", async () => {
    const button = $("refreshAll");
    try {
      busy(button, true);
      const active = document.querySelector("section.active")?.id || "dashboard";
      await refreshPage("dashboard");
      if (active !== "dashboard") await refreshPage(active, { freshDevices: active === "devices" });
      else stampUpdated();
    } catch (error) {
      stampUpdated(false);
      noticeError(error);
    } finally {
      busy(button, false);
    }
  });
  $("refreshLog")?.addEventListener("click", () => refreshPage("admin"));
  $("schedAdd")?.addEventListener("click", async event => {
    const button = event.currentTarget;
    const value = id => ($(id) && $(id).value ? $(id).value.trim() : "");
    try {
      busy(button, true);
      await runJob(t("job.scheduleAdd"), "schedules.sh", [
        value("schedName"), value("schedDays") || "all", value("schedStart"), value("schedEnd"), value("schedDown"), value("schedUp") || "0",
      ]);
      await refreshSchedules();
    } catch (error) {
      noticeError(error);
    } finally {
      busy(button, false);
    }
  });
  $("fairPreview")?.addEventListener("click", () => previewFairshare());

  $("fairApply")?.addEventListener("click", async event => {
    const button = event.currentTarget;
    const rate = ($("fairRate") && $("fairRate").value ? $("fairRate").value.trim() : "");
    if (!button.dataset.armed) {
      button.dataset.armed = "1";
      button.dataset.label = button.textContent;
      button.textContent = t("fair.confirm");
      clearTimeout(button._disarmTimer);
      button._disarmTimer = setTimeout(() => {
        delete button.dataset.armed;
        if (button.dataset.label) button.textContent = button.dataset.label;
      }, 6000);
      return;
    }
    clearTimeout(button._disarmTimer);
    delete button.dataset.armed;
    if (button.dataset.label) button.textContent = button.dataset.label;
    try {
      busy(button, true);
      setText("fairOut", await runJob(t("job.fairApply"), "fairshare.sh", ["apply", rate]));
      await Promise.all([refreshFairshare(), refreshDashboard()]);
    } catch (error) {
      setText("fairOut", error.message);
    } finally {
      busy(button, false);
    }
  });

  $("refreshReport")?.addEventListener("click", () => refreshReport());
  $("reportDays")?.addEventListener("change", () => refreshReport());

  $("runDoctor")?.addEventListener("click", runDoctor);
  $("runProof")?.addEventListener("click", async event => {
    const button = event.currentTarget;
    try {
      busy(button, true);
      setText("proofOut", t("diag.measuring"));
      setText("proofOut", await runJob(t("job.measuring"), "proof.sh", ["10"]));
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
      setText("backupResult", await runJob(t("job.backingUp"), "database.sh", ["backup"]));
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
        throw new Error(t("settings.intervalError"));
      }
      await api.setSetting("interval", value);
      notice(t("notice.intervalSaved", { value }), "ok");
    } catch (error) {
      noticeError(error);
    }
  });
  const bindBooleanSetting = (buttonId, inputId, key) => {
    $(buttonId)?.addEventListener("click", async event => {
      const button = event.currentTarget;
      try {
        busy(button, true);
        await api.setSetting(key, $(inputId).checked ? "1" : "0");
        notice(t("notice.settingSaved"), "ok");
      } catch (error) {
        noticeError(error);
      } finally {
        busy(button, false);
      }
    });
  };
  bindBooleanSetting("saveForeign", "allowForeign", "allow_replace_foreign");
  bindBooleanSetting("saveOffload", "manageOffload", "manage_offload");
  bindBooleanSetting("saveStrictDualStack", "strictDualStack", "strict_dual_stack");
  bindBooleanSetting("saveRollbackAuto", "rollbackAuto", "rollback_auto");
  $("savePortalDays")?.addEventListener("click", async event => {
    const button = event.currentTarget;
    try {
      const value = String($("portalDays").value || "").trim();
      if (!/^[0-9]+$/.test(value) || Number(value) < 1 || Number(value) > 3650) {
        throw new Error(t("settings.portalDaysError"));
      }
      busy(button, true);
      await api.setSetting("portal_registration_days", value);
      notice(t("notice.settingSaved"), "ok");
    } catch (error) {
      noticeError(error);
    } finally {
      busy(button, false);
    }
  });
}

async function init() {
  const prefs = prefsApi().get();
  setLang(prefs.lang);
  applyToDom();
  paintPrefControls();
  bind();
  // One root call answers every startup read. If it fails for any reason the
  // reads below issue their own commands, which is exactly what the page did
  // before the bundle existed.
  try { await api.startup(); } catch (_) { /* fall back to the per-read path */ }
  // Report which root manager / bridge shape was found, not just "WebUI
  // unavailable": on APatch/MMRL the page used to fail without saying why.
  try {
    const info = await api.bridgeInfo();
    setText("bridgeInfo", info.ok ? t("common.bridgeLine", { manager: info.manager, callForm: info.callForm, returnShape: info.returnShape }) : info.detail);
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
  void refreshPage("dashboard");
  const moduleSettings = [
    ["interval", "interval", "30", "value"],
    ["allow_replace_foreign", "allowForeign", "0", "checked"],
    ["manage_offload", "manageOffload", "1", "checked"],
    ["strict_dual_stack", "strictDualStack", "0", "checked"],
    ["rollback_auto", "rollbackAuto", "1", "checked"],
    ["portal_registration_days", "portalDays", "30", "value"]
  ];
  for (const [key, id, fallback, kind] of moduleSettings) {
    let value = fallback;
    try { value = String((await api.getSetting(key)) || fallback); } catch (_) { /* keep effective default */ }
    const field = $(id);
    if (!field) continue;
    if (kind === "checked") {
      field.checked = value === "1" ? true : value === "0" ? false : fallback === "1";
    } else {
      const number = Number(value);
      const minimum = field.min === "" ? Number.NEGATIVE_INFINITY : Number(field.min);
      const maximum = field.max === "" ? Number.POSITIVE_INFINITY : Number(field.max);
      field.value = /^[0-9]+$/.test(value) && number >= minimum && number <= maximum ? String(number) : fallback;
    }
  }
}

init();
startLightRefresh();
