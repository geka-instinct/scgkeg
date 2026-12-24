/* SCGKEG WebUI v2 — shared widgets
 * Small builders every page uses, so cards, chips, fields and busy buttons
 * look and behave the same everywhere.
 */
import { h, icon, clear, append } from "./dom.js";
import { t, tHtml } from "../i18n.js";

export function card(attrs, ...children) {
  const a = typeof attrs === "object" && attrs !== null && !(attrs instanceof Node) && !Array.isArray(attrs) ? attrs : { class: "" };
  const rest = a === attrs ? children : [attrs, ...children];
  return h("div", { class: `card ${a.class || ""}`.trim() }, a.head || null, ...rest);
}

export function cardHead(titleKey, subKey, actions) {
  return h("div", { class: "card-head" },
    h("div", null,
      h("div", { class: "card-title", text: t(titleKey) }),
      subKey ? h("div", { class: "card-sub", text: t(subKey) }) : null
    ),
    actions ? h("div", { class: "row" }, actions) : null
  );
}

export function pageHead(titleKey, subKey, actions) {
  return h("div", { class: "page-head" },
    h("div", null,
      h("h2", { class: "page-title", text: t(titleKey) }),
      subKey ? h("p", { class: "page-sub", text: t(subKey) }) : null
    ),
    actions && actions.length ? h("div", { class: "page-actions" }, actions) : null
  );
}

export function chip(text, kind = "muted", extra = {}) {
  return h("span", { class: `chip chip-${kind}`, ...extra }, extra.dot === false ? null : h("span", { class: "dot", "aria-hidden": "true" }), String(text));
}

export function stat(labelKey, value, opts = {}) {
  return h("div", { class: `stat ${opts.kind || ""}`.trim() },
    h("div", { class: "stat-label", text: t(labelKey) }),
    h("div", { class: `stat-value ${opts.small ? "small" : ""}`.trim(), text: value }),
    opts.sub ? h("div", { class: "stat-sub", text: opts.sub }) : null
  );
}

export function kv(rows) {
  const grid = h("div", { class: "kv" });
  for (const row of rows) {
    if (!row) continue;
    const [label, value, kind] = row;
    grid.append(
      h("span", { class: "kv-k", text: typeof label === "string" ? label : String(label) }),
      h("span", { class: `kv-v ${kind || ""}`.trim(), text: value === undefined || value === null || value === "" ? t("common.dash") : String(value) })
    );
  }
  return grid;
}

export function field(label, control, hint) {
  return h("label", { class: "field" },
    h("span", { class: "field-label", text: label }),
    control,
    hint ? h("span", { class: "hint", text: hint }) : null
  );
}

export function input(attrs = {}) {
  return h("input", { class: "input", ...attrs });
}

export function select(options, attrs = {}) {
  const el = h("select", { class: "select", ...attrs });
  for (const [value, label] of options) el.appendChild(h("option", { value, text: label }));
  if (attrs.value !== undefined) el.value = attrs.value;
  return el;
}

export function button(label, attrs = {}) {
  const { kind = "", iconName, onClick, ...rest } = attrs;
  return h("button", { class: `btn ${kind}`.trim(), type: "button", ...rest, onClick }, iconName ? icon(iconName, 16) : null, h("span", { text: label }));
}

/* Disable a button and show it working while an async action runs. */
export async function withBusy(btn, fn) {
  if (!btn || btn.disabled) return undefined;
  const labelEl = btn.querySelector("span") || btn;
  const original = labelEl.textContent;
  btn.disabled = true;
  btn.classList.add("busy");
  labelEl.textContent = t("common.working");
  try {
    return await fn();
  } finally {
    btn.disabled = false;
    btn.classList.remove("busy");
    labelEl.textContent = original;
  }
}

export function empty(text, strong) {
  return h("div", { class: "empty" }, strong ? h("strong", { text: strong }) : null, h("span", { text }));
}

export function skeleton(count = 3) {
  return h("div", { class: "stack" }, Array.from({ length: count }, () => h("div", { class: "skeleton" })));
}

export function tag(text, kind = "") {
  return h("span", { class: `tag ${kind}`.trim(), text });
}

export function staleNote(at) {
  if (!at) return null;
  const seconds = Math.max(0, Math.round((Date.now() - at) / 1000));
  const age = seconds < 90 ? t("age.secondsAgo", { n: seconds }) : t("age.minutesAgo", { n: Math.round(seconds / 60) });
  return h("span", { class: "card-sub", text: t("common.cachedAt", { age }) });
}

/* Fill an existing .kv box with rows, replacing what it showed. */
export function fillKv(el, rows) {
  if (!el) return el;
  clear(el);
  append(el, Array.from(kv(rows).childNodes));
  return el;
}

/* A hint whose dictionary value carries static markup (<em>, <code>) from our
 * own dictionary file, never from device data. */
export function hintHtml(key) {
  const el = h("p", { class: "hint" });
  el.innerHTML = tHtml(key);
  return el;
}
