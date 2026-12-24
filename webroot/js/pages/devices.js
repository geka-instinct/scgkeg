/* SCGKEG — Devices page
 * Every device the module has limited, with its live tags and its own
 * controls, plus the clients currently on the hotspot.
 */
import api, { assertRate, assertDuration } from "../api.js";
import { t, enumLabel } from "../i18n.js";
import { h, replace, clear } from "../core/dom.js";
import { card, cardHead, pageHead, button, withBusy, input, empty, tag, staleNote } from "../core/widgets.js";
import { readCache, writeCache } from "../core/store.js";
import { runJob } from "../core/jobs.js";
import { registerCountdown, resetCountdowns } from "../core/countdown.js";
import { formatRemaining, normalizeDevice, deviceIdentityText, devicePolicyText, deviceQuotaText, deviceTimerText, relativeTime } from "../core/format.js";
import { notice, noticeError } from "../ui.js";

const CACHE = "devices";

export default {
  id: "devices",
  titleKey: "page.devices",
  icon: "phone",
  primary: true,

  open(ctx) {
    const refreshBtn = button(t("common.refresh"), { kind: "ghost", iconName: "download" });
    const clearAllBtn = button(t("devices.clearAll"), { kind: "danger" });
    const list = h("div", { class: "list" });
    const age = h("div", { class: "age" });
    const clientsBox = h("div", { class: "list" });
    const clientsAge = h("div", { class: "age" });

    ctx.root.append(
      pageHead("page.devices", "page.devices.sub", [refreshBtn, clearAllBtn]),
      card({ head: cardHead("devices.title"), class: "flush" }, list, h("div", { class: "card-head" }, age)),
      card({ head: cardHead("clients.title"), class: "flush" }, clientsBox, h("p", { class: "hint", text: t("clients.hint") }), h("div", { class: "card-head" }, clientsAge))
    );

    const recompute = () => ctx.refresh();

    const renderDevices = (rows, timers) => {
      resetCountdowns("devices");
      clear(list);
      if (!rows.length) {
        list.appendChild(empty(t("devices.empty"), t("devices.hint1")));
        return;
      }
      for (const record of rows) {
        const timer = timers.find(row => row[0] === "device" && row[1] === record.ip);
        const rateInput = input({ inputMode: "numeric", placeholder: t("devices.ratePlaceholder") });
        const durInput = input({ placeholder: t("devices.durationPlaceholder") });
        const applyBtn = button(t("common.apply"), { kind: "primary sm" });
        const blockBtn = button(t("devices.softBlock"), { kind: "sm" });
        const removeBtn = button(t("common.remove"), { kind: "danger sm" });
        const timerTag = tag(timer ? deviceTimerText(record) : deviceTimerText(record), timer ? "warn" : "");
        const act = async (btn, fn) => {
          try { await withBusy(btn, fn); } catch (error) { noticeError(error); }
        };
        applyBtn.addEventListener("click", () => act(applyBtn, async () => {
          const value = assertRate(rateInput.value);
          const forText = durInput.value.trim();
          if (forText) {
            notice(await runJob(t("job.applyingTimedDeviceLimit"), "timers.sh", ["device", record.ip, value, assertDuration(forText)]), "ok");
          } else {
            notice(await runJob(t("job.applyingDeviceLimit"), "device_manager.sh", ["apply", record.ip, value]), "ok");
          }
          await recompute();
        }));
        blockBtn.addEventListener("click", () => act(blockBtn, async () => {
          const args = ["block", record.ip];
          if (durInput.value.trim()) args.push(assertDuration(durInput.value));
          notice(await runJob(t("job.softBlocking"), "timers.sh", args), "ok");
          await recompute();
        }));
        removeBtn.addEventListener("click", () => act(removeBtn, async () => {
          await runJob(t("job.removingDeviceLimit"), "device_manager.sh", ["remove", record.ip]);
          notice(t("devices.limitRemoved", { ip: record.ip }), "ok");
          await recompute();
        }));

        const item = h("div", { class: "item" + (record.offline ? " offline" : "") },
          h("div", { class: "item-top" },
            h("a", { class: "item-title", href: "#/device/" + encodeURIComponent(record.id || record.mac) }, record.id || record.mac || t("devices.unknownDevice")),
            h("span", { class: "item-sub", text: deviceIdentityText(record) })
          ),
          h("div", { class: "tags" },
            record.ip ? tag(record.ip, "accent") : null,
            record.mac ? tag(record.mac) : null,
            tag(record.offline ? t("devices.offlineLastSeen", { age: relativeTime(record.lastSeen) }) : record.state, record.offline ? "bad" : "good"),
            record.iface ? tag(record.iface) : null,
            tag(devicePolicyText(record), record.policy === "1kps" ? "warn" : ""),
            tag(deviceQuotaText(record)),
            timerTag
          ),
          h("div", { class: "item-actions" }, rateInput, durInput, applyBtn, blockBtn, removeBtn)
        );
        if (timer) {
          const secs = Number(timer[2]);
          if (secs > 0) {
            timerTag.textContent = t("time.endsIn", { time: formatRemaining(secs) });
            registerCountdown(timerTag, {
              expiry: Date.now() + secs * 1000,
              scope: "devices",
              onZero: () => { ctx.refresh(); setTimeout(() => { if (ctx.alive()) ctx.refresh(); }, 15000); }
            });
          } else {
            timerTag.textContent = t("time.restoring");
          }
        }
        list.appendChild(item);
      }
    };

    const renderClients = clients => {
      clear(clientsBox);
      if (!clients.length) {
        clientsBox.appendChild(empty(t("clients.empty")));
        return;
      }
      for (const row of clients) {
        const [ip, mac, state, iface, family] = row;
        clientsBox.appendChild(h("div", { class: "item" },
          h("div", { class: "item-top" },
            h("span", { class: "item-title", text: ip || t("common.unknown") }),
            h("span", { class: "item-sub", text: mac || t("common.unknown") })
          ),
          h("div", { class: "tags" },
            state ? tag(state) : null,
            iface ? tag(iface) : null,
            family ? tag(family) : null
          )
        ));
      }
    };

    const paint = data => {
      const rows = String(data.devices || "").trim().split(/\r?\n/).filter(Boolean).map(line => line.split("|")).slice(1).map(normalizeDevice);
      const timers = String(data.timers || "").trim().split(/\r?\n/).filter(Boolean).map(line => line.split("|"));
      renderDevices(rows, timers);
      const clients = String(data.clients || "").trim().split(/\r?\n/).filter(Boolean).map(line => line.split("|"));
      renderClients(clients);
    };

    refreshBtn.addEventListener("click", async () => {
      try {
        await withBusy(refreshBtn, async () => {
          const rows = await api.devices({ refresh: true });
          if (!ctx.alive()) return;
          await ctx.refresh();
        });
      } catch (error) { noticeError(error); }
    });
    clearAllBtn.addEventListener("click", async () => {
      try {
        await withBusy(clearAllBtn, async () => {
          await runJob(t("job.clearingAllDeviceLimits"), "device_manager.sh", ["clear"]);
          notice(t("notice.allDevicesCleared"), "ok");
          await ctx.refresh();
        });
      } catch (error) { noticeError(error); }
    });

    const cached = readCache(CACHE);
    if (cached && cached.data) paint(cached.data);

    ctx.refresh = async () => {
      try {
        const [devicesRows, timersRows, clientsResult] = await Promise.all([
          api.devices(),
          api.timers().catch(() => []),
          api.hotspotClients().catch(() => ({ ok: false, stdout: "" }))
        ]);
        if (!ctx.alive()) return;
        const data = {
          at: Date.now(),
          devices: devicesRows.map(row => row.join("|")).join("\n"),
          timers: timersRows.map(row => row.slice(0, 5).join("|")).join("\n"),
          clients: String(clientsResult.stdout || "")
        };
        paint(data);
        writeCache(CACHE, data);
        clientsAge.textContent = staleNote(data.at)?.textContent || "";
        age.textContent = staleNote(data.at)?.textContent || "";
      } catch (error) {
        if (!ctx.alive()) return;
        noticeError(error);
      }
    };
    ctx.refresh();
  }
};
