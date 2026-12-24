/* SCGKEG — Settings page
 * Module settings: the service interval and the foreign-qdisc switch, a
 * state backup, and the settings file as the module stores it.
 */
import api from "../api.js";
import { t } from "../i18n.js";
import { h, clear } from "../core/dom.js";
import { card, cardHead, pageHead, button, withBusy, input, field, staleNote } from "../core/widgets.js";
import { readCache, writeCache } from "../core/store.js";
import { runJob } from "../core/jobs.js";
import { notice, noticeError } from "../ui.js";

const CACHE = "settings";

export default {
  id: "settings",
  titleKey: "page.settings",
  icon: "sliders",

  open(ctx) {
    const interval = input({ type: "number", min: "10", max: "3600", inputMode: "numeric" });
    const saveInterval = button(t("common.save"), { kind: "primary" });
    const allowForeign = h("input", { type: "checkbox" });
    const saveForeign = button(t("common.save"));
    const backupBtn = button(t("diag.backup"));
    const backupOut = h("pre", { class: "pre", hidden: true });
    const rawOut = h("pre", { class: "pre" });
    const rawRefresh = button(t("raw.refresh"), { kind: "ghost sm" });
    const rawAge = h("div", { class: "age" });

    ctx.root.append(
      pageHead("page.settings", "page.settings.sub"),
      card({ head: cardHead("diag.settingsTitle") },
        h("div", { class: "form-grid" },
          field(t("diag.intervalLabel"), interval)
        ),
        h("div", { class: "row" }, saveInterval),
        h("label", { class: "check" }, allowForeign, h("span", { text: t("diag.foreignLabel") })),
        h("p", { class: "hint", text: t("diag.foreignHint") }),
        h("div", { class: "row" }, saveForeign)
      ),
      card({ head: cardHead("diag.backup") },
        h("div", { class: "row" }, backupBtn),
        backupOut
      ),
      card({ head: cardHead("raw.title") },
        h("div", { class: "row" }, rawRefresh),
        rawOut,
        rawAge
      )
    );

    const act = async (btn, fn) => {
      try { await withBusy(btn, fn); } catch (error) { noticeError(error); }
    };

    saveInterval.addEventListener("click", () => act(saveInterval, async () => {
      const value = String(interval.value || "").trim();
      if (!/^[0-9]+$/.test(value) || Number(value) < 10 || Number(value) > 3600) {
        throw new Error(t("notice.intervalError"));
      }
      await api.setSetting("interval", value);
      notice(t("notice.intervalSaved", { value }), "ok");
    }));

    saveForeign.addEventListener("click", () => act(saveForeign, async () => {
      const value = allowForeign.checked ? "1" : "0";
      await api.setSetting("allow_replace_foreign", value);
      notice(t("notice.settingSaved"), "ok");
    }));

    backupBtn.addEventListener("click", () => act(backupBtn, async () => {
      backupOut.hidden = false;
      backupOut.textContent = t("common.working");
      try {
        backupOut.textContent = await runJob(t("job.backingUp"), "database.sh", ["backup"]);
      } catch (error) {
        backupOut.textContent = error.message || t("common.unknown");
      }
    }));

    const paintRaw = data => {
      rawOut.textContent = data.raw || t("common.dash");
      rawAge.textContent = data.at ? staleNote(data.at)?.textContent || "" : "";
    };

    const loadRaw = async () => {
      const result = await api.settingsRaw();
      if (!ctx.alive()) return null;
      const data = { at: Date.now(), raw: String(result.stdout || "").trim() };
      paintRaw(data);
      writeCache(CACHE, data);
      return data;
    };

    rawRefresh.addEventListener("click", () => act(rawRefresh, loadRaw));

    let lastRawAt = 0;
    const cached = readCache(CACHE);
    if (cached && cached.data) { paintRaw(cached.data); lastRawAt = cached.at || 0; }

    ctx.refresh = async () => {
      try {
        const [intervalValue, foreign] = await Promise.all([api.getSetting("interval"), api.getSetting("allow_replace_foreign")]);
        if (!ctx.alive()) return;
        if (intervalValue && document.activeElement !== interval) interval.value = intervalValue;
        allowForeign.checked = foreign === "1";
        if (!lastRawAt || Date.now() - lastRawAt > 60000) { await loadRaw(); lastRawAt = Date.now(); }
      } catch (error) {
        if (!ctx.alive()) return;
        noticeError(error);
      }
    };
    ctx.refresh();
  }
};

