/* SCGKEG — Portal page
 * The captive portal gate: its live state, the switch, the interception
 * method and probe reply, the registered devices and the held clients.
 */
import api, { assertMAC } from "../api.js";
import { t, enumLabel } from "../i18n.js";
import { h, clear, replace } from "../core/dom.js";
import { card, cardHead, pageHead, button, withBusy, select, field, empty, tag, fillKv, staleNote } from "../core/widgets.js";
import { readCache, writeCache } from "../core/store.js";
import { runJob } from "../core/jobs.js";
import { portalFields, parseReport, parseRows, ageText, orUnknown } from "../core/format.js";
import { notice, noticeError } from "../ui.js";

const CACHE = "portal";
const METHODS = ["redirect", "dnat-gateway", "dnat-loopback", "redirect-altport", "redirect-all", "probe", "probe-ips", "all-http-redirect"];
const METHOD_KEYS = {
  "redirect": "portal.method.redirect",
  "dnat-gateway": "portal.method.dnatGateway",
  "dnat-loopback": "portal.method.dnatLoopback",
  "redirect-altport": "portal.method.altport",
  "redirect-all": "portal.method.redirectAll",
  "probe": "portal.method.probe",
  "probe-ips": "portal.method.probeIps",
  "all-http-redirect": "portal.method.allHttpRedirect"
};

function portalWord(value) {
  return enumLabel("portal.enum", value);
}

