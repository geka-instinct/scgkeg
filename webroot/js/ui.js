/* SCGKEG WebUI controller — v2
 * Author: GEKA (@GEKA_EP)
 * Channel: https://t.me/SCGKEG
 *
 * The shell: notice banner, hash router, tab bar and the "more" sheet, the
 * refresh button, the light auto-refresh, and language/theme switches. Every
 * screen lives in its own module under ./pages/; each one paints the last
 * cached reading instantly and then refreshes in the background, and every
 * write runs as a detached job instead of blocking the page.
 */
import api, { setTranslator } from "./api.js";
import { t, getLang, setLang, applyToDom } from "./i18n.js";
import { redrawLast } from "./charts.js";
import { h, clear, icon, qsa } from "./core/dom.js";
import { jobActive } from "./core/jobs.js";
import { writeCache } from "./core/store.js";
import { serviceHealthState } from "./core/format.js";
import overview from "./pages/overview.js";
import devices from "./pages/devices.js";
import device from "./pages/device.js";
import portal from "./pages/portal.js";
import traffic from "./pages/traffic.js";
import bandwidth from "./pages/bandwidth.js";
import quotas from "./pages/quotas.js";
import timers from "./pages/timers.js";
import diagnostics from "./pages/diagnostics.js";
import settings from "./pages/settings.js";
import display from "./pages/display.js";

// api.js throws its own messages (a broken bridge is exactly when they matter),
// so it gets the dictionary once, here, and falls back to English without it.
setTranslator(t);

export { serviceHealthState };

const $ = id => document.getElementById(id);

export function notice(message, kind = "") {
  const box = $("notice");
  if (!box) return;
  box.textContent = message || "";
  box.className = `notice ${kind}`;
  box.hidden = !message;
}

export function noticeError(error) {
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
  notice(error && error.message, error && error.timedOut ? "" : "error");
}

export function setText(id, value) {
  const element = $(id);
  if (element) element.textContent = value === undefined || value === null || value === "" ? t("common.dash") : String(value);
}

/* ---------- pages and routing -------------------------------------------- */
const PAGES = [overview, devices, portal, traffic, bandwidth, quotas, timers, diagnostics, settings, display];
const ROUTES = Object.fromEntries([...PAGES, device].map(page => [page.id, page]));

let currentPage = null;
let currentCtx = null;
let navSeq = 0;
let autoTimer = null;

export function tabForSection(name) {
  return name === "device" ? "devices" : name;
}

