/* SCGKEG WebUI v2 — formatting and parsing
 * Pure helpers shared by every page: backend output in, tokens/labels out.
 * Words that come from the dictionary are looked up at render time, so a
 * language switch redraws from the same code path as the first paint.
 */
import { t, getLang, enumLabel } from "../i18n.js";
import { formatBytes } from "../charts.js";

export const UNKNOWN = "unknown";

export function statusField(text, field) {
  const match = String(text || "").match(new RegExp(`${field}:\\s*(.+)`));
  return match ? match[1].trim() : "";
}

export function parseKeyValues(text) {
  const out = {};
  String(text || "").split(/\r?\n/).forEach(line => {
    const at = line.indexOf("=");
    if (at > 0) out[line.slice(0, at).trim()] = line.slice(at + 1).trim();
  });
  return out;
}

export function parseReport(text) {
  const out = {};
  String(text || "").split(/\r?\n/).forEach(line => {
    const at = line.indexOf("=");
    if (at > 0) out[line.slice(0, at).trim()] = line.slice(at + 1);
  });
  return out;
}

export function parseRows(text) {
  return String(text || "").trim().split(/\r?\n/).filter(Boolean).map(line => line.split("|"));
}

/* portal.sh status prints one line of key=value pairs separated by spaces. */
export function portalFields(text) {
  const out = {};
  String(text || "").trim().split(/\s+/).forEach(part => {
    const at = part.indexOf("=");
    if (at > 0) out[part.slice(0, at)] = part.slice(at + 1);
  });
  return out;
}

export function orUnknown(value) {
  const text = String(value ?? "").trim();
  return text ? text : t("common.unknown");
}

export function bytesCell(value) {
  const text = String(value ?? "").trim();
  if (!text || text === "-" || !/^\d+$/.test(text)) return t("common.unknown");
  return formatBytes(Number(text));
}

export function ageText(epochMs) {
  if (!epochMs) return t("age.notReadYet");
  const seconds = Math.max(0, Math.round((Date.now() - epochMs) / 1000));
  if (seconds < 5) return t("age.justNow");
  if (seconds < 90) return t("age.secondsAgo", { n: seconds });
  const minutes = Math.round(seconds / 60);
  if (minutes < 90) return t("age.minutesAgo", { n: minutes });
  return t("age.hoursAgo", { n: Math.round(minutes / 60) });
}

export function relativeTime(epochSeconds) {
  const epoch = Number(epochSeconds || 0);
  if (!epoch) return t("common.unknown");
  const ago = Math.max(0, Math.floor(Date.now() / 1000) - epoch);
  if (ago < 60) return t("time.justNow");
  if (ago < 3600) return t("time.minutesAgo", { n: Math.floor(ago / 60) });
  if (ago < 86400) return t("time.hoursAgo", { n: Math.floor(ago / 3600) });
  return t("time.daysAgo", { n: Math.floor(ago / 86400) });
}

export function formatRemaining(total) {
  const left = Math.max(0, Math.floor(total));
  if (left >= 3600) return t("time.hoursMinutes", { h: Math.floor(left / 3600), m: String(Math.floor((left % 3600) / 60)).padStart(2, "0") });
  if (left >= 60) return t("time.minutesSeconds", { m: Math.floor(left / 60), s: String(left % 60).padStart(2, "0") });
  return t("time.seconds", { s: left });
}

export function utcTime(date = new Date()) {
  try {
    return date.toLocaleTimeString(getLang() === "ar" ? "ar-EG" : [], { hour: "2-digit", minute: "2-digit", second: "2-digit", hourCycle: "h23", timeZone: "UTC" });
  } catch (_) {
    return date.toISOString().slice(11, 19);
  }
}

/* ---------- kernel state tokens ---------- */
export function kernelLabel(token, kind = "value") {
  const text = String(token || "").trim();
  if (!text) return t("common.unknown");
  const key = `kernel.${kind}.${text}`;
  const label = t(key);
  return label === key ? text : label;
}

/* "kept upload=in-place download=in-place", or one of none / broken / unknown. */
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

/* ---------- service health ---------- */
// Returns a state code, not a sentence: the label is looked up at render time.
export const HEALTH_LABEL = {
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

export function capWarnings(caps) {
  const list = [];
  if (caps && caps.tc_available === "0") list.push(t("warn.noTc"));
  else if (caps && caps.tc_htb === "0") list.push(t("warn.busyboxTc"));
  return list;
}

/* ---------- devices ---------- */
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

export function stateWord(state) {
  const text = String(state || "").trim();
  return text ? text : t("common.unknown");
}

/* ---------- quotas ---------- */
export function usageSubsetNote(shown, total) {
  if (!(total > shown)) return "";
  return t("quotas.usageSubset", { shown, total });
}

/* ---------- lines from a key=value style command that prints status text ---------- */
export function firstLine(text) {
  return String(text || "").trim().split(/\r?\n/)[0] || "";
}
