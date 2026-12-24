/* SCGKEG — Overview page
 * The service at a glance: health, global limits, connected devices, kernel
 * state, offload verdict. Paints from the last cached reading instantly, then
 * refreshes in the background.
 */
import api from "../api.js";
import { t } from "../i18n.js";
import { h, replace, icon as iconNode } from "../core/dom.js";
import { card, cardHead, chip, kv, stat, button, pageHead, hintHtml } from "../core/widgets.js";
import { readCache, writeCache } from "../core/store.js";
import { resetCountdowns, registerCountdown } from "../core/countdown.js";
import { statusField, formatRemaining, ageText, serviceHealthState, HEALTH_LABEL, capWarnings, parseKernelState, kernelLabel, normalizeDevice } from "../core/format.js";
import { notice, noticeError } from "../ui.js";

const CACHE = "overview";

export default {
  id: "overview",
  titleKey: "page.overview",
  icon: "grid",
  primary: true,

  open(ctx) {
    const refs = {};
    ctx.root.append(
      pageHead("page.overview", "page.overview.sub"),
      h("div", { class: "card hero" },
        h("div", null,
          h("div", { class: "hero-label", text: t("dash.service") }),
          h("div", { class: "hero-value", text: "…" }),
          h("div", { class: "hero-sub", text: "…" })
        ),
        h("span", { class: "hero-badge", text: "…" })
      ),
      h("div", { class: "stat-grid" },
        h("div", { class: "stat" }, h("div", { class: "stat-label", text: t("dash.globalLimit") }), h("div", { class: "stat-value num" }, "—")),
        h("div", { class: "stat" }, h("div", { class: "stat-label", text: t("dash.uploadLimit") }), h("div", { class: "stat-value num" }, "—")),
        h("div", { class: "stat" }, h("div", { class: "stat-label", text: t("dash.devices") }), h("div", { class: "stat-value num" }, "—")),
        h("div", { class: "stat" }, h("div", { class: "stat-label", text: t("dash.rootQdisc") }), h("div", { class: "stat-value small" }, "—"))
      ),
      h("div", { class: "card" },
        cardHead("dash.kernelTitle"),
        h("div", { class: "kv" }),
        h("div", { class: "age hint", text: t("age.notReadYet") }),
        hintHtml("dash.kernelHint")
      ),
      h("div", { class: "card" },
        cardHead("dash.offloadTitle"),
        h("div", { class: "kv" }),
        h("div", { class: "age hint", text: t("age.notReadYet") }),
        h("p", { class: "hint", text: t("dash.offloadHint") })
      ),
      h("div", { class: "card" },
        cardHead("dash.quickTitle"),
        h("div", { class: "quick-grid" },
          quickLink("#/bandwidth", "gauge", "page.bandwidth", "dash.quickBandwidth"),
          quickLink("#/portal", "shield", "page.portal", "dash.quickPortal"),
          quickLink("#/quotas", "quota", "page.quotas", "dash.quickQuotas"),
          quickLink("#/timers", "timer", "page.timers", "dash.quickTimers")
        )
      )
    );
    const hero = ctx.root.querySelector(".hero");
    refs.heroValue = hero.querySelector(".hero-value");
    refs.heroSub = hero.querySelector(".hero-sub");
    refs.heroBadge = hero.querySelector(".hero-badge");
    refs.stats = Array.from(ctx.root.querySelectorAll(".stat .stat-value"));
    refs.kernelKv = ctx.root.querySelectorAll(".card .kv")[0];
    refs.kernelAge = refs.kernelKv.nextElementSibling;
    refs.offloadKv = ctx.root.querySelectorAll(".card .kv")[1];
    refs.offloadAge = refs.offloadKv.nextElementSibling;
    ctx.refs = refs;

    const paint = data => paintOverview(ctx, refs, data);
    const cached = readCache(CACHE);
    if (cached && cached.data) paint(cached.data);

    ctx.refresh = async () => {
      resetCountdowns("overview");
      try {
        const caps = await api.capabilities().catch(() => cached?.data?.caps || {});
        const [iface, qos, devices, timers] = await Promise.all([api.interfaceName(), api.qosStatus(), api.devices(), api.timers().catch(() => [])]);
        if (!ctx.alive()) return;
        const data = {
          at: Date.now(),
          caps,
          iface: iface || "",
          qos: String(qos || ""),
          devices: devices.map(row => row.join("|")).join("\n"),
          timers: timers.map(row => row.slice(0, 5).join("|")).join("\n")
        };
        const bridge = readCache("bridge");
        paint(data);
        writeCache(CACHE, data);
        if (bridge && bridge.data) refs.heroSub.textContent = bridgeText(bridge.data, iface);
        readKernelAndOffload(ctx, refs, data);
      } catch (error) {
        if (!ctx.alive()) return;
        noticeError(error);
        refs.heroBadge.className = "hero-badge bad";
        refs.heroBadge.textContent = t("service.unavailable");
      }
    };
    ctx.refresh();
  }
};

function quickLink(href, iconName, titleKey, subKey) {
  const a = h("a", { class: "quick", href });
  a.append(iconNode(iconName), h("span", null, h("span", { text: t(titleKey) }), h("span", { class: "quick-meta", text: t(subKey) })));
  return a;
}


function bridgeText(info, iface) {
  const line = info.ok ? t("common.bridgeLine", { manager: info.manager, callForm: info.callForm, returnShape: info.returnShape }) : (info.detail || t("common.unknown"));
  const hotspot = iface ? t("dash.hotspotInterface") + ": " + iface : t("common.noHotspot");
  return `${hotspot} · ${line}`;
}

