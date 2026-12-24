/* SCGKEG WebUI v2 — background jobs
 * Every state-changing command runs detached through webui_job.sh: the start
 * call returns in milliseconds, so a tap never freezes the page while the
 * device takes the state lock or runs its tc calls. The poll is one small
 * read per second; while it runs the page shows a progress bar with the
 * elapsed seconds, so a slow apply reads as progress instead of a hang.
 */
import api, { parseJobStatus } from "../api.js";
import { t } from "../i18n.js";

let bar = null;
let active = 0;
let waiters = new Set();

function barElements() {
  if (bar) return bar;
  bar = { box: document.getElementById("jobbar"), text: document.getElementById("jobbarText") };
  return bar;
}

export function jobActive() {
  return active > 0;
}

export function onJobIdle(fn) {
  waiters.add(fn);
  return () => waiters.delete(fn);
}

function setBar(label, seconds) {
  const { box, text } = barElements();
  if (!box || !text) return;
  if (label === null) { box.hidden = true; return; }
  text.textContent = t("job.running", { label, seconds });
  box.hidden = false;
}

export async function runJob(label, scriptName, args = [], timeoutMs = 120000) {
  const id = await api.startJob(scriptName, args);
  const started = Date.now();
  active += 1;
  setBar(label, 0);
  try {
    for (;;) {
      const parsed = parseJobStatus(await api.jobStatus(id));
      if (parsed.status === "done") {
        if (parsed.code !== 0) throw new Error(parsed.output || t("job.failedExit", { label, code: parsed.code }));
        return parsed.output;
      }
      if (parsed.status !== "running") throw new Error(parsed.output || t("job.failedStatus", { label, status: parsed.status }));
      if (Date.now() - started > timeoutMs) throw new Error(t("job.timedOut", { label, seconds: Math.floor(timeoutMs / 1000) }));
      setBar(label, Math.floor((Date.now() - started) / 1000));
      await new Promise(resolve => setTimeout(resolve, 800));
    }
  } finally {
    active -= 1;
    if (active <= 0) {
      active = 0;
      setBar(null);
      waiters.forEach(fn => { try { fn(); } catch (_) { /* ignore */ } });
    }
    try { await api.forgetJob(id); } catch (_) { /* already gone */ }
  }
}
