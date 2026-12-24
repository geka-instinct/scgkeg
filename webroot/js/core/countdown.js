/* SCGKEG WebUI v2 — live countdowns
 * Timers are absolute epochs on the device; the page re-renders the remaining
 * time once a second from that epoch instead of waiting for a Refresh. One
 * shared interval drives every countdown on the page. When one reaches zero
 * the page re-fetches the state (the supervisor restores the previous limit
 * within a cycle).
 */
import { t } from "../i18n.js";
import { formatRemaining } from "./format.js";

const entries = new Map();
let timer = null;

function tick() {
  const now = Date.now();
  entries.forEach((entry, element) => {
    if (!element.isConnected) { entries.delete(element); return; }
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

export function registerCountdown(element, { base = "", expiry, onZero, scope = "page" } = {}) {
  if (!element || !expiry) return;
  entries.set(element, { scope, base, expiry, onZero, fired: false });
  if (!timer) {
    timer = setInterval(tick, 1000);
    if (typeof timer.unref === "function") timer.unref();
  }
}

export function resetCountdowns(scope) {
  entries.forEach((entry, element) => {
    if (entry.scope === scope) entries.delete(element);
  });
}
