/* SCGKEG — Quotas page
 * Configured allowances (quotas.sh list) and the raw usage line for the first
 * page of them, the rest one button away.
 */
import api from "../api.js";
import { t, enumLabel } from "../i18n.js";
import { h, clear } from "../core/dom.js";
import { card, cardHead, pageHead, button, empty, staleNote } from "../core/widgets.js";
import { readCache, writeCache } from "../core/store.js";
import { bytesCell, parseRows, orUnknown, usageSubsetNote } from "../core/format.js";
import { noticeError } from "../ui.js";

const CACHE = "quotas";
const USAGE_PAGE = 10;

export default {
  id: "quotas",
  titleKey: "page.quotas",
  icon: "quota",

  open(ctx) {
    let usageLimit = USAGE_PAGE;
    let lastUsage = { at: 0, sig: "" };
    let usageText = "";

    const tableBody = h("tbody");
    const table = h("table", null,
      h("thead", null, h("tr", null,
        h("th", { text: t("quotas.col.device") }),
        h("th", { text: t("quotas.col.period") }),
        h("th", { text: t("quotas.col.down") }),
        h("th", { text: t("quotas.col.up") }),
        h("th", { text: t("quotas.col.action") }),
        h("th", { text: t("quotas.col.throttle") }),
        h("th", { text: t("quotas.col.cycle") })
      )),
      tableBody
    );
    const listAge = h("div", { class: "age" });
    const usageOut = h("pre", { class: "pre" });
    const usageNote = h("p", { class: "hint" });
    const usageMore = button(t("quotas.showAll", { total: 0 }), { kind: "ghost sm" });
    usageMore.hidden = true;
    const quotaCount = h("div", { class: "age" });

    ctx.root.append(
      pageHead("page.quotas", "page.quotas.sub"),
      card({ head: cardHead("quotas.title") }, h("div", { class: "scroll" }, table), listAge),
      card({ head: cardHead("raw.quotaUsage") }, usageOut, usageNote, h("div", { class: "row" }, usageMore)),
      h("p", { class: "hint", text: t("quotas.hint") })
    );

    const renderRows = (rows, ok, detail) => {
      clear(tableBody);
      if (!rows.length) {
        tableBody.appendChild(h("tr", null, h("td", { colSpan: 7, text: ok ? t("quotas.empty") : (detail || t("common.unknown")) })));
        return;
      }
      rows.forEach(row => {
        tableBody.appendChild(h("tr", null,
          h("td", { text: orUnknown(row[0]) }),
          h("td", { text: enumLabel("quotas.period", row[1]) }),
          h("td", { text: bytesCell(row[2]) }),
          h("td", { text: bytesCell(row[3]) }),
          h("td", { text: enumLabel("quotas.action", row[4]) }),
          h("td", { text: orUnknown(row[5]) }),
          h("td", { text: orUnknown(row[6]) })
        ));
      });
    };

    const paintUsage = total => {
      usageOut.textContent = usageText || t("quotas.noUsageRows");
      const note = usageSubsetNote(Math.min(usageLimit, total), total);
      usageNote.textContent = note || t("quotas.usageAll");
      usageMore.hidden = !note;
      usageMore.textContent = note ? t("quotas.showAll", { total }) : "";
      quotaCount.textContent = usageText ? staleNote(lastUsage.at)?.textContent || "" : "";
    };

    usageMore.addEventListener("click", () => {
      usageLimit = Number.POSITIVE_INFINITY;
      ctx.refresh();
    });

    const loadUsage = async rows => {
      const lines = [];
      const page = rows.slice(0, usageLimit);
      for (const row of page) {
        try {
          const usage = await api.quotaUsageRaw(row[0]);
          const text = String(usage.stdout || "").trim();
          if (text) lines.push(text);
          else if (!usage.ok) lines.push(t("quotas.noUsageRow", { mac: row[0], code: usage.code }));
        } catch (error) {
          lines.push(row[0] + ": " + error.message);
        }
      }
      usageText = lines.join("\n");
      lastUsage.at = Date.now();
    };

    const cached = readCache(CACHE);
    if (cached && cached.data) {
      renderRows(parseRows(cached.data.rows), true, "");
      usageText = cached.data.usage || "";
      paintUsage(parseRows(cached.data.rows).length);
      listAge.textContent = staleNote(cached.at)?.textContent || "";
    }

    ctx.refresh = async () => {
      try {
        const list = await api.quotaList();
        if (!ctx.alive()) return;
        const rows = parseRows(list.stdout || "");
        renderRows(rows, list.ok, orUnknown(list.stderr || list.code));
        listAge.textContent = list.ok ? staleNote(Date.now())?.textContent || "" : "";
        const sig = rows.map(row => row[0]).join(",") + "|" + usageLimit;
        if (sig !== lastUsage.sig || Date.now() - lastUsage.at > 60000) {
          await loadUsage(rows);
          if (!ctx.alive()) return;
          lastUsage.sig = sig;
        }
        paintUsage(rows.length);
        writeCache(CACHE, { rows: rows.map(row => row.join("|")).join("\n"), usage: usageText });
      } catch (error) {
        if (!ctx.alive()) return;
        noticeError(error);
        renderRows([], false, error.message);
      }
    };
    ctx.refresh();
  }
};
