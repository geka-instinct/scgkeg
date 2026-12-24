/* SCGKEG — Diagnostics page
 * Doctor, diagnostic export, traffic proof, fail open, the read-only
 * commands, the environment snapshot, maintenance commands to copy, and the
 * raw backend output.
 */
import api from "../api.js";
import { t } from "../i18n.js";
import { h, clear } from "../core/dom.js";
import { card, cardHead, pageHead, button, withBusy, select, field, empty, fillKv, hintHtml } from "../core/widgets.js";
import { runJob } from "../core/jobs.js";
import { parseKeyValues, parseRows, orUnknown } from "../core/format.js";
import { notice, noticeError } from "../ui.js";

const MAINTENANCE = [
  { key: "cleanup", script: "qos_engine.sh", args: ["cleanup"] },
  { key: "emergency", script: "qos_engine.sh", args: ["emergency-cleanup"] },
  { key: "sweep", script: "qos_engine.sh", args: ["rollback-sweep", "<trigger>", "<iface>"], placeholders: true },
  { key: "prune", script: "analytics.sh", args: ["prune"] },
  { key: "init", script: "database.sh", args: ["init"] },
  { key: "repair", script: "database.sh", args: ["repair"] },
  { key: "migrate", script: "database.sh", args: ["migrate"] },
  { key: "delete", script: "database.sh", args: ["delete", "<file>", "<key>"], placeholders: true }
];

