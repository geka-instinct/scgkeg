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
// Every controller module under js/ (charts.js, core/, pages/) is scanned for
// translation keys and runtime word lookups; dictionaries, loader and prefs are not.
function jsFiles(dir) {
  const out = [];
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const full = join(dir, entry.name);
    if (entry.isDirectory()) out.push(...jsFiles(full));
    else if (entry.name.endsWith(".js")) out.push(full);
  }
  return out;
}
const modules = jsFiles(join(webroot, "js"))
  .filter(file => !file.includes(join("js", "lang")) && !file.endsWith(join("js", "i18n.js")) && !file.endsWith(join("js", "prefs.js")))
  .map(file => [file.slice(join(webroot, "js").length + 1), readFileSync(file, "utf8")]);
const allJs = modules.map(m => m[1]).join("\n");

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
check(markupKeys.length > 10, "index.html routes its text through keys", `${markupKeys.length} keys in markup`);

function callKeys(source) {
  const found = new Set();
  const pattern = /\bt\(\s*"([^"]+)"/g;
  let match;
  while ((match = pattern.exec(source)) !== null) found.add(match[1]);
  return Array.from(found).sort();
}

// A key ending in "." is a runtime-composed prefix: every dictionary member
// starting with it must exist in both languages, and there must be at least one.
for (const [name, source] of modules) {
  const keys = callKeys(source);
  const unknown = [];
  for (const key of keys) {
    if (key.endsWith(".")) {
      const members = enKeys.filter(k => k.startsWith(key));
      const missingAr = members.filter(k => !Object.prototype.hasOwnProperty.call(ar, k));
      if (members.length === 0 || missingAr.length) unknown.push(key + "*");
    } else if (!Object.prototype.hasOwnProperty.call(en, key) || !Object.prototype.hasOwnProperty.call(ar, key)) {
      unknown.push(key);
    }
  }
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

// --- 5b. the tab bar cannot reflow when the selection changes ------------
// A bold or wider selected pill moves the wrap point, so the bar jumps when
// it is tapped. Two assertions: the phone bar is a fixed-column grid, and the
// active state changes colour only.
check(/.tabbar\s*\{[^}]*grid-template-columns:\s*repeat\(5,\s*minmax\(0,\s*1fr\)\)/.test(css),
  "the phone tab bar uses a fixed five-column grid");

const activeTab = /(\.tab\.active\s*\{)([^}]*)\}/.exec(css);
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
  check(/alt="[^"]+"/.test(tag), "the channel logo has alt text for when it does not render");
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
check(allJs.indexOf('enumLabel("quotas.period"') !== -1 && allJs.indexOf('enumLabel("quotas.action"') !== -1,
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
