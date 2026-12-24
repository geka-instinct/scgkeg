/* SCGKEG — Timers page
 * Every pending timer with a live countdown and its cancel button.
 */
import api from "../api.js";
import { t } from "../i18n.js";
import { h, clear } from "../core/dom.js";
import { card, cardHead, pageHead, button, withBusy, empty, tag, fillKv, staleNote } from "../core/widgets.js";
import { readCache, writeCache } from "../core/store.js";
import { runJob } from "../core/jobs.js";
import { registerCountdown, resetCountdowns } from "../core/countdown.js";
import { parseRows, formatRemaining, orUnknown } from "../core/format.js";
import { notice, noticeError } from "../ui.js";

const CACHE = "timers";

export default {
  id: "timers",
  titleKey: "page.timers",
  icon: "timer",

  open(ctx) {
    const list = h("div", { class: "stack" });
    const age = h("div", { class: "age" });

    ctx.root.append(
      pageHead("page.timers", "page.timers.sub"),
      list,
      age
    );

    const render = rows => {
      resetCountdowns("timers");
      clear(list);
      if (!rows.length) {
        list.appendChild(card({}, empty(t("timers.empty"))));
        return;
      }
      rows.forEach(row => {
        const [scope, key, secsText, action, previous] = row;
        const left = Number(secsText);
        const counter = h("span", { class: "item-sub mono" });
        const cancelBtn = button(t("dash.cancelTimer"), { kind: "danger sm" });
        cancelBtn.addEventListener("click", async () => {
          try {
            await withBusy(cancelBtn, async () => {
              notice(await runJob(t("job.cancellingTimer"), "timers.sh", ["cancel", key]), "ok");
              await ctx.refresh();
            });
          } catch (error) { noticeError(error); }
        });
        const kvBox = h("div", { class: "kv" });
        fillKv(kvBox, [
          [t("timers.scope"), scope === "global" ? t("timers.scopeGlobal") : t("timers.scopeDevice")],
          [t("timers.key"), key],
          [t("timers.action"), action || t("common.dash")],
          [t("timers.previous"), previous || t("common.dash")]
        ]);
        const item = card({},
          h("div", { class: "item-top" },
            h("span", { class: "item-title mono", text: key }),
            tag(scope === "global" ? t("timers.scopeGlobal") : t("timers.scopeDevice"), "accent")
          ),
          counter,
          kvBox,
          h("div", { class: "row" }, cancelBtn)
        );
        if (left > 0) {
          counter.textContent = t("time.endsIn", { time: formatRemaining(left) });
          registerCountdown(counter, {
            expiry: Date.now() + left * 1000,
            scope: "timers",
            onZero: () => { ctx.refresh(); setTimeout(() => { if (ctx.alive()) ctx.refresh(); }, 15000); }
          });
        } else {
          counter.textContent = t("time.restoring");
        }
        list.appendChild(item);
      });
    };

    const paint = data => {
      render(parseRows(data.rows || ""));
      age.textContent = data.at ? staleNote(data.at)?.textContent || "" : "";
    };

    const cached = readCache(CACHE);
    if (cached && cached.data) paint(cached.data);

    ctx.refresh = async () => {
      try {
        const rows = await api.timers();
        if (!ctx.alive()) return;
        const data = { at: Date.now(), rows: rows.map(row => row.slice(0, 5).join("|")).join("\n") };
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
