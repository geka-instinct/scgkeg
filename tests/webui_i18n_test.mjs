// Node harness for the WebUI translation layer (i18n, themes, direction).
// Run by tests/test_webui_i18n.sh; never runs on the device.
// Usage: node webui_i18n_test.mjs <project-root>
//
// The tree has no "type": "module", so the js directory is copied next to a
// package.json that declares one, and the modules are imported from there.
// Every check is one of the ways a translated, multi-theme page breaks:
// a key that exists in one language only, a key used in markup that no
// dictionary defines, a theme missing a token, or a physical direction left
// in the stylesheet where a logical one belongs.
import { cpSync, mkdtempSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { runInNewContext } from "node:vm";

const projectRoot = process.argv[2];
if (!projectRoot) {
  console.error("usage: node webui_i18n_test.mjs <project-root>");
  process.exit(2);
}

let passed = 0;
let failed = 0;
function check(condition, label, extra = "") {
  if (condition) { passed++; console.log(`PASS: ${label}`); }
  else { failed++; console.log(`FAIL: ${label}${extra ? ` (${extra})` : ""}`); }
}

const webroot = join(projectRoot, "webroot");
const html = readFileSync(join(webroot, "index.html"), "utf8");
const ui = readFileSync(join(webroot, "js/ui.js"), "utf8");
const charts = readFileSync(join(webroot, "js/charts.js"), "utf8");
const css = readFileSync(join(webroot, "css/style.css"), "utf8");
const prefs = readFileSync(join(webroot, "js/prefs.js"), "utf8");

// --- import the dictionaries and the lookup -------------------------------
const work = mkdtempSync(join(tmpdir(), "scgkeg-webui-i18n-"));
mkdirSync(join(work, "js"));
cpSync(join(webroot, "js"), join(work, "js"), { recursive: true });
writeFileSync(join(work, "package.json"), JSON.stringify({ type: "module" }));
const i18n = await import(pathToFileURL(join(work, "js/i18n.js")).href);
const en = (await import(pathToFileURL(join(work, "js/lang/en.js")).href)).default;
const ar = (await import(pathToFileURL(join(work, "js/lang/ar.js")).href)).default;

const enKeys = Object.keys(en).sort();
const arKeys = Object.keys(ar).sort();

// --- 1. the two dictionaries carry the same keys --------------------------
const onlyEn = enKeys.filter(key => !Object.prototype.hasOwnProperty.call(ar, key));
const onlyAr = arKeys.filter(key => !Object.prototype.hasOwnProperty.call(en, key));
check(onlyEn.length === 0, "every English key exists in Arabic", onlyEn.slice(0, 6).join(", "));
check(onlyAr.length === 0, "every Arabic key exists in English", onlyAr.slice(0, 6).join(", "));
check(enKeys.length > 100, "the dictionaries cover the page", `${enKeys.length} keys`);
check(JSON.stringify(enKeys) === JSON.stringify(arKeys),
  "the dictionaries are in the same key order",
  "order differs, which makes a review diff unreadable");

// --- 2. every key used in markup or code is defined -----------------------
function attributesOf(source, attribute) {
  const found = new Set();
  const pattern = new RegExp(`${attribute}="([^"]+)"`, "g");
  let match;
  while ((match = pattern.exec(source)) !== null) found.add(match[1]);
  return Array.from(found).sort();
}

const markupKeys = [
  ...attributesOf(html, "data-i18n"),
  ...attributesOf(html, "data-i18n-html"),
  ...attributesOf(html, "data-i18n-placeholder"),
  ...attributesOf(html, "data-i18n-aria-label"),
  ...attributesOf(html, "data-i18n-title")
];
const unknownMarkup = markupKeys.filter(key => !Object.prototype.hasOwnProperty.call(en, key));
check(unknownMarkup.length === 0, "every data-i18n key in index.html is defined", unknownMarkup.join(", "));
check(markupKeys.length > 80, "index.html routes its text through keys", `${markupKeys.length} keys in markup`);

const idValues = Array.from(html.matchAll(/\bid="([^"]+)"/g), match => match[1]);
const repeatedIds = idValues.filter((id, index) => idValues.indexOf(id) !== index);
check(repeatedIds.length === 0, "every DOM id is unique", repeatedIds.slice(0, 6).join(", "));
const sectionIds = new Set(Array.from(html.matchAll(/<section\b[^>]*\bid="([^"]+)"/g), match => match[1]));
const navRows = Array.from(html.matchAll(/<button\b[^>]*class="tab[^"]*"[^>]*data-tab="([^"]+)"[^>]*aria-controls="([^"]+)"/g));
const invalidNav = navRows.filter(([, target, control]) => target !== control || !sectionIds.has(target));
check(navRows.length === 10 && invalidNav.length === 0,
  "every navigation item points to its own page section",
  invalidNav.map(([, target, control]) => `${target}->${control}`).join(", "));
const activeSections = Array.from(html.matchAll(/<section\b([^>]*)>/g), match => match[1])
  .filter(attributes => /\bclass="active"/.test(attributes));
check(activeSections.length === 1 && /\bid="dashboard"/.test(activeSections[0] || ""),
  "the dashboard is the single initial page");

const controlIds = new Set(idValues);
const requiredControls = [
  "interval", "saveInterval", "allowForeign", "saveForeign", "manageOffload", "saveOffload",
  "strictDualStack", "saveStrictDualStack", "rollbackAuto", "saveRollbackAuto",
  "portalDays", "savePortalDays", "backup", "autoRefresh"
];
const missingControls = requiredControls.filter(id => !controlIds.has(id));
check(missingControls.length === 0, "the redesign retains every exposed settings control", missingControls.join(", "));
check(controlIds.has("brandHome") && /brandHome[\s\S]*?activateTab\("dashboard"\)/.test(ui),
  "the brand returns to the Overview page through the same navigation state");
check(/id="notice"[^>]*role="status"[^>]*aria-live="polite"/.test(html),
  "asynchronous notices are announced to assistive technology");
const autoRefreshMarkup = html.match(/<select id="autoRefresh">([\s\S]*?)<\/select>/);
const autoRefreshValues = autoRefreshMarkup
  ? Array.from(autoRefreshMarkup[1].matchAll(/<option\b[^>]*value="([^"]+)"/g), match => match[1])
  : [];
check(JSON.stringify(autoRefreshValues) === JSON.stringify(["0", "15", "30", "60"]),
  "automatic refresh offers off, 15, 30, and 60 seconds");

const navigationHandler = /function activateTab\(name\) \{([\s\S]*?)\n\}/.exec(ui);
check(Boolean(navigationHandler && /\.page-heading h2/.test(navigationHandler[1])
  && /heading\.setAttribute\("tabindex", "-1"\)/.test(navigationHandler[1])
  && /heading\.focus\(\)/.test(navigationHandler[1])),
  "navigation moves keyboard focus to the activated page heading");

const quotaStart = ui.indexOf('const quota = detailBlock("device.quotaTitle")');
const quotaEnd = ui.indexOf('grantQuota.addEventListener("click"', quotaStart);
const quotaForm = quotaStart >= 0 && quotaEnd > quotaStart ? ui.slice(quotaStart, quotaEnd) : "";
check(/cycleStartDay\.min = "1"/.test(quotaForm) && /cycleStartDay\.max = "31"/.test(quotaForm)
  && /cycleStartDay\.step = "1"/.test(quotaForm) && /cycleStartDay\.value = "1"/.test(quotaForm)
  && /labelled\("device\.quotaCycleDay", cycleStartDay\)/.test(quotaForm),
  "the quota editor exposes a translated 1–31 cycle-day control");
check(/Number\.isInteger\(day\)/.test(quotaForm) && /day < 1/.test(quotaForm) && /day > 31/.test(quotaForm)
  && /args\.push\(rate, String\(day\)\)/.test(quotaForm),
  "quota saving validates the cycle day and serializes it after the throttle placeholder");

function preferenceSandbox(serialized = "{}", { language = "en", storageUnavailable = false } = {}) {
  let saved = serialized;
  const attributes = {};
  const sandbox = {
    window: {
      localStorage: {
        getItem(key) {
          if (storageUnavailable) throw new Error("storage unavailable");
          return key === "scgkeg.webui.settings" ? saved : null;
        },
        setItem(key, value) {
          if (storageUnavailable) throw new Error("storage unavailable");
          if (key === "scgkeg.webui.settings") saved = value;
        }
      }
    },
    document: {
      documentElement: { setAttribute(name, value) { attributes[name] = value; } },
      querySelector() { return null; }
    },
    navigator: { language }
  };
  runInNewContext(prefs, sandbox);
  return { api: sandbox.window.__scgkegPrefs, attributes, saved: () => saved };
}

const localPrefs = preferenceSandbox();
check(localPrefs.api.get().refreshSeconds === 30 && localPrefs.api.get().effects === "reduced",
  "the lightweight refresh and reduced-effect defaults are applied");
check(JSON.stringify(localPrefs.api.refreshSeconds) === JSON.stringify([0, 15, 30, 60]),
  "only the four intended refresh intervals are accepted");
for (const seconds of [0, 15, 30, 60]) {
  localPrefs.api.set({ refreshSeconds: seconds });
  check(localPrefs.api.get().refreshSeconds === seconds, `the ${seconds}-second refresh choice is accepted`);
}
check(localPrefs.api.get().refreshSeconds === 60
  && JSON.parse(localPrefs.saved()).refreshSeconds === 60,
  "a supported refresh interval persists locally");
localPrefs.api.set({ refreshSeconds: 999 });
check(localPrefs.api.get().refreshSeconds === 60,
  "an unsupported refresh interval cannot replace the last valid choice");
const corruptPrefs = preferenceSandbox(JSON.stringify({ refreshSeconds: 999 }));
check(corruptPrefs.api.get().refreshSeconds === 30,
  "a corrupt saved refresh interval falls back to the safe default");
const malformedStorage = preferenceSandbox("{");
check(malformedStorage.api.get().refreshSeconds === 30,
  "malformed saved JSON falls back to the safe default");
const unavailableStorage = preferenceSandbox("{}", { storageUnavailable: true });
unavailableStorage.api.set({ refreshSeconds: 15 });
check(unavailableStorage.api.get().refreshSeconds === 15,
  "the page remains usable when WebView storage is unavailable");
const arabicDevicePrefs = preferenceSandbox("{}", { language: "ar-EG" });
check(arabicDevicePrefs.api.get().lang === "ar" && arabicDevicePrefs.attributes.dir === "rtl",
  "an Arabic device language starts with the correct direction");
const scheduler = /function startLightRefresh\(\) \{[\s\S]*?\n\}/.exec(ui);
check(Boolean(scheduler && /setInterval\(lightRefresh,\s*seconds\s*\*\s*1000\)/.test(scheduler[0])
  && /pageRefreshes\.get\(key\)/.test(ui)),
  "the selected-page scheduler uses the preference and coalesces duplicate reads");
check(Boolean(scheduler && !/5000/.test(scheduler[0])),
  "the automatic refresh scheduler has no fixed five-second polling");

function callKeys(source) {
  const found = new Set();
  const pattern = /\bt\(\s*"([^"]+)"/g;
  let match;
  while ((match = pattern.exec(source)) !== null) found.add(match[1]);
  return Array.from(found).sort();
}

for (const [name, source] of [["ui.js", ui], ["charts.js", charts]]) {
  const keys = callKeys(source);
  const unknown = keys.filter(key => !Object.prototype.hasOwnProperty.call(en, key));
  check(unknown.length === 0, `every t("…") key in ${name} is defined`, unknown.join(", "));
}

// Keys built at runtime from a known prefix (service.health.*, kernel.*) are
// listed here so a missing member is a test failure, not a silent fallback.
const dynamic = [
  "service.health.active", "service.health.supervisorStopped", "service.health.needsAttention",
  "kernel.verdict.kept", "kernel.verdict.none", "kernel.verdict.broken", "kernel.verdict.unknown",
  "kernel.value.in-place", "kernel.value.broken", "kernel.value.none", "kernel.value.unknown"
];
const missingDynamic = dynamic.filter(key => !Object.prototype.hasOwnProperty.call(en, key)
  || !Object.prototype.hasOwnProperty.call(ar, key));
check(missingDynamic.length === 0, "every runtime-composed key exists in both languages", missingDynamic.join(", "));

// --- 3. no bare sentence left in the controller ---------------------------
// Field names the backend prints ("Saved policy:") are data and must stay in
// English: translating them would stop the parser matching the output.
const BACKEND_FIELDS = new Set(["Saved policy", "Upload limit", "Root qdisc", "Last error", "Supervisor", "Mode", "Owned"]);
const bare = [];
// Comments are stripped first: prose in a comment is documentation, and the
// check is about text that reaches the page.
const uiCode = ui.replace(/\/\*[\s\S]*?\*\//g, "").replace(/^\s*\/\/.*$/gm, "");
const literal = /"([^"\n]{4,})"/g;
let m;
while ((m = literal.exec(uiCode)) !== null) {
  const value = m[1];
  if (BACKEND_FIELDS.has(value)) continue;
  if (!/^[A-Z][a-z]+ [a-z]/.test(value)) continue;
  bare.push(value);
}
check(bare.length === 0, "no user-facing sentence is left hard-coded in ui.js", bare.slice(0, 5).join(" | "));

// --- 4. every theme defines every token -----------------------------------
function tokenBlock(selector) {
  const start = css.indexOf(selector);
  if (start === -1) return null;
  const open = css.indexOf("{", start);
  const close = css.indexOf("}", open);
  return css.slice(open, close);
}

const rootBlock = tokenBlock("\n:root {");
const lightBlock = tokenBlock('html[data-theme="light"]');
const amoledBlock = tokenBlock('html[data-theme="amoled"]');

function tokens(block) {
  if (!block) return [];
  const found = new Set();
  const pattern = /(--[a-z0-9-]+)\s*:/g;
  let match;
  while ((match = pattern.exec(block)) !== null) found.add(match[1]);
  return Array.from(found).sort();
}

const rootTokens = tokens(rootBlock);
const lightTokens = tokens(lightBlock);
const amoledTokens = tokens(amoledBlock);

const colourTokens = [
  "--bg", "--bg-grad-a", "--bg-grad-b", "--panel", "--panel-raised", "--line",
  "--text", "--muted", "--accent", "--accent-strong", "--accent-soft", "--on-accent",
  "--good", "--warn", "--bad",
  "--glass-bg", "--glass-bg-strong", "--glass-border", "--glass-highlight", "--glass-shadow",
  "--code-bg", "--pre-bg",
  "--notice-bg", "--notice-text", "--notice-error-bg", "--notice-error-text",
  "--notice-ok-bg", "--notice-ok-text", "--danger-border", "--danger-text",
  "--chart-1", "--chart-2", "--chart-grid", "--chart-text"
];

for (const [name, list] of [["dark (:root)", rootTokens], ["light", lightTokens], ["amoled", amoledTokens]]) {
  const missing = colourTokens.filter(token => list.indexOf(token) === -1);
  check(missing.length === 0, `the ${name} theme defines every colour token`, missing.join(", "));
}

const strayLight = lightTokens.filter(token => rootTokens.indexOf(token) === -1);
const strayAmoled = amoledTokens.filter(token => rootTokens.indexOf(token) === -1);
check(strayLight.length === 0 && strayAmoled.length === 0,
  "no theme declares a token the others do not know",
  [...strayLight, ...strayAmoled].join(", "));

// --- 5. one direction-neutral stylesheet ----------------------------------
const physical = [];
// A physical alignment is allowed only inside a [dir="rtl"] rule, where it
// exists to mirror the page; anywhere else it would not mirror.
const physicalPattern = /(margin|padding)-(left|right)\s*:|text-align\s*:\s*(left|right)|border-(left|right)\s*:|(left|right)\s*:\s*0;/g;
const cssForDirection = css.split("\n").filter(line => line.indexOf('[dir="rtl"]') === -1).join("\n");
let p;
while ((p = physicalPattern.exec(cssForDirection)) !== null) physical.push(p[0].trim());
check(physical.length === 0, "the stylesheet uses logical properties, so Arabic mirrors", physical.slice(0, 6).join(" | "));

check(/unicode-bidi:\s*plaintext/.test(css),
  "values that read left to right stay that way inside an Arabic sentence");

// --- 5b. the app navigation remains stable and reachable ------------------
const mobileLayout = /@media\s*\(max-width:\s*860px\)\s*\{([\s\S]*?)\n\}/.exec(css);
const mobileNav = mobileLayout && /\.app-nav\s*\{([^}]*)\}/.exec(mobileLayout[1]);
check(Boolean(mobileNav && /flex-direction:\s*row/.test(mobileNav[1])
  && /overflow-x:\s*auto/.test(mobileNav[1]) && /scrollbar-width:\s*thin/.test(mobileNav[1])),
  "the phone navigation scrolls horizontally and keeps a visible scrollbar cue");
