/* SCGKEG WebUI v2 — toasts
 * One short line at the bottom of the screen: the result of an action, or a
 * failure with the script's own words. Auto-dismisses; a tap dismisses early.
 */
import { h } from "./dom.js";

const MAX = 3;

export function toast(message, kind = "", ms) {
  const root = document.getElementById("toasts");
  if (!root) return null;
  while (root.children.length >= MAX) root.removeChild(root.firstChild);
  const el = h("div", { class: `toast ${kind}`.trim(), role: kind === "error" ? "alert" : "status", onClick: () => el.remove() }, String(message ?? ""));
  root.appendChild(el);
  const ttl = ms === undefined ? (kind === "error" ? 6500 : kind === "progress" ? 0 : 3200) : ms;
  if (ttl > 0) setTimeout(() => { if (el.parentNode) el.remove(); }, ttl);
  return el;
}

export function dismiss(el) {
  if (el && el.parentNode) el.remove();
}
