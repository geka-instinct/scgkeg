/* SCGKEG — Device detail page
 * One device by MAC: identity, its limit controls, live timer, kernel state,
 * quota enforcement, quota form and its recent traffic.
 */
import api, { assertRate, assertDuration } from "../api.js";
import { t, enumLabel } from "../i18n.js";
import { h, replace, clear } from "../core/dom.js";
import { card, cardHead, pageHead, button, withBusy, input, select, field, empty, fillKv } from "../core/widgets.js";
import { readCache } from "../core/store.js";
import { runJob } from "../core/jobs.js";
import { normalizeDevice, devicePolicyText, deviceQuotaText, deviceTimerText, relativeTime, kernelLabel, parseKernelState, formatRemaining, bytesCell, ageText, orUnknown } from "../core/format.js";
import { notice, noticeError } from "../ui.js";

function trafficTable() {
  const tbody = h("tbody");
  const table = h("table", null,
    h("thead", null, h("tr", null,
      h("th", { text: t("traffic.col.day") }),
      h("th", { text: t("traffic.col.down") }),
      h("th", { text: t("traffic.col.up") }),
      h("th", { text: t("traffic.col.dropped") })
    )),
    tbody
  );
  return { table, tbody };
}

export default {
  id: "device",
  titleKey: "page.device",
  nav: "devices",

  open(ctx) {
    const mac = String(ctx.params[0] || "").trim();
    const root = h("div", { class: "stack" });
    ctx.root.append(
      h("a", { class: "btn ghost sm", href: "#/devices" }, h("span", { text: t("device.back") })),
      root
    );

    let current = null;
    let refs = null;

    const showMissing = () => {
      current = null;
      refs = null;
      clear(root);
      root.appendChild(card({ head: cardHead("device.title") }, empty(t("device.notFound"))));
    };

    const build = record => {
      current = record;
      clear(root);
      const live = {};

      const rateInput = input({ inputMode: "numeric", placeholder: t("devices.ratePlaceholder") });
      const durInput = input({ placeholder: t("devices.durationPlaceholder") });
      const applyDown = button(t("common.apply"), { kind: "primary" });
      const applyUp = button(t("device.applyUpload"));
      const clearUp = button(t("device.clearUpload"), { kind: "ghost" });
      const block = button(t("devices.softBlock"));
      const remove = button(t("common.remove"), { kind: "danger" });

      const act = async (btn, fn) => {
        try { await withBusy(btn, fn); } catch (error) { noticeError(error); }
      };

      applyDown.addEventListener("click", () => act(applyDown, async () => {
        const value = assertRate(rateInput.value);
        const d = durInput.value.trim();
        if (d) notice(await runJob(t("job.applyingTimedDeviceLimit"), "timers.sh", ["device", record.ip, value, assertDuration(d)]), "ok");
        else notice(await runJob(t("job.applyingDeviceLimit"), "device_manager.sh", ["apply", record.ip, value]), "ok");
        await ctx.refresh();
      }));
      applyUp.addEventListener("click", () => act(applyUp, async () => {
        const value = assertRate(rateInput.value);
        notice(await runJob(t("job.applyingDeviceUpload"), "qos_engine.sh", ["apply-device-up", record.ip, value]), "ok");
        await ctx.refresh();
      }));
      clearUp.addEventListener("click", () => act(clearUp, async () => {
        notice(await runJob(t("job.clearingDeviceUpload"), "qos_engine.sh", ["remove-device-up", record.ip]), "ok");
        await ctx.refresh();
      }));
      block.addEventListener("click", () => act(block, async () => {
        const args = ["block", record.ip];
        if (durInput.value.trim()) args.push(assertDuration(durInput.value));
        notice(await runJob(t("job.softBlocking"), "timers.sh", args), "ok");
        await ctx.refresh();
      }));
      remove.addEventListener("click", () => act(remove, async () => {
        await runJob(t("job.removingDeviceLimit"), "device_manager.sh", ["remove", record.ip]);
        notice(t("devices.limitRemoved", { ip: record.ip }), "ok");
        await ctx.refresh();
      }));

      const identityKv = h("div", { class: "kv" });
      fillKv(identityKv, [
        [t("device.fields.mac"), orUnknown(record.mac)],
        [t("device.fields.ip"), orUnknown(record.ip)],
        [t("device.fields.vendor"), record.vendor && record.vendor !== "Unknown" ? record.vendor : t("common.unknown")],
        [t("device.fields.name"), record.name || t("common.unknown")],
        [t("device.fields.badge"), record.badge && record.badge !== "unknown" ? enumLabel("devices.badge", record.badge) : t("common.unknown")],
        [t("device.fields.iface"), orUnknown(record.iface)],
        [t("device.fields.state"), record.offline ? t("devices.offlineLastSeen", { age: relativeTime(record.lastSeen) }) : orUnknown(record.state)]
      ]);

      const policyKv = h("div", { class: "kv" });
      fillKv(policyKv, [
        [t("device.fields.downloadLimit"), devicePolicyText(record)],
        [t("device.fields.uploadLimit"), t("common.dash")],
        [t("device.fields.quota"), deviceQuotaText(record)],
        [t("device.fields.timer"), deviceTimerText(record)]
      ]);

      live.timerKv = h("div", { class: "kv" });
      live.cancelTimer = button(t("device.cancelTimer"), { kind: "ghost sm" });
      live.cancelTimer.disabled = true;
      live.cancelTimer.addEventListener("click", () => act(live.cancelTimer, async () => {
        notice(await runJob(t("job.cancellingTimer"), "timers.sh", ["cancel", record.ip]), "ok");
        await ctx.refresh();
      }));

      live.kernelKv = h("div", { class: "kv" });
      live.enforceKv = h("div", { class: "kv" });
      const traffic = trafficTable();
      live.tbody = traffic.tbody;
      live.trafficAge = h("div", { class: "age" });

      const period = select([["daily", enumLabel("quotas.period", "daily")], ["weekly", enumLabel("quotas.period", "weekly")], ["monthly", enumLabel("quotas.period", "monthly")]]);
      const downMb = input({ type: "number", min: "0", inputMode: "numeric", placeholder: "10" });
      const upMb = input({ type: "number", min: "0", inputMode: "numeric", placeholder: "5" });
      const action = select([["throttle", enumLabel("quotas.action", "throttle")], ["soft-block", enumLabel("quotas.action", "soft-block")]]);
      const throttle = input({ type: "number", min: "0", inputMode: "numeric", placeholder: "512" });
      const setQuota = button(t("device.quotaApply"), { kind: "primary" });
      const grantQuota = button(t("device.quotaGrant"));
      const clearQuota = button(t("device.quotaClear"), { kind: "danger" });

      const megabytes = value => {
        const text = String(value ?? "").trim();
        const n = Number(text);
        if (!text || !Number.isFinite(n) || n < 0) throw new Error(t("device.quotaNeedMb"));
        return String(Math.round(n * 1048576));
      };

      setQuota.addEventListener("click", () => act(setQuota, async () => {
        const args = ["set", record.mac, period.value, megabytes(downMb.value), megabytes(upMb.value), action.value];
        if (action.value === "throttle") {
          const rate = String(throttle.value ?? "").trim();
          if (!rate) throw new Error(t("device.quotaNeedRate"));
          args.push(rate);
        }
        notice(await runJob(t("job.settingQuota"), "quotas.sh", args), "ok");
        await ctx.refresh();
      }));
      grantQuota.addEventListener("click", () => act(grantQuota, async () => {
        notice(await runJob(t("job.grantingQuota"), "quotas.sh", ["grant", record.mac, megabytes(downMb.value), megabytes(upMb.value)]), "ok");
        await ctx.refresh();
      }));
      clearQuota.addEventListener("click", () => act(clearQuota, async () => {
        notice(await runJob(t("job.clearingQuota"), "quotas.sh", ["clear", record.mac]), "ok");
        await ctx.refresh();
      }));

      root.append(
        pageHead("page.device", record.id || record.mac, null),
        h("div", { class: "card hero" },
          h("div", null,
            h("div", { class: "hero-label", text: t("device.identity") }),
            h("div", { class: "hero-value", text: record.id || record.mac || t("device.title") }),
            h("div", { class: "hero-sub", text: record.offline ? t("devices.offlineLastSeen", { age: relativeTime(record.lastSeen) }) : record.state })
          )
        ),
        card({ head: cardHead("device.identity") }, identityKv),
        card({ head: cardHead("device.policy") },
          policyKv,
          h("div", { class: "form-grid" },
            field(t("dash.rate"), rateInput),
            field(t("dash.for"), durInput)
          ),
          h("div", { class: "row" }, applyDown, applyUp, clearUp, block, remove),
          h("p", { class: "hint", text: t("device.uploadNote") })
        ),
        card({ head: cardHead("device.fields.timer") }, live.timerKv, h("div", { class: "row" }, live.cancelTimer)),
        card({ head: cardHead("device.kernel") }, live.kernelKv, h("p", { class: "hint", text: t("device.kernelNote") })),
        card({ head: cardHead("device.quotaEnforcement") }, live.enforceKv),
        card({ head: cardHead("device.quotaTitle") },
          h("div", { class: "form-grid" },
            field(t("device.quotaPeriod"), period),
            field(t("device.quotaDown"), downMb),
            field(t("device.quotaUp"), upMb),
            field(t("device.quotaAction"), action),
            field(t("device.quotaRate"), throttle)
          ),
          h("div", { class: "row" }, setQuota, grantQuota, clearQuota),
          h("p", { class: "hint", text: t("device.quotaNote") })
        ),
        card({ head: cardHead("device.traffic") },
          h("div", { class: "scroll" }, traffic.table),
          live.trafficAge
        )
      );
      refs = live;
    };

    const updateLive = async record => {
      const live = refs;
      if (!live) return;
      const [timers, kernel, active, base, traffic] = await Promise.all([
        api.timers().catch(error => ({ error })),
        api.kernelState(record.iface).catch(error => ({ error })),
        api.quotaActiveRate(record.mac).catch(error => ({ error })),
        api.quotaBaseRate(record.mac).catch(error => ({ error })),
        api.analyticsDevices().catch(error => ({ error }))
      ]);
      if (!ctx.alive() || current !== record) return;

      if (Array.isArray(timers)) {
        const mine = timers.find(row => row[0] === "device" && row[1] === record.ip);
        live.cancelTimer.disabled = !mine;
        fillKv(live.timerKv, [[t("device.fields.timer"), mine ? t("time.endsIn", { time: formatRemaining(Number(mine[2])) }) : deviceTimerText(record)]]);
      } else {
        live.cancelTimer.disabled = true;
        fillKv(live.timerKv, [[t("device.fields.timer"), timers.error?.message || t("common.unknown")]]);
      }

      if (kernel && !kernel.error) {
        const parsed = parseKernelState(kernel.stdout);
        fillKv(live.kernelKv, [
          [t("dash.upload"), kernelLabel(parsed.upload)],
          [t("dash.download"), kernelLabel(parsed.download)],
          [t("dash.verdict"), kernelLabel(parsed.verdict, "verdict"), parsed.verdict === "kept" ? "good" : parsed.verdict === "broken" ? "bad" : ""]
        ]);
      } else {
        fillKv(live.kernelKv, [[t("dash.verdict"), kernel.error?.message || t("common.unknown"), "bad"]]);
      }

      if (active && !active.error && base && !base.error) {
        const activeText = String(active.stdout || "").trim();
        const baseText = String(base.stdout || "").trim();
        fillKv(live.enforceKv, [
          [t("device.fields.activeRate"), active.ok && activeText ? activeText : t("device.rateNone")],
          [t("device.fields.baseRate"), base.ok && baseText ? baseText : t("common.unknown")]
        ]);
      } else {
        fillKv(live.enforceKv, [[t("device.fields.activeRate"), active.error?.message || t("common.unknown"), "bad"], [t("device.fields.baseRate"), t("common.unknown")]]);
      }

      clear(live.tbody);
      if (traffic.error) {
        live.tbody.appendChild(h("tr", null, h("td", { colSpan: 4, text: traffic.error.message || t("common.unknown") })));
        live.trafficAge.textContent = ageText(0);
      } else {
        const rows = String(traffic.stdout || "").trim().split(/\r?\n/).filter(Boolean).map(line => line.split("|")).filter(row => row[1] === record.mac);
        if (!rows.length) {
          live.tbody.appendChild(h("tr", null, h("td", { colSpan: 4, text: traffic.ok ? t("device.noTraffic") : t("common.notAvailable", { detail: orUnknown(traffic.stderr || traffic.code) }) })));
        } else {
          rows.slice(-14).reverse().forEach(row => {
            live.tbody.appendChild(h("tr", null,
              h("td", { text: orUnknown(row[0]) }),
              h("td", { text: bytesCell(row[2]) }),
              h("td", { text: bytesCell(row[3]) }),
              h("td", { text: orUnknown(row[4]) })
            ));
          });
        }
        live.trafficAge.textContent = ageText(Date.now());
      }
    };

    ctx.refresh = async () => {
      try {
        const rows = await api.devices();
        if (!ctx.alive()) return;
        const record = rows.slice(1).map(normalizeDevice).find(r => r.mac === mac || (r.id && r.id.toLowerCase() === mac.toLowerCase()));
        if (!record) { showMissing(); return; }
        if (!current || JSON.stringify(current) !== JSON.stringify(record)) build(record);
        await updateLive(record);
      } catch (error) {
        if (!ctx.alive()) return;
        noticeError(error);
      }
    };

    const cached = readCache("devices");
    if (cached && cached.data) {
      const record = String(cached.data.devices || "").trim().split(/\r?\n/).filter(Boolean).map(line => line.split("|")).slice(1).map(normalizeDevice).find(r => r.mac === mac || (r.id && r.id.toLowerCase() === mac.toLowerCase()));
      if (record) build(record);
    }
    ctx.refresh();
  }
};