export default {
  id: "diagnostics",
  titleKey: "page.diagnostics",
  icon: "tools",

  async open(ctx) {
    // --- checks ---------------------------------------------------------
    const runDoctorBtn = button(t("diag.runDoctor"), { kind: "primary", iconName: "tools" });
    const exportBtn = button(t("diag.export"));
    const doctorOut = h("pre", { class: "pre" }, t("diag.doctorIdle"));

    const measureBtn = button(t("diag.measure"), { kind: "primary" });
    const offloadBtn = button(t("diag.offloadStatus"), { kind: "ghost" });
    const proofOut = h("pre", { class: "pre" }, t("diag.proofIdle"));

    // --- fail open ------------------------------------------------------
    const failOpenBtn = button(t("diag.failOpenButton"), { kind: "danger" });
    const failOpenDialog = h("div", { class: "sheet", hidden: true, role: "dialog", "aria-modal": "true" },
      h("div", { class: "sheet-card" },
        h("div", { class: "sheet-head" }, h("h2", { text: t("failOpen.title") })),
        h("p", { class: "hint", text: t("failOpen.body") }),
        h("div", { class: "row end" },
          (() => { const b = button(t("common.cancel"), { kind: "ghost" }); b.addEventListener("click", closeFailOpen); return b; })(),
          (() => {
            const b = button(t("failOpen.confirm"), { kind: "danger" });
            b.addEventListener("click", () => act(b, async () => {
              notice(await runJob(t("job.failingOpen"), "qos_engine.sh", ["fail-open"]), "ok");
              closeFailOpen();
            }));
            return b;
          })()
        )
      )
    );
    function closeFailOpen() { failOpenDialog.hidden = true; }
    failOpenBtn.addEventListener("click", () => {
      failOpenDialog.hidden = false;
      const cancel = failOpenDialog.querySelector(".btn.ghost");
      if (cancel) cancel.focus();
    });
    failOpenDialog.addEventListener("click", event => { if (event.target === failOpenDialog) closeFailOpen(); });

    // --- safe reads -----------------------------------------------------
    const reads = [
      ["read.hotspotExplain", () => api.hotspotExplain()],
      ["read.hotspotStatus", () => api.hotspotStatus()],
      ["read.deviceStatus", () => api.deviceManagerStatus()],
      ["read.counters", async () => api.deviceCounters(await api.interfaceName())],
      ["read.datapathProbe", () => api.datapathProbeReport()]
    ];
    const readsRow = h("div", { class: "row" });
    const readOut = h("pre", { class: "pre" }, t("read.pick"));

    // --- environment ----------------------------------------------------
    const envKv = h("div", { class: "kv" });
    const envBox = h("div", { class: "card flush" }, envKv);

    // --- maintenance ----------------------------------------------------
    const maintList = h("div", { class: "list" });

    // --- raw ------------------------------------------------------------
    const rawOut = {
      caps: h("pre", { class: "pre" }),
      qos: h("pre", { class: "pre" }),
      analytics: h("pre", { class: "pre" }),
      log: h("pre", { class: "pre" }),
      usage: h("pre", { class: "pre" })
    };
    const rawRefresh = button(t("raw.refresh"), { kind: "ghost sm" });

    ctx.root.append(
      pageHead("page.diagnostics", "page.diagnostics.sub"),
      card({ head: cardHead("diag.title") },
        h("div", { class: "row" }, runDoctorBtn, exportBtn),
        doctorOut,
        h("p", { class: "hint", text: t("diag.exportIdle") })
      ),
      card({ head: cardHead("diag.proofTitle") },
        h("div", { class: "row" }, measureBtn, offloadBtn),
        proofOut,
        h("p", { class: "hint", text: t("diag.proofHint") })
      ),
      card({ head: cardHead("diag.failOpenTitle") },
        h("p", { class: "hint", text: t("diag.failOpenHint") }),
        h("div", { class: "row" }, failOpenBtn)
      ),
      card({ head: cardHead("diag.readsTitle") },
        readsRow,
        readOut,
        h("p", { class: "hint", text: t("read.hint") })
      ),
      card({ head: cardHead("diag.envTitle") },
        h("div", { class: "scroll" }, envBox),
        h("p", { class: "hint", text: t("diag.envHint") })
      ),
      card({ head: cardHead("diag.maintenanceTitle") },
        h("p", { class: "hint", text: t("diag.maintenanceHint") }),
        maintList
      ),
      h("details", { class: "fold" },
        h("summary", { text: t("diag.rawSummary") }),
        h("div", { class: "fold-body stack" },
          hintHtml("raw.hint"),
          h("div", { class: "row" }, rawRefresh),
          h("div", { class: "card-sub", text: t("raw.caps") }), rawOut.caps,
          h("div", { class: "card-sub", text: t("raw.qos") }), rawOut.qos,
          h("div", { class: "card-sub", text: t("raw.analytics") }), rawOut.analytics,
          h("div", { class: "card-sub", text: t("raw.log") }), rawOut.log,
          h("div", { class: "card-sub", text: t("raw.quotaUsage") }), rawOut.usage
        )
      ),
      failOpenDialog
    );

    const act = async (btn, fn) => {
      try { await withBusy(btn, fn); } catch (error) { noticeError(error); }
    };

    runDoctorBtn.addEventListener("click", () => act(runDoctorBtn, async () => {
      doctorOut.textContent = t("diag.runningChecks");
      try {
        doctorOut.textContent = await runJob(t("job.runningDoctor"), "doctor.sh", []);
      } catch (error) {
        doctorOut.textContent = error.message || t("common.unknown");
      }
    }));
    exportBtn.addEventListener("click", () => act(exportBtn, async () => {
      doctorOut.textContent = t("diag.collecting");
      try {
        doctorOut.textContent = await runJob(t("job.exportingDiag"), "diag_export.sh", []);
        notice(t("notice.diagExported"), "ok");
      } catch (error) {
        doctorOut.textContent = error.message || t("common.unknown");
      }
    }));
    measureBtn.addEventListener("click", () => act(measureBtn, async () => {
      proofOut.textContent = t("diag.measuring");
      try {
        proofOut.textContent = await runJob(t("job.measuring"), "proof.sh", ["10"]);
      } catch (error) {
        proofOut.textContent = error.message || t("common.unknown");
      }
    }));
    offloadBtn.addEventListener("click", () => act(offloadBtn, async () => {
      const out = await api.offloadStatus();
      proofOut.textContent = String(out || "").trim() || t("common.dash");
    }));

    reads.forEach(([key, call]) => {
      const b = button(t(key), { kind: "sm" });
      b.addEventListener("click", () => act(b, async () => {
        readOut.textContent = t("common.loading");
        const result = await call();
        const text = String(result.stdout || "").trim();
        readOut.textContent = text || (result.ok ? t("read.empty") : t("common.notAvailable", { detail: orUnknown(result.stderr || result.code) }));
      }));
      readsRow.appendChild(b);
    });

    rawRefresh.addEventListener("click", () => act(rawRefresh, loadRaw));

    const loadEnv = async () => {
      try {
        const result = await api.environment();
        if (!ctx.alive()) return;
        const data = parseKeyValues(result.stdout || "");
        const rows = Object.keys(data).map(key => [key, data[key]]);
        fillKv(envKv, rows.length ? rows : [[t("diag.col.fact"), result.ok ? t("diag.envEmpty") : orUnknown(result.stderr || result.code)]]);
      } catch (error) {
        if (!ctx.alive()) return;
        fillKv(envKv, [[t("diag.col.fact"), error.message || t("common.unknown")]]);
      }
    };

    const loadMaintenance = async () => {
      let dir = "";
      try { dir = String(await api.moduleDir() || "").trim(); } catch (_) { dir = ""; }
      if (!ctx.alive()) return;
      clear(maintList);
      for (const entry of MAINTENANCE) {
        const copy = button(t("maint.copy"), { kind: "ghost sm" });
        const code = h("pre", { class: "code-block" }, dir
          ? "/system/bin/sh " + dir + "/scripts/" + entry.script + " " + entry.args.join(" ")
          : t("maint.noDir"));
        if (!dir) copy.disabled = true;
        copy.addEventListener("click", async () => {
          try {
            await navigator.clipboard.writeText(code.textContent);
            const label = copy.querySelector("span");
            if (label) label.textContent = t("maint.copied");
          } catch (_) {
            const label = copy.querySelector("span");
            if (label) label.textContent = t("maint.copyFailed");
          }
          setTimeout(() => {
            const label = copy.querySelector("span");
            if (label) label.textContent = t("maint.copy");
          }, 2000);
        });
        maintList.appendChild(h("div", { class: "item" },
          h("div", { class: "item-top" },
            h("span", { class: "item-title", text: t("maint." + entry.key + ".title") }),
            copy
          ),
          h("span", { class: "item-sub", text: t("maint." + entry.key + ".note") }),
          code
        ));
      }
    };

    async function loadRaw() {
      try {
        const iface = await api.interfaceName().catch(() => "");
        const [caps, qos, analytics, log, usage] = await Promise.all([
          api.capabilities().then(data => Object.keys(data).map(key => key + "=" + data[key]).join("\n")).catch(error => error.message),
          api.qosStatus().catch(error => error.message),
          api.analyticsStatus().then(result => typeof result === "string" ? result : String(result.stdout || result.stderr || "")).catch(error => error.message),
          api.logs(200).catch(error => error.message),
          api.quotaList().then(result => String(result.stdout || "")).catch(error => error.message)
        ]);
        if (!ctx.alive()) return;
        rawOut.caps.textContent = String(caps || "").trim() || t("common.dash");
        rawOut.qos.textContent = String(qos || "").trim() || t("common.dash");
        rawOut.analytics.textContent = String(analytics || "").trim() || t("common.dash");
        rawOut.log.textContent = String(log || "").trim() || t("common.dash");
        rawOut.usage.textContent = String(usage || "").trim() || t("common.dash");
      } catch (error) {
        if (!ctx.alive()) return;
        noticeError(error);
      }
    }

    document.addEventListener("keydown", event => {
      if (ctx.alive() && event.key === "Escape" && !failOpenDialog.hidden) closeFailOpen();
    });

    ctx.refresh = async () => { /* diagnostic reads are on demand */ };
    await loadEnv();
    await loadMaintenance();
  }
};
