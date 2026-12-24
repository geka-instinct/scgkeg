/* SCGKEG — Traffic page
 * Daily chart, recent daily rows, and per-device daily history.
 */
import api from "../api.js";
import { t } from "../i18n.js";
import { h, clear } from "../core/dom.js";
import { card, cardHead, pageHead, button, withBusy, empty, staleNote } from "../core/widgets.js";
import { readCache, writeCache } from "../core/store.js";
import { runJob } from "../core/jobs.js";
import { bindResponsive, parseDaily } from "../charts.js";
import { bytesCell, parseRows, orUnknown } from "../core/format.js";
import { notice, noticeError } from "../ui.js";

const CACHE = "traffic";

export default {
  id: "traffic",
  titleKey: "page.traffic",
  icon: "chart",
  primary: true,

  open(ctx) {
    const sampleBtn = button(t("traffic.takeSample"), { kind: "primary", iconName: "download" });
    const canvas = h("canvas", { "aria-label": t("traffic.chartAria"), role: "img" });
    const chartAge = h("div", { class: "age" });
    const dailyBody = h("tbody");
    const dailyTable = h("table", null,
      h("thead", null, h("tr", null,
        h("th", { text: t("traffic.col.day") }),
        h("th", { text: t("traffic.col.interface") }),
        h("th", { text: t("traffic.col.rx") }),
        h("th", { text: t("traffic.col.tx") })
      )),
      dailyBody
    );
    const deviceBody = h("tbody");
    const deviceTable = h("table", null,
      h("thead", null, h("tr", null,
        h("th", { text: t("traffic.col.day") }),
        h("th", { text: t("traffic.col.device") }),
        h("th", { text: t("traffic.col.down") }),
        h("th", { text: t("traffic.col.up") }),
        h("th", { text: t("traffic.col.dropped") })
      )),
      deviceBody
    );
    const deviceAge = h("div", { class: "age" });

    ctx.root.append(
      pageHead("page.traffic", "page.traffic.sub", [sampleBtn]),
      card({ head: cardHead("traffic.title") },
        h("div", { class: "chart-wrap" }, canvas),
        h("div", { class: "legend" },
          h("span", null, h("i", { class: "rx" }), t("charts.rx")),
          h("span", null, h("i", { class: "tx" }), t("charts.tx"))
        ),
        chartAge
      ),
      card({ head: cardHead("traffic.recentDays") }, h("div", { class: "scroll" }, dailyTable)),
      card({ head: cardHead("traffic.perDevice") }, h("div", { class: "scroll" }, deviceTable), deviceAge),
      h("p", { class: "hint", text: t("traffic.hint") })
    );

    let lastRows = [];
    const draw = bindResponsive(canvas, async () => {
      const history = await api.analyticsHistory("daily");
      if (!ctx.alive()) return [];
      const rows = parseDaily(history.stdout || "");
      lastRows = rows.slice(-14).reverse();
      return rows;
    });

    const fillRowTable = (body, rows, emptyText, columns, mapRow) => {
      clear(body);
      if (!rows.length) {
        body.appendChild(h("tr", null, h("td", { colSpan: columns, text: emptyText })));
        return;
      }
      rows.forEach(row => {
        const cells = mapRow(row);
        body.appendChild(h("tr", null, cells.map(cell => h("td", { text: orUnknown(cell) }))));
      });
    };

    const paintTables = data => {
      const daily = parseRows(data.daily || "").slice(-30).reverse();
      fillRowTable(dailyBody, daily, t("traffic.empty"), 4, row => [row[0], row[1], bytesCell(row[2]), bytesCell(row[3])]);
      const devices = parseRows(data.devices || "").slice(-30).reverse();
      fillRowTable(deviceBody, devices, t("traffic.empty"), 5, row => [row[0], row[1], bytesCell(row[2]), bytesCell(row[3]), row[4]]);
      chartAge.textContent = data.at ? staleNote(data.at)?.textContent || "" : "";
      deviceAge.textContent = data.at ? staleNote(data.at)?.textContent || "" : "";
    };

    sampleBtn.addEventListener("click", async () => {
      try {
        await withBusy(sampleBtn, async () => {
          await runJob(t("job.takingSample"), "analytics.sh", ["sample"]);
          notice(t("notice.sampleRecorded"), "ok");
          await ctx.refresh();
        });
      } catch (error) { noticeError(error); }
    });

    const cached = readCache(CACHE);
    if (cached && cached.data) {
      paintTables(cached.data);
    }

    ctx.refresh = async () => {
      try {
        const [history, devices] = await Promise.all([
          api.analyticsHistory("daily"),
          api.analyticsDevices()
        ]);
        if (!ctx.alive()) return;
        const data = {
          at: Date.now(),
          daily: String(history.stdout || ""),
          devices: String(devices.stdout || "")
        };
        paintTables(data);
        writeCache(CACHE, data);
        await draw();
      } catch (error) {
        if (!ctx.alive()) return;
        noticeError(error);
      }
    };
    ctx.refresh();
  }
};