function parseHash() {
  const raw = String((globalThis.location && location.hash) || "").replace(/^#\/?/, "");
  const parts = raw.split("/").filter(part => part.length > 0);
  const name = parts.shift() || "overview";
  return { name, params: parts.map(part => { try { return decodeURIComponent(part); } catch (_) { return part; } }) };
}

function markTab(section, moreActive) {
  qsa(".tab[data-nav]").forEach(tab => {
    const on = tab.dataset.nav === section;
    tab.classList.toggle("active", on);
    if (on) tab.setAttribute("aria-current", "page"); else tab.removeAttribute("aria-current");
  });
  const more = $("moreBtn");
  if (more) {
    more.classList.toggle("active", Boolean(moreActive));
    if (moreActive) more.setAttribute("aria-current", "page"); else more.removeAttribute("aria-current");
  }
}

function navigate(hash) {
  if (location.hash === hash) route();
  else location.hash = hash;
}

async function route() {
  const { name, params } = parseHash();
  const page = ROUTES[name] || overview;
  const seq = ++navSeq;
  notice("");
  const main = $("main");
  const root = h("section", { class: "page" });
  clear(main);
  main.appendChild(root);
  const ctx = {
    root,
    params,
    alive: () => seq === navSeq,
    refresh: null,
    relanguage
  };
  currentPage = page;
  currentCtx = ctx;
  const moreActive = !page.primary && page.id !== "device";
  markTab(tabForSection(page.id), moreActive);
  document.title = `${t(page.titleKey)} · ${t("app.title")}`;
  try {
    await page.open(ctx);
  } catch (error) {
    if (seq === navSeq) noticeError(error);
  }
}

/* ---------- the "more" sheet --------------------------------------------- */
function buildMoreGrid() {
  const grid = $("moreGrid");
  if (!grid) return;
  clear(grid);
  for (const page of PAGES.filter(item => !item.primary)) {
    const button = h("button", { class: "quick", type: "button" },
      icon(page.icon || "grid", 20),
      h("span", null, h("span", { text: t(page.titleKey) }))
    );
    button.addEventListener("click", () => {
      closeMore();
      navigate("#/" + page.id);
    });
    grid.appendChild(button);
  }
}

function openMore() {
  const sheet = $("moreSheet");
  if (!sheet) return;
  sheet.hidden = false;
  const close = $("moreClose");
  if (close) close.focus();
}

function closeMore() {
  const sheet = $("moreSheet");
  if (sheet) sheet.hidden = true;
}

/* ---------- refresh, stamp, auto refresh --------------------------------- */
function stampUpdated(ok = true) {
  const element = $("lastUpdated");
  if (!element) return;
  const time = new Date().toLocaleTimeString(getLang() === "ar" ? "ar-EG" : [], { hour: "2-digit", minute: "2-digit", second: "2-digit", hourCycle: "h23", timeZone: "UTC" });
  element.textContent = ok ? t("common.updated", { time }) : t("common.refreshFailedAt", { time });
}

async function refreshCurrent() {
  if (!currentCtx || typeof currentCtx.refresh !== "function") return;
  await currentCtx.refresh();
}

function autoRefreshSeconds() {
  const prefs = globalThis.__scgkegPrefs ? globalThis.__scgkegPrefs.get() : {};
  const value = Number(prefs && prefs.refreshSeconds);
  return [0, 15, 30, 60].includes(value) ? value : 30;
}

function startAutoRefresh() {
  if (autoTimer) { clearInterval(autoTimer); autoTimer = null; }
  const seconds = autoRefreshSeconds();
  if (seconds === 0) return;
  autoTimer = setInterval(async () => {
    if (document.visibilityState !== "visible") return;
    if (jobActive()) return;
    const sheet = $("moreSheet");
    if (sheet && !sheet.hidden) return;
    const active = document.activeElement;
    if (active && /^(INPUT|SELECT|TEXTAREA)$/.test(active.tagName)) return;
    if (!currentCtx || typeof currentCtx.refresh !== "function") return;
    try {
      await refreshCurrent();
      stampUpdated();
    } catch (_) {
      stampUpdated(false);
    }
  }, seconds * 1000);
}

// The display page calls this after it changes the automatic-refresh choice.
globalThis.__scgkegReschedule = startAutoRefresh;

async function relanguage() {
  applyToDom();
  buildMoreGrid();
  redrawLast();
  if (currentPage) {
    document.title = `${t(currentPage.titleKey)} · ${t("app.title")}`;
    markTab(tabForSection(currentPage.id), !currentPage.primary && currentPage.id !== "device");
  }
  if (currentPage && currentPage.id !== "display" && currentCtx && typeof currentCtx.refresh === "function") {
    try { await refreshCurrent(); stampUpdated(); } catch (error) { noticeError(error); }
  }
}

function bindShell() {
  qsa(".tab[data-nav]").forEach(tab => tab.addEventListener("click", () => navigate(tab.getAttribute("href"))));
  $("moreBtn")?.addEventListener("click", openMore);
  $("moreClose")?.addEventListener("click", closeMore);
  $("moreSheet")?.addEventListener("click", event => { if (event.target === $("moreSheet")) closeMore(); });
  document.addEventListener("keydown", event => {
    if (event.key === "Escape") closeMore();
  });
  $("refreshBtn")?.addEventListener("click", async () => {
    const btn = $("refreshBtn");
    if (!btn || btn.disabled) return;
    btn.disabled = true;
    btn.classList.add("spin");
    try {
      await refreshCurrent();
      stampUpdated();
    } catch (error) {
      stampUpdated(false);
      noticeError(error);
    } finally {
      btn.disabled = false;
      btn.classList.remove("spin");
    }
  });
  window.addEventListener("hashchange", route);
  if (typeof MutationObserver === "function") {
    const observer = new MutationObserver(() => redrawLast());
    observer.observe(document.documentElement, { attributes: true, attributeFilter: ["data-theme"] });
  }
}

async function init() {
  const prefs = globalThis.__scgkegPrefs ? globalThis.__scgkegPrefs.get() : { lang: "en" };
  setLang(prefs.lang);
  applyToDom();
  buildMoreGrid();
  bindShell();
  const chip = $("connChip");
  if (chip) chip.textContent = t("common.loading");
  // One root call answers every startup read. If it fails for any reason the
  // reads below issue their own commands.
  try { await api.startup(); } catch (_) { /* per-read fallback */ }
  // Report which root manager / bridge shape was found, not just "WebUI
  // unavailable": on APatch/MMRL the page used to fail without saying why.
  try {
    const info = await api.bridgeInfo();
    writeCache("bridge", info);
    if (chip) {
      chip.textContent = info.ok ? info.manager : t("bridge.missing");
      chip.className = "chip " + (info.ok ? "chip-good" : "chip-bad");
      chip.title = info.ok ? t("common.bridgeLine", { manager: info.manager, callForm: info.callForm, returnShape: info.returnShape }) : (info.detail || "");
    }
    if (!info.ok) noticeError({ message: info.detail || t("bridge.missing") });
  } catch (error) {
    writeCache("bridge", { ok: false, detail: error.message, manager: t("common.unknown") });
    if (chip) { chip.textContent = t("bridge.unknown", { callForm: "-", returnShape: "-" }); chip.className = "chip chip-bad"; }
    noticeError(error);
  }
  try { await api.capabilities(); } catch (error) { noticeError(error); }
  stampUpdated();
  await route();
  startAutoRefresh();
}

if (typeof document !== "undefined") init();
