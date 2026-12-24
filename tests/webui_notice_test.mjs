// Node harness for the notice the page shows when a startup read fails.
// Run by tests/test_webui_bridge.sh; never runs on the device.
// Usage: node webui_notice_test.mjs <project-root>
//
// Why this exists: the marker fields on the error (sectionReadFailed, detail)
// and the dictionary keys are each guarded by other tests, and both stayed
// green while ui.js was free to ignore the marker and print "The script said:"
// with nothing after it. This harness guards the join: it runs the real
// notice() and noticeError() source from webroot/js/ui.js against a stub DOM
// and asserts what a reader would actually see.
//
// It slices the two functions out of ui.js rather than importing the module,
// because ui.js calls init() at load and init() drives the whole page. The
// slice is taken by name from the source file, so a rewrite of those two
// functions fails here loudly instead of passing on a stale copy.

import { cpSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

const projectRoot = process.argv[2];
if (!projectRoot) {
  console.error("usage: node webui_notice_test.mjs <project-root>");
  process.exit(2);
}

let passed = 0;
let failed = 0;
function check(condition, label, extra = "") {
  if (condition) { passed++; console.log(`PASS: ${label}`); }
  else { failed++; console.log(`FAIL: ${label}${extra ? ` (${extra})` : ""}`); }
}
function eq(actual, expected, label) {
  check(actual === expected, label, `expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)}`);
}
function contains(haystack, needle, label) {
  check(String(haystack).includes(needle), label, `expected to contain ${JSON.stringify(needle)}, got ${JSON.stringify(haystack)}`);
}

const work = mkdtempSync(join(tmpdir(), "scgkeg-webui-notice-"));
process.on("exit", () => rmSync(work, { recursive: true, force: true }));

// The tree has no "type": "module", so a package.json in the copy makes the
// .js files importable as modules without renaming them (i18n.js imports
// ./lang/en.js by that exact path).
cpSync(join(projectRoot, "webroot/js"), join(work, "js"), { recursive: true });
writeFileSync(join(work, "package.json"), JSON.stringify({ type: "module" }));

const uiSource = readFileSync(join(work, "js/ui.js"), "utf8");
function slice(startMarker, endMarker) {
  const start = uiSource.indexOf(startMarker);
  if (start < 0) throw new Error(`ui.js no longer contains ${JSON.stringify(startMarker)}`);
  const end = uiSource.indexOf(endMarker, start);
  if (end < 0) throw new Error(`ui.js no longer contains ${JSON.stringify(endMarker)} after ${JSON.stringify(startMarker)}`);
  return uiSource.slice(start, end);
}

const harnessPath = join(work, "notice-under-test.mjs");
writeFileSync(harnessPath, [
  'import { t, setLang } from "./js/i18n.js";',
  'const $ = id => document.getElementById(id);',
  slice("export function notice(", "export function noticeError("),
  slice("export function noticeError(", "export function setText("),
  "export { setLang };",
].join("\n"));

// Stub DOM: the page has one notice box, and notice() writes text, class and
// hidden on it. Nothing else in the two functions touches the document.
const box = { textContent: "", className: "", hidden: true };
globalThis.document = { getElementById: id => (id === "notice" ? box : null) };

const { noticeError, setLang } = await import(pathToFileURL(harnessPath).href);
const { t } = await import(pathToFileURL(join(work, "js/i18n.js")).href);

function render(error) {
  box.textContent = "";
  box.className = "";
  box.hidden = true;
  noticeError(error);
  return { text: box.textContent, kind: box.className, hidden: box.hidden };
}

setLang("en");

// 1. A section failure with no script message: the plain sentence, and it
//    must not end on a colon with nothing after it.
const silent = render({ sectionReadFailed: true, section: "qos", detail: "", message: "exit 1", errno: 1 });
eq(silent.text, t("notice.sectionUnreadPlain"), "silent failure: the plain sentence is shown");
check(!silent.text.trim().endsWith(":"), "silent failure: the notice does not end on a colon", JSON.stringify(silent.text));
check(silent.text.trim().length > 0, "silent failure: the notice is not empty");
check(silent.kind.includes("error") && silent.hidden === false, "silent failure: it is shown as an error");

// 2. A section failure with a script message: the lead-in, then the script's
//    own words verbatim underneath.
const detail = "qos_engine: kernel refused the read";
const withDetail = render({ sectionReadFailed: true, section: "qos", detail, message: detail, errno: 1 });
eq(withDetail.text, `${t("notice.sectionUnread")}\n${detail}`, "script message: lead-in then the script's line");
contains(withDetail.text, detail, "script message: the script's words are kept verbatim");
check(withDetail.text.trim().endsWith(detail), "script message: the script's line comes last");

// 3. The same two cases in Arabic: the page's sentence is Arabic, and the
//    script's line underneath stays exactly as the script printed it.
setLang("ar");
const silentAr = render({ sectionReadFailed: true, section: "qos", detail: "", message: "exit 1", errno: 1 });
eq(silentAr.text, t("notice.sectionUnreadPlain"), "arabic silent failure: the plain sentence is shown");
check(!/[A-Za-z]/.test(silentAr.text), "arabic silent failure: no Latin words in the notice", silentAr.text);
check(!silentAr.text.trim().endsWith(":"), "arabic silent failure: the notice does not end on a colon", silentAr.text);
const withDetailAr = render({ sectionReadFailed: true, section: "qos", detail, message: detail, errno: 1 });
const [leadAr, ...restAr] = withDetailAr.text.split("\n");
check(!/[A-Za-z]/.test(leadAr), "arabic script message: the lead-in has no Latin words", leadAr);
eq(restAr.join("\n"), detail, "arabic script message: the script's line is untouched");

// 4. An error that is not a section failure keeps its own message: this
//    harness must not change how every other failure is shown.
setLang("en");
const plain = render({ message: "The WebUI bridge did not answer in time", timedOut: true });
eq(plain.text, "The WebUI bridge did not answer in time", "other errors: the message is shown as it is");
eq(plain.kind.trim(), "notice", "other errors: a timeout is not styled as a failure");

console.log(`\n${passed} passed, ${failed} failed`);
process.exit(failed ? 1 : 0);
