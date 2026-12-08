/* SCGKEG WebUI translations
 * Author: GEKA (@GEKA_EP)
 * Channel: https://t.me/SCGKEG
 *
 * One lookup for every word the page shows. Keys are namespaced by screen
 * (devices.col.limit, quotas.empty, ...). A missing key falls back to
 * English and is recorded, so a half-translated page cannot ship quietly:
 * the node harness asserts the missing list is empty for both languages.
 *
 * Values are read at render time, not at load time, so switching language
 * re-renders from the same code path that drew the page the first time.
 */
import en from "./lang/en.js";
import ar from "./lang/ar.js";

const DICTS = { en, ar };
const FALLBACK = "en";
const missing = new Set();
let lang = FALLBACK;

export function setLang(next) {
  lang = Object.prototype.hasOwnProperty.call(DICTS, next) ? next : FALLBACK;
  return lang;
}

export function getLang() {
  return lang;
}

export function missingKeys() {
  return Array.from(missing).sort();
}

export function hasKey(key) {
  return Object.prototype.hasOwnProperty.call(DICTS[FALLBACK], key);
}

function interpolate(text, params) {
  if (!params) return text;
  return String(text).replace(/\{(\w+)\}/g, (whole, name) =>
    Object.prototype.hasOwnProperty.call(params, name) ? String(params[name]) : whole);
}

export function t(key, params) {
  const dict = DICTS[lang] || DICTS[FALLBACK];
  let value = dict[key];
  if (value === undefined) {
    if (lang !== FALLBACK) missing.add(`${lang}:${key}`);
    value = DICTS[FALLBACK][key];
  }
  if (value === undefined) {
    missing.add(`${FALLBACK}:${key}`);
    return key;
  }
  return interpolate(value, params);
}

// Static markup is allowed only from the dictionaries themselves: these
// strings are written in this repository, never assembled from device data.
// Anything measured on the device goes through textContent, never here.
export function tHtml(key, params) {
  return t(key, params);
}

export function applyToDom(root) {
  const scope = root || document;
  scope.querySelectorAll("[data-i18n]").forEach(element => {
    element.textContent = t(element.getAttribute("data-i18n"));
  });
  scope.querySelectorAll("[data-i18n-html]").forEach(element => {
    element.innerHTML = tHtml(element.getAttribute("data-i18n-html"));
  });
  scope.querySelectorAll("[data-i18n-placeholder]").forEach(element => {
    element.setAttribute("placeholder", t(element.getAttribute("data-i18n-placeholder")));
  });
  scope.querySelectorAll("[data-i18n-aria-label]").forEach(element => {
    element.setAttribute("aria-label", t(element.getAttribute("data-i18n-aria-label")));
  });
  scope.querySelectorAll("[data-i18n-title]").forEach(element => {
    element.setAttribute("title", t(element.getAttribute("data-i18n-title")));
  });
  if (document.documentElement) document.documentElement.setAttribute("lang", lang);
}

export default { t, tHtml, setLang, getLang, applyToDom, missingKeys, hasKey };