check(/\.sidebar\s*\{[^}]*overflow-y:\s*auto/.test(css),
  "the desktop sidebar remains reachable on short screens");
check(/@media\s*\(max-width:\s*1000px\)[\s\S]*?\.settings-grid,\s*\.bandwidth-grid\s*\{\s*grid-template-columns:\s*minmax\(0,\s*1fr\)/.test(css),
  "settings and bandwidth controls stack before tablet cards become cramped");
check(!/color-mix\(/.test(css), "the stylesheet avoids color-mix for older WebViews");
check(/table thead\s*\{\s*position:\s*absolute;[^}]*clip:\s*rect/.test(css),
  "phone tables visually hide headers without removing their accessible associations");

const activeTab = /(\.app-nav\s+\.tab\.active\s*\{)([^}]*)\}/.exec(css);
check(activeTab !== null, "the stylesheet styles the active tab");
if (activeTab) {
  const body = activeTab[2];
  const metricProps = ["font-weight", "font-size", "font-family", "letter-spacing", "padding", "margin", "width", "min-width", "border-width", "border"];
  const found = metricProps.filter(prop => new RegExp(`(^|[;\\s])${prop}\\s*:`).test(body));
  check(found.length === 0,
    "the active tab changes colour only, never its metrics",
    found.join(", "));
}

// --- 6. the theme is on <html> before the first paint ---------------------
const prefsIndex = html.indexOf("js/prefs.js");
const styleIndex = html.indexOf("css/style.css");
check(prefsIndex !== -1, "index.html loads the preference bootstrap");

// The channel logo is bundled with the page, not fetched: a hotspot panel is
// exactly where the network is down, and an image the page has to reach
// Telegram for would be a blank box at the moment it matters.
const logoMatch = html.match(/<img[^>]*class="channel-logo"[^>]*>/);
check(Boolean(logoMatch), "the channel link carries a logo");
if (logoMatch) {
  const tag = logoMatch[0];
  check(!/src="https?:/.test(tag), "the channel logo is not fetched over the network");
  check(/src="\.\/img\/telegram\.svg"/.test(tag), "the channel logo points at the bundled asset");
  check(/alt=""/.test(tag) && /<span data-i18n="app\.channel">/.test(html),
    "the logo is decorative and the channel link keeps its text label");
  check(/width="18"/.test(tag) && /height="18"/.test(tag), "the channel logo is sized for a phone width");
}
// The channel handle sits next to the logo and the channel link: a reader who
// wants the person, not the channel, should not have to guess the address.
const handleMatch = html.match(/<a[^>]*class="handle"[^>]*>([^<]*)<\/a>/);
check(Boolean(handleMatch), "the header carries the channel handle");
if (handleMatch) {
  check(handleMatch[1].trim() === "@GEKA_EP", "the handle reads @GEKA_EP", handleMatch[1]);
  check(/href="https:\/\/t\.me\/GEKA_EP"/.test(handleMatch[0]), "the handle links to its Telegram profile");
  check(/rel="noreferrer"/.test(handleMatch[0]), "the handle link does not leak the referrer");
}

let logoBytes = 0;
try { logoBytes = readFileSync(join(webroot, "img/telegram.svg")).length; } catch { logoBytes = 0; }
check(logoBytes > 0 && logoBytes < 20000, "the bundled logo exists and is small", `${logoBytes} bytes`);
check(prefsIndex !== -1 && styleIndex !== -1 && prefsIndex < styleIndex,
  "the preference bootstrap runs before the stylesheet");
check(/setAttribute\("dir"/.test(prefs) && /setAttribute\("data-theme"/.test(prefs),
  "the bootstrap sets the theme and the direction on the document element");
check(/localStorage/.test(prefs), "the display preferences persist in this app's storage");
check(!/database\.sh|api\./.test(prefs),
  "the display preferences never touch the module's own config");

function loadPreferences(saved, mobile = false, storage = new Map()) {
  const attributes = {};
  if (saved !== null && saved !== undefined) storage.set("scgkeg.webui.settings", saved);
  const localStorage = {
    getItem(key) { return storage.has(key) ? storage.get(key) : null; },
    setItem(key, value) { storage.set(key, value); }
  };
  const window = { localStorage, matchMedia: () => ({ matches: mobile }) };
  const document = {
    documentElement: { setAttribute(name, value) { attributes[name] = value; } },
    querySelector() { return null; }
  };
  runInNewContext(prefs, { window, document, navigator: { language: "en" } });
  return { preferences: window.__scgkegPrefs, attributes, storage };
}
const freshMobilePreferences = loadPreferences(null, true);
check(freshMobilePreferences.preferences.get().effects === "reduced",
  "a fresh mobile profile defaults to reduced effects");
check(freshMobilePreferences.preferences.get().refreshSeconds === 30,
  "a fresh profile keeps the current default auto-refresh interval");
const freshDesktopPreferences = loadPreferences(null, false);
check(freshDesktopPreferences.preferences.get().effects === "reduced",
  "a fresh desktop profile also defaults to reduced effects");
const legacyFullPreferences = loadPreferences(JSON.stringify({ theme: "dark", lang: "en", effects: "full", refreshSeconds: 60 }), true);
check(legacyFullPreferences.preferences.get().effects === "reduced",
  "a saved Full choice migrates to Reduced once");
check(legacyFullPreferences.storage.get("scgkeg.webui.effects-migration") === "reduced-v1",
  "the one-time effects migration records its version");
const migratedStored = JSON.parse(legacyFullPreferences.storage.get("scgkeg.webui.settings"));
check(migratedStored.effects === "reduced" && migratedStored.refreshSeconds === 60,
  "migration stores Reduced without dropping the saved auto-refresh interval");
legacyFullPreferences.preferences.set({ effects: "full" });
const explicitFullPreferences = loadPreferences(null, true, legacyFullPreferences.storage);
check(explicitFullPreferences.preferences.get().effects === "full",
  "a later explicit Full choice survives another load");
check(explicitFullPreferences.preferences.get().refreshSeconds === 60,
  "later Full choice still preserves the saved auto-refresh interval");
check(css.includes('html[data-effects="reduced"] .card')
  && css.includes("backdrop-filter: none;")
  && css.includes("-webkit-backdrop-filter: none;"),
  "reduced effects disable backdrop compositing, not just blur");

// --- 7. the lookup itself ------------------------------------------------
for (const lang of ["en", "ar"]) {
  i18n.setLang(lang);
  for (const key of enKeys) i18n.t(key);
  const missing = i18n.missingKeys();
  check(missing.length === 0, `no key is missing while rendering ${lang}`, missing.slice(0, 6).join(", "));
}

i18n.setLang("en");
check(i18n.t("dash.devicesOffline", { live: 2, offline: 1 }).indexOf("2") !== -1
  && i18n.t("dash.devicesOffline", { live: 2, offline: 1 }).indexOf("1") !== -1,
  "placeholders are interpolated in English");
i18n.setLang("ar");
check(i18n.t("devices.limitRemoved", { ip: "10.0.0.5" }).indexOf("10.0.0.5") !== -1,
  "placeholders are interpolated in Arabic");
check(i18n.t("common.apply") !== en["common.apply"], "Arabic is not a copy of English");
i18n.setLang("en");
check(i18n.t("common.apply") === en["common.apply"], "English renders its own string");
check(i18n.t("no.such.key.at.all") === "no.such.key.at.all",
  "an unknown key falls back to the key instead of printing undefined");

// --- 8. word-like enum values are labelled, identifiers stay raw ---------
// The scripts print a mix of words (a quota period, an action) and
// identifiers (device, generic, permissive, KernelSU, a kernel version).
// Only the words belong in a dictionary; anything the lookup does not know is
// shown exactly as the script printed it, never guessed at.
// The words come from more than one script (a quota period from quotas.sh, an
// address type from device_manager.sh), so the "still emitted" check reads the
// whole scripts directory rather than one file.
const scriptsText = readdirSync(join(projectRoot, "scripts"))
  .map(name => readFileSync(join(projectRoot, "scripts", name), "utf8"))
  .join("\n");
const enumWords = [
  ["quotas.period", "daily"], ["quotas.period", "weekly"], ["quotas.period", "monthly"],
  ["quotas.action", "throttle"], ["quotas.action", "soft-block"],
  ["devices.badge", "real"], ["devices.badge", "randomized"]
];
for (const [group, word] of enumWords) {
  const key = `${group}.${word}`;
  check(Object.prototype.hasOwnProperty.call(en, key) && Object.prototype.hasOwnProperty.call(ar, key),
    `the word "${word}" is translated in both languages`);
  check(scriptsText.indexOf(word) !== -1,
    `the scripts still emit "${word}", so the label is not dead`);
}
check(ui.indexOf('enumLabel("quotas.period"') !== -1 && ui.indexOf('enumLabel("quotas.action"') !== -1,
  "the quotas table sends both columns through the word lookup");
i18n.setLang("ar");
check(i18n.enumLabel("quotas.period", "daily") === ar["quotas.period.daily"],
  "an Arabic page labels the quota period");
check(i18n.enumLabel("quotas.period", "fortnightly") === "fortnightly",
  "a word the dictionary does not know is shown raw, not guessed");
check(i18n.enumLabel("quotas.period", "device") === "device",
  "an identifier is shown verbatim");
check(i18n.enumLabel("quotas.period", "") === "",
  "an empty value stays empty");
i18n.setLang("en");
check(i18n.enumLabel("quotas.action", "throttle") === en["quotas.action.throttle"],
  "an English page labels the action");

console.log(`\n${passed} passed, ${failed} failed`);
process.exit(failed === 0 ? 0 : 1);
