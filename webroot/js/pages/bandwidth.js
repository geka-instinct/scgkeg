/* SCGKEG — Bandwidth page
 * The global download and upload ceilings. Paints the last saved policy from
 * the cache, then refreshes; every write runs as a detached job.
 */
import { assertRate, assertDuration } from "../api.js";
import api from "../api.js";
import { t } from "../i18n.js";
import { h, replace } from "../core/dom.js";
import { card, cardHead, pageHead, field, input, button, withBusy, fillKv } from "../core/widgets.js";
import { readCache, writeCache } from "../core/store.js";
import { runJob } from "../core/jobs.js";
import { statusField } from "../core/format.js";
import { notice, noticeError } from "../ui.js";

const CACHE = "bandwidth";
const PRESETS = ["256", "512", "1024", "2M"];

function presetRow(target) {
  const row = h("div", { class: "presets" });
  for (const value of PRESETS) {
    row.appendChild(h("button", { class: "preset", type: "button", onClick: () => { target.value = value; } }, value));
  }
  return row;
}

export default {
  id: "bandwidth",
  titleKey: "page.bandwidth",
  icon: "gauge",

  open(ctx) {
    const rate = input({ inputMode: "numeric", placeholder: t("dash.ratePlaceholder") });
    const duration = input({ placeholder: t("dash.durationPlaceholder") });
    const upRate = input({ inputMode: "numeric", placeholder: t("dash.ratePlaceholder") });
    const downKv = h("div", { class: "kv" });
    const upKv = h("div", { class: "kv" });

    const applyDown = button(t("common.apply"), { kind: "primary", iconName: "check" });
    const clearDown = button(t("common.clear"), { kind: "ghost" });
    const cancelGlobal = button(t("dash.cancelTimer"), { kind: "ghost" });
    const applyUp = button(t("dash.applyUpload"), { kind: "primary" });
    const clearUp = button(t("dash.clearUpload"), { kind: "ghost" });

    ctx.root.append(
      pageHead("page.bandwidth", "page.bandwidth.sub"),
      card({ head: cardHead("bandwidth.downloadTitle") },
        downKv,
        h("div", { class: "form-grid" },
          field(t("dash.rate"), rate),
          field(t("dash.for"), duration)
        ),
        presetRow(rate),
        h("div", { class: "row" }, applyDown, clearDown, cancelGlobal),
        h("p", { class: "hint", text: t("dash.verifyHint") })
      ),
      card({ head: cardHead("bandwidth.uploadTitle") },
        upKv,
        field(t("dash.rate"), upRate),
        presetRow(upRate),
        h("div", { class: "row" }, applyUp, clearUp),
        h("p", { class: "hint", text: t("dash.uploadHint") })
      )
    );

    const act = async (btn, fn) => {
      try { await withBusy(btn, fn); } catch (error) { noticeError(error); }
    };

    applyDown.addEventListener("click", () => act(applyDown, async () => {
      const value = assertRate(rate.value);
      const forText = duration.value.trim();
      if (forText) {
        notice(await runJob(t("job.applyingTimedGlobal"), "timers.sh", ["global", value, assertDuration(forText)]), "ok");
      } else {
        notice(await runJob(t("job.applyingGlobal"), "qos_engine.sh", ["apply-global", value]), "ok");
      }
      await ctx.refresh();
    }));
    clearDown.addEventListener("click", () => act(clearDown, async () => {
      await runJob(t("job.clearingGlobal"), "qos_engine.sh", ["clear-global"]);
      notice(t("notice.globalCleared"), "ok");
      await ctx.refresh();
    }));
    cancelGlobal.addEventListener("click", () => act(cancelGlobal, async () => {
      notice(await runJob(t("job.cancellingGlobalTimer"), "timers.sh", ["cancel", "global"]), "ok");
      await ctx.refresh();
    }));
    applyUp.addEventListener("click", () => act(applyUp, async () => {
      const value = assertRate(upRate.value);
      notice(await runJob(t("job.applyingUpload"), "qos_engine.sh", ["apply-global-up", value]), "ok");
      await ctx.refresh();
    }));
    clearUp.addEventListener("click", () => act(clearUp, async () => {
      await runJob(t("job.clearingUpload"), "qos_engine.sh", ["clear-global-up"]);
      notice(t("notice.uploadCleared"), "ok");
      await ctx.refresh();
    }));

    const paint = data => {
      const qos = String(data.qos || "");
      fillKv(downKv, [
        [t("dash.globalLimit"), statusField(qos, "Saved policy") || t("common.dash"), "num"],
        [t("dash.mode"), statusField(qos, "Mode") || t("common.dash")]
      ]);
      fillKv(upKv, [
        [t("dash.uploadLimit"), statusField(qos, "Upload limit") || t("common.dash"), "num"],
        [t("dash.mode"), statusField(qos, "Mode") || t("common.dash")]
      ]);
    };

    const cached = readCache(CACHE);
    if (cached && cached.data) paint(cached.data);

    ctx.refresh = async () => {
      try {
        const qos = await api.qosStatus();
        if (!ctx.alive()) return;
        const data = { qos: String(qos || "") };
        paint(data);
        writeCache(CACHE, data);
      } catch (error) {
        if (!ctx.alive()) return;
        noticeError(error);
      }
    };
    ctx.refresh();
  }
};
