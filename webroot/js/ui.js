/* SCGKEG WebUI controller
 * Author: GEKA (@GEKA_EP)
 * Channel: https://t.me/SCGKEG
 *
 * The only place that binds events. index.html loads this file and nothing
 * else, so there is exactly one handler per control (the previous inline
 * script duplicated the whole controller in api.js/ui.js and drifted).
 */

import api, { assertRate } from "./api.js";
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

let capabilities = {};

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
  try {
    const [iface, qos, devices] = await Promise.all([
      api.interfaceName(),
      api.qosStatus(),
      api.devices()
    ]);
    setText("iface", iface || "no hotspot");
    setText("mode", statusField(qos, "Mode"));
    let limitText = statusField(qos, "Saved policy");
    try {
      const timer = (await api.timers()).find(row => row[0] === "global");
      if (timer) {
        const left = Number(timer[2]);
        limitText += ` (ends in ${left >= 3600 ? `${Math.floor(left / 3600)}h${String(Math.floor((left % 3600) / 60)).padStart(2, "0")}m` : left >= 60 ? `${Math.floor(left / 60)}m` : `${left}s`})`;
      }
    } catch (_) { /* the timer note is optional */ }
    setText("limit", limitText);
    setText("upLimit", statusField(qos, "Upload limit"));
    setText("deviceCount", Math.max(0, devices.length - 1));
    const rootQdisc = statusField(qos, "Root qdisc");
    const owned = statusField(qos, "Owned");
    const state = $("serviceState");
    if (state) {
      const healthy = Boolean(iface) && capabilities.tc_available !== "0";
      const dot = document.createElement("span");
      dot.className = `dot ${healthy ? "good" : "bad"}`;
      state.replaceChildren(dot, document.createTextNode(healthy ? "Active" : "Needs attention"));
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
      state.replaceChildren(dot, document.createTextNode("Bridge error"));
    }
    noticeError(error);
  }
}

function deviceRow(row) {
  const [id, ip, mac, state, iface, policy, , , timer] = row;
  const tr = document.createElement("tr");
  const shownPolicy = policy === "1kps" ? "soft-blocked (1 kbit/s)" : policy;
  [id, ip, mac, state, iface, shownPolicy, timer].forEach(value => {
    const td = document.createElement("td");
    td.textContent = value || "—";
    tr.appendChild(td);
  });

  const action = document.createElement("td");
  action.className = "actions";
  const input = document.createElement("input");
  input.placeholder = "512 or 1M";
  input.inputMode = "numeric";
  input.className = "rate-inline";
  const forInput = document.createElement("input");
  forInput.placeholder = "for 30m (optional)";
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
        notice(await api.applyDeviceFor(ip, rate, forInput.value), "ok");
      } else {
        await api.applyDevice(ip, rate);
        notice(`Limit ${rate} applied to ${ip}.`, "ok");
      }
      await refreshDevices();
    } catch (error) {
      noticeError(error);
    } finally {
      busy(apply, false);
    }
  });

  remove.addEventListener("click", async () => {
    try {
      busy(remove, true);
      await api.removeDevice(ip);
      notice(`Limit removed from ${ip}.`, "ok");
      await refreshDevices();
    } catch (error) {
      noticeError(error);
    } finally {
      busy(remove, false);
    }
  });

  block.addEventListener("click", async () => {
    try {
      busy(block, true);
      notice(await api.softBlock(ip, forInput.value), "ok");
      await refreshDevices();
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
  td.colSpan = 8;
  td.textContent = text;
  tr.appendChild(td);
  return tr;
}

async function refreshDevices() {
  const body = $("deviceRows");
  if (body) body.replaceChildren(tableMessage("Loading…"));
  try {
    const rows = await api.devices({ refresh: true });
    if (!body) return;
    body.replaceChildren();
    if (rows.length < 2) {
      body.replaceChildren(tableMessage("No devices seen yet. Connect a phone to the hotspot and refresh."));
      return;
    }
    rows.slice(1).forEach(row => body.appendChild(deviceRow(row)));
    stampUpdated();
  } catch (error) {
    if (body) {
      body.replaceChildren();
      const tr = document.createElement("tr");
      const td = document.createElement("td");
      td.colSpan = 8;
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
    setText("doctorOut", await api.doctor());
  } catch (error) {
    setText("doctorOut", error.message);
  } finally {
    busy(button, false);
  }
}

function activateTab(name) {
  document.querySelectorAll(".tab").forEach(tab => tab.classList.toggle("active", tab.dataset.tab === name));
  document.querySelectorAll("section").forEach(section => section.classList.toggle("active", section.id === name));
  if (name === "devices") refreshDevices();
  if (name === "analytics") refreshAnalytics();
  if (name === "admin") refreshAdmin();
}

function bind() {
  document.querySelectorAll(".tab").forEach(tab => tab.addEventListener("click", () => activateTab(tab.dataset.tab)));

  document.querySelectorAll("[data-rate]").forEach(button =>
    button.addEventListener("click", () => { const input = $("rate"); if (input) input.value = button.dataset.rate; }));

  $("apply")?.addEventListener("click", async event => {
    const button = event.currentTarget;
    try {
      const rate = assertRate($("rate").value);
      busy(button, true);
      const forText = $("rateFor")?.value.trim();
      if (forText) {
        notice(await api.applyGlobalFor(rate, forText), "ok");
      } else {
        await api.applyGlobal(rate);
        notice(`Global limit ${rate} applied and verified.`, "ok");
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
      await api.clearGlobal();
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
      notice(await api.applyGlobalUpload(rate), "ok");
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
      await api.clearGlobalUpload();
      notice("Upload limit cleared.", "ok");
      await refreshDashboard();
    } catch (error) {
      noticeError(error);
    } finally {
      busy(button, false);
    }
  });

  $("refreshDevices")?.addEventListener("click", refreshDevices);
  $("clearDevices")?.addEventListener("click", async () => {
    try {
      await api.clearDevices();
      notice("All device limits cleared.", "ok");
      await refreshDevices();
    } catch (error) {
      noticeError(error);
    }
  });
  $("refreshAnalytics")?.addEventListener("click", refreshAnalytics);
  $("sampleNow")?.addEventListener("click", async () => {
    try {
      await api.sampleNow();
      notice("Sample recorded.", "ok");
      await refreshAnalytics();
    } catch (error) {
      noticeError(error);
    }
  });
  $("exportDiag")?.addEventListener("click", async () => {
    const button = $("exportDiag");
    try {
      busy(button, true);
      setText("diagOut", "Collecting…");
      setText("diagOut", await api.exportDiagnostics());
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
      if (active === "devices") await refreshDevices();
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
      setText("proofOut", await api.proof(10));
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
  $("backup")?.addEventListener("click", async () => {
    try {
      setText("backupResult", await api.backup());
    } catch (error) {
      setText("backupResult", error.message);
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
  try {
    const interval = await api.getSetting("interval");
    if (interval && $("interval")) $("interval").value = interval;
    const foreign = await api.getSetting("allow_replace_foreign");
    if ($("allowForeign")) $("allowForeign").checked = foreign === "1";
  } catch (_) { /* settings are optional */ }
}

init();