export default {
  id: "portal",
  titleKey: "page.portal",
  icon: "shield",
  primary: true,

  open(ctx) {
    const stateKv = h("div", { class: "kv" });
    const toggleBtn = button(t("portal.switchOn"), { kind: "primary" });
    const stateAge = h("div", { class: "age" });

    const methodHint = h("p", { class: "hint" });
    const method = select(METHODS.map(value => [value, t(METHOD_KEYS[value])]), {});
    const reply = select([["200", t("portal.reply.200")], ["302", t("portal.reply.302")]], {});
    const replyHint = h("p", { class: "hint", text: t("portal.replyHint") });

    const previewCard = card({ head: cardHead("portal.title") },
      h("p", { class: "hint", text: t("portal.previewFirst") }),
      h("pre", { class: "code-block" }, h("code", null, "")),
      h("p", { class: "hint", id: "previewNext" }, ""),
      h("div", { class: "row" }, ),
    );
    previewCard.hidden = true;
    const previewUrl = previewCard.querySelector("code");
    const previewNext = previewCard.querySelector("#previewNext");
    const trialBtn = button(t("portal.previewStart"), { kind: "primary" });
    previewCard.querySelector(".row").appendChild(trialBtn);
    const trialCounters = h("p", { class: "hint" });
    const trialMacs = h("p", { class: "hint" });
    previewCard.append(h("div", { class: "stack tight" },
      h("div", { class: "card-sub", text: t("portal.trialReportTitle") }), trialCounters, trialMacs));

    const registeredBox = h("div", { class: "list" });
    const pendingBox = h("div", { class: "list" });
    const diagOut = h("pre", { class: "pre", hidden: true });
    const diagBtn = button(t("portal.diagnose"), { kind: "ghost" });

    ctx.root.append(
      pageHead("page.portal", "page.portal.sub"),
      card({ head: cardHead("portal.title") },
        stateKv,
        h("div", { class: "row" }, toggleBtn),
        h("p", { class: "hint", text: t("portal.hint") }),
        stateAge
      ),
      card({ head: cardHead("portal.method") },
        field(t("portal.method"), method),
        methodHint,
        field(t("portal.reply"), reply),
        replyHint
      ),
      previewCard,
      card({ head: cardHead("portal.registered"), class: "flush" }, registeredBox),
      card({ head: cardHead("portal.pendingTitle"), class: "flush" }, pendingBox, h("p", { class: "hint", text: t("portal.pendingHint") })),
      card({ head: cardHead("portal.diagnoseTitle") }, h("div", { class: "row" }, diagBtn), diagOut)
    );

    const act = async (btn, fn) => {
      try { await withBusy(btn, fn); } catch (error) { noticeError(error); }
    };

    const paintStatus = data => {
      const fields = portalFields(data.status || "");
      if (data.status) {
        fillKv(stateKv, [
          [t("portal.state"), portalWord(fields.state || "down")],
          [t("portal.server"), portalWord(fields.server || "unknown")],
          [t("portal.v6"), portalWord(fields.v6 || "unavailable")],
          [t("portal.enabled"), portalWord(fields.enabled || "no")]
        ]);
      } else {
        fillKv(stateKv, [
          [t("portal.state"), portalWord("unavailable")],
          [t("portal.server"), portalWord("unknown")],
          [t("portal.v6"), portalWord("unknown")],
          [t("portal.enabled"), portalWord("unknown")]
        ]);
      }
      const on = data.status ? (fields.enabled || "no") === "yes" : false;
      toggleBtn.dataset.next = on ? "0" : "1";
      const label = toggleBtn.querySelector("span");
      if (label) label.textContent = t(on ? "portal.switchOff" : "portal.switchOn");

      if (!method.dataset.wired) {
        method.addEventListener("change", async () => {
          try {
            await api.setSetting("portal_method", method.value);
            methodHint.textContent = t("portal.methodHint." + method.value);
            notice(t("portal.methodSaved", { method: method.value }), "ok");
          } catch (error) { noticeError(error); }
        });
        reply.addEventListener("change", async () => {
          try {
            await api.setSetting("portal_reply", reply.value);
            notice(t("portal.replySaved", { reply: reply.value }), "ok");
          } catch (error) { noticeError(error); }
        });
        method.dataset.wired = "1";
      }
      if (METHODS.includes(fields.method)) method.value = fields.method;
      method.disabled = fields.trial === "yes";
      methodHint.textContent = t("portal.methodHint." + (METHODS.includes(method.value) ? method.value : "redirect"));
      reply.value = fields.reply === "302" ? "302" : "200";
      reply.disabled = fields.trial === "yes";

      const preview = fields.state === "preview";
      previewCard.hidden = !preview;
      previewUrl.textContent = fields.gateway && fields.gateway !== "none" ? "http://" + fields.gateway + "/cgi-bin/register" : "";
      previewNext.textContent = fields.trial === "yes" ? t("portal.previewNext") + " http://192.0.2.1/cgi-bin/register" : "";
      previewNext.hidden = fields.trial !== "yes";
      const trialLabel = trialBtn.querySelector("span");
      if (trialLabel) trialLabel.textContent = t(fields.trial === "yes" ? "portal.previewStop" : "portal.previewStart");
      trialBtn.disabled = fields.trial !== "yes" && (!fields.receipt || fields.receipt === "none");
      trialBtn.dataset.trial = fields.trial === "yes" ? "yes" : "no";
      trialBtn.dataset.receipt = fields.receipt || "";
      return fields;
    };

    const lastReport = { at: 0 };
    const fillTrialReport = async () => {
      try {
        const report = parseReport(await runJob(t("job.readingPortal"), "portal.sh", ["trial-report"]));
        if (!ctx.alive()) return;
        const measured = report.trial_raw || report.trial_nat || report.trial_redirect || report.trial_dns || report.trial_https;
        if (!measured && !report.trial_evidence) {
          trialCounters.textContent = t("portal.trialNoEvidence");
          trialMacs.textContent = "";
          return;
        }
        trialCounters.textContent = t("portal.trialCounters", {
          raw: report.trial_raw || "-",
          nat: report.trial_nat || "-",
          redirect: report.trial_redirect || "-",
          dns: report.trial_dns || "-",
          https: report.trial_https || "-"
        });
        trialMacs.textContent = t("portal.trialMacs", { receipt: report.receipt_mac || "-", trial: report.trial_mac || "-" })
          + (report.trial_method && report.trial_method !== "none" ? " · " + report.trial_method : "")
          + (report.trial_reply ? " · " + t("portal.trialReply", { reply: report.trial_reply, registered: report.trial_device_registered || "-" }) : "");
      } catch (error) {
        if (!ctx.alive()) return;
        trialCounters.textContent = t("portal.trialReadFailed", { detail: error.message });
        trialMacs.textContent = "";
      }
      lastReport.at = Date.now();
    };

    const renderRegistered = data => {
      clear(registeredBox);
      const rows = parseRows(data.list || "").filter(row => row.length >= 5);
      if (!rows.length) {
        registeredBox.appendChild(empty(data.ok ? t("portal.empty") : (data.detail || t("common.unknown"))));
        return;
      }
      rows.forEach(row => {
        const [mac, label, first, last, state] = row;
        const del = button(t("portal.delete"), { kind: "danger sm" });
        del.setAttribute("aria-label", t("portal.deleteAria", { mac }));
        del.addEventListener("click", async () => {
          try {
            await withBusy(del, async () => {
              await runJob(t("job.deletingDevice"), "portal.sh", ["delete", assertMAC(mac)]);
              notice(t("portal.deleted", { mac }), "ok");
              await ctx.refresh();
            });
          } catch (error) { noticeError(error); }
        });
        registeredBox.appendChild(h("div", { class: "item" + (state === "revoked" ? " offline" : "") },
          h("div", { class: "item-top" },
            h("span", { class: "item-title", text: orUnknown(mac) }),
            h("span", { class: "item-sub", text: label ? label : t("portal.col.label") })
          ),
          h("div", { class: "tags" },
            tag(portalWord(state), state === "active" ? "good" : "warn"),
            tag(t("portal.col.first") + " " + ageText(Number(first) * 1000)),
            tag(t("portal.col.last") + " " + ageText(Number(last) * 1000))
          ),
          h("div", { class: "item-actions" }, del)
        ));
      });
    };

    const renderPending = data => {
      clear(pendingBox);
      const rows = parseRows(data.pending || "");
      if (!rows.length) {
        pendingBox.appendChild(empty(data.ok ? t("portal.pendingEmpty") : (data.detail || t("common.unknown"))));
        return;
      }
      rows.forEach(row => {
        pendingBox.appendChild(h("div", { class: "item" },
          h("div", { class: "item-top" },
            h("span", { class: "item-title", text: orUnknown(row[0]) }),
            h("span", { class: "item-sub", text: orUnknown(row[1]) })
          ),
          h("div", { class: "tags" }, tag(portalWord(row[2])))
        ));
      });
    };

    toggleBtn.addEventListener("click", () => act(toggleBtn, async () => {
      const wanted = toggleBtn.dataset.next === "1" ? "1" : "0";
      await api.setSetting("portal", wanted);
      notice(t(wanted === "1" ? "portal.switchedOn" : "portal.switchedOff"), "ok");
      await ctx.refresh();
    }));

    trialBtn.addEventListener("click", () => act(trialBtn, async () => {
      const running = trialBtn.dataset.trial === "yes";
      const args = running ? ["trial-stop"] : ["trial", assertMAC(trialBtn.dataset.receipt), method.value];
      await runJob(t(running ? "portal.previewStop" : "portal.previewStart"), "portal.sh", args);
      await ctx.refresh();
      if (!running) fillTrialReport();
    }));

    diagBtn.addEventListener("click", () => act(diagBtn, async () => {
      const result = await api.portalDiagnose();
      if (!ctx.alive()) return;
      diagOut.hidden = false;
      const text = String(result.stdout || "").trim();
      diagOut.textContent = text || (result.ok ? t("read.empty") : t("common.notAvailable", { detail: orUnknown(result.stderr || result.code) }));
    }));

    const paint = data => {
      paintStatus(data);
      renderRegistered(data);
      renderPending(data);
      stateAge.textContent = data.at ? t("common.updated", { time: "" }) : "";
    };

    const cached = readCache(CACHE);
    if (cached && cached.data) {
      paintStatus(cached.data);
      renderRegistered(cached.data);
      renderPending(cached.data);
    }

    ctx.refresh = async () => {
      let data;
      try {
        data = await api.portal();
      } catch (error) {
        if (!ctx.alive()) return;
        noticeError(error);
        return;
      }
      if (!ctx.alive()) return;
      const fields = paintStatus(data);
      renderRegistered(data);
      renderPending(data);
      const stamp = staleNote(Date.now());
      stateAge.textContent = stamp ? stamp.textContent : "";
      writeCache(CACHE, { ok: data.ok, detail: data.detail, status: data.status, list: data.list, pending: data.pending, at: Date.now() });
      if (fields.state === "preview" && Date.now() - lastReport.at > 30000) fillTrialReport();
    };
    ctx.refresh();
  }
};
