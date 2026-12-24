/* SCGKEG — Settings page
 * Module settings: service behaviour (interval, automatic rollback, portal
 * retention), policy safeguards (foreign qdisc, offload, strict dual stack),
 * a state backup, and the settings file as the module stores it.
 */
import api from "../api.js";
import { t } from "../i18n.js";
import { h } from "../core/dom.js";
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
    const portalDays = input({ type: "number", min: "1", max: "3650", inputMode: "numeric" });
    const savePortalDays = button(t("common.save"));

    const checkRow = (labelKey, hintKey) => {
      const box = h("input", { type: "checkbox" });
      const save = button(t("common.save"));
      const row = h("div", { class: "stack tight" },
        h("label", { class: "check" }, box, h("span", { text: t(labelKey) })),
        h("p", { class: "hint", text: t(hintKey) }),
        h("div", { class: "row" }, save)
      );
      return { box, save, row };
    };

    const rollback = checkRow("settings.rollbackLabel", "settings.rollbackHint");
    const offload = checkRow("settings.offloadLabel", "settings.offloadHint");
    const strict = checkRow("settings.strictLabel", "settings.strictHint");
    const foreign = checkRow("settings.foreignLabel", "settings.foreignHint");

    const backupBtn = button(t("settings.backup"));
    const backupOut = h("pre", { class: "pre", hidden: true });
    const rawOut = h("pre", { class: "pre" });
    const rawRefresh = button(t("raw.refresh"), { kind: "ghost sm" });
    const rawAge = h("div", { class: "age" });

    ctx.root.append(
      pageHead("page.settings", "page.settings.sub"),
      card({ head: cardHead("settings.serviceTitle") },
        h("div", { class: "form-grid" },
          field(t("settings.intervalLabel"), interval, t("settings.intervalHint")),
          field(t("settings.portalDaysLabel"), portalDays, t("settings.portalDaysHint"))
        ),
        h("div", { class: "row" }, saveInterval, savePortalDays),
        rollback.row
      ),
      card({ head: cardHead("settings.policyTitle") },
        offload.row,
        strict.row,
        foreign.row
      ),
      card({ head: cardHead("settings.backupTitle") },
        h("p", { class: "hint", text: t("settings.backupHint") }),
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

    const toggleSaver = (control, key) => control.save.addEventListener("click", () => act(control.save, async () => {
      await api.setSetting(key, control.box.checked ? "1" : "0");
      notice(t("notice.settingSaved"), "ok");
    }));

    saveInterval.addEventListener("click", () => act(saveInterval, async () => {
      const value = String(interval.value || "").trim();
      if (!/^[0-9]+$/.test(value) || Number(value) < 10 || Number(value) > 3600) {
        throw new Error(t("settings.intervalError"));
      }
      await api.setSetting("interval", value);
      notice(t("notice.intervalSaved", { value }), "ok");
    }));

    savePortalDays.addEventListener("click", () => act(savePortalDays, async () => {
      const value = String(portalDays.value || "").trim();
      if (!/^[0-9]+$/.test(value) || Number(value) < 1 || Number(value) > 3650) {
        throw new Error(t("settings.portalDaysError"));
      }
      await api.setSetting("portal_registration_days", value);
      notice(t("notice.settingSaved"), "ok");
    }));

    toggleSaver(rollback, "rollback_auto");
    toggleSaver(offload, "manage_offload");
    toggleSaver(strict, "strict_dual_stack");
    toggleSaver(foreign, "allow_replace_foreign");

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
      try {
        const result = await api.settingsRaw();
        if (!ctx.alive()) return null;
        const data = { at: Date.now(), raw: String(result.stdout || "").trim() };
        paintRaw(data);
        writeCache(CACHE, data);
        return data;
      } catch (_) {
        return null;
      }
    };

    rawRefresh.addEventListener("click", () => act(rawRefresh, loadRaw));

    let lastRawAt = 0;
    const cached = readCache(CACHE);
    if (cached && cached.data) { paintRaw(cached.data); lastRawAt = cached.at || 0; }

    ctx.refresh = async () => {
      try {
        const [intervalValue, portalValue, rollbackValue, offloadValue, strictValue, foreignValue] = await Promise.all([
          api.getSetting("interval"),
          api.getSetting("portal_registration_days"),
          api.getSetting("rollback_auto"),
          api.getSetting("manage_offload"),
          api.getSetting("strict_dual_stack"),
          api.getSetting("allow_replace_foreign")
        ]);
        if (!ctx.alive()) return;
        if (intervalValue && document.activeElement !== interval) interval.value = intervalValue;
        if (portalValue && document.activeElement !== portalDays) portalDays.value = portalValue;
        rollback.box.checked = rollbackValue === "1";
        offload.box.checked = offloadValue === "1";
        strict.box.checked = strictValue === "1";
        foreign.box.checked = foreignValue === "1";
        if (!lastRawAt || Date.now() - lastRawAt > 60000) { await loadRaw(); lastRawAt = Date.now(); }
      } catch (error) {
        if (!ctx.alive()) return;
        noticeError(error);
      }
    };
    ctx.refresh();
  }
};