function paintOverview(ctx, refs, data) {
  resetCountdowns("overview");
  const qos = data.qos || "";
  const caps = data.caps || {};
  const health = serviceHealthState(data.iface, caps, qos);
  const healthKey = HEALTH_LABEL[health] || HEALTH_LABEL.needsAttention;
  refs.heroBadge.className = `hero-badge ${health === "active" ? "good" : "bad"}`;
  refs.heroBadge.textContent = t(healthKey);
  refs.heroValue.textContent = data.iface ? data.iface : t("common.noHotspot");
  const mode = statusField(qos, "Mode");
  const supervisor = statusField(qos, "Supervisor");
  refs.heroSub.textContent = [mode, supervisor].filter(Boolean).join(" · ") || t("dash.heroSub");
  const bridge = readCache("bridge");
  if (bridge && bridge.data) refs.heroSub.textContent = bridgeText(bridge.data, data.iface);

  // stats
  const limitBase = statusField(qos, "Saved policy") || t("common.dash");
  const [sLimit, sUp, sDevices, sQdisc] = refs.stats;
  sLimit.textContent = limitBase;
  const timers = String(data.timers || "").trim().split(/\r?\n/).filter(Boolean).map(line => line.split("|"));
  const globalTimer = timers.find(row => row[0] === "global");
  if (globalTimer) {
    const left = Number(globalTimer[2]);
    if (left > 0) {
      registerCountdown(sLimit, {
        base: limitBase,
        expiry: Date.now() + left * 1000,
        scope: "overview",
        onZero: () => { ctx.refresh(); setTimeout(() => ctx.alive() && ctx.refresh(), 15000); }
      });
      sLimit.textContent = t("time.withEndsIn", { base: limitBase, time: formatRemaining(left) });
    } else {
      sLimit.textContent = t("time.withRestoring", { base: limitBase });
    }
  }
  sUp.textContent = statusField(qos, "Upload limit") || t("common.dash");
  const rows = String(data.devices || "").trim().split(/\r?\n/).filter(Boolean).map(line => line.split("|"));
  const records = rows.slice(1).map(normalizeDevice);
  const live = records.filter(r => r.state !== "offline").length;
  const offline = records.length - live;
  sDevices.textContent = offline > 0 ? t("dash.devicesOffline", { live, offline }) : String(live);
  const rootQdisc = statusField(qos, "Root qdisc");
  const owned = statusField(qos, "Owned");
  sQdisc.textContent = rootQdisc ? `${rootQdisc}${owned === "yes" ? " " + t("common.owned") : ""}` : t("common.dash");

  // warnings in the notice banner
  const warn = capWarnings(caps);
  const lastError = statusField(qos, "Last error");
  if (lastError) warn.push(lastError);
  if (warn.length) notice(warn.join(" "), "error");
}

async function readKernelAndOffload(ctx, refs, data) {
  try {
    if (data.iface) {
      const result = await api.kernelState(data.iface);
      if (!ctx.alive()) return;
      const parsed = parseKernelState(result.stdout);
      replace(refs.kernelKv,
        h("span", { class: "kv-k", text: t("dash.upload") }), h("span", { class: "kv-v", text: kernelLabel(parsed.upload) }),
        h("span", { class: "kv-k", text: t("dash.download") }), h("span", { class: "kv-v", text: kernelLabel(parsed.download) }),
        h("span", { class: "kv-k", text: t("dash.verdict") }), h("span", { class: `kv-v ${parsed.verdict === "kept" ? "good" : parsed.verdict === "broken" ? "bad" : ""}`.trim(), text: kernelLabel(parsed.verdict, "verdict") })
      );
      refs.kernelAge.textContent = ageText(Date.now());
    } else {
      replace(refs.kernelKv,
        h("span", { class: "kv-k", text: t("dash.verdict") }), h("span", { class: "kv-v", text: t("kernel.noHotspot") })
      );
      refs.kernelAge.textContent = ageText(0);
    }
  } catch (error) {
    if (!ctx.alive()) return;
    replace(refs.kernelKv, h("span", { class: "kv-k", text: t("dash.verdict") }), h("span", { class: "kv-v bad", text: error.message || t("common.unknown") }));
    refs.kernelAge.textContent = ageText(0);
  }
  try {
    const [restart, connectivity] = await Promise.all([api.offloadRestartNeeded(), api.connectivity()]);
    if (!ctx.alive()) return;
    const restartText = restart.code === 0 ? t("common.yes") : restart.code === 1 ? t("common.no") : t("common.unknown");
    const verdict = String(connectivity.stdout || "").trim();
    const connText = verdict ? verdict.replace(/\|/g, " · ") : (connectivity.ok ? t("common.unknown") : t("common.notTested"));
    replace(refs.offloadKv,
      h("span", { class: "kv-k", text: t("dash.restartNeeded") }), h("span", { class: `kv-v ${restart.code === 0 ? "bad" : restart.code === 1 ? "good" : ""}`.trim(), text: restartText }),
      h("span", { class: "kv-k", text: t("dash.connectivity") }), h("span", { class: "kv-v", text: connText })
    );
    refs.offloadAge.textContent = ageText(Date.now());
  } catch (error) {
    if (!ctx.alive()) return;
    replace(refs.offloadKv, h("span", { class: "kv-k", text: t("dash.connectivity") }), h("span", { class: "kv-v", text: error.message || t("common.unknown") }));
    refs.offloadAge.textContent = ageText(0);
  }
}
