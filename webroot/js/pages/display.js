/* SCGKEG — Display page
 * Language, theme and glass effects: page state kept in this app's own
 * browser storage, never in the module's config files.
 */
import { t, setLang } from "../i18n.js";
import { h, qsa } from "../core/dom.js";
import { card, cardHead, pageHead, field, select } from "../core/widgets.js";

function prefsApi() {
  return globalThis.__scgkegPrefs || {
    get: () => ({ theme: "dark", lang: "en", effects: "reduced", refreshSeconds: 30 }),
    set: () => ({})
  };
}

export default {
  id: "display",
  titleKey: "page.display",
  icon: "palette",

  open(ctx) {
    const prefs = prefsApi();
    const lang = select([["en", t("display.lang.en")], ["ar", t("display.lang.ar")]], { id: "prefLang" });
    const stamp = h("span", { class: "card-sub", id: "displaySaved" });

    const seg = (attr, values, labelPrefix) => {
      const row = h("div", { class: "seg" });
      for (const value of values) {
        row.appendChild(h("button", {
          class: "seg-btn",
          type: "button",
          [attr]: value,
          onClick: () => {
            const patch = attr === "data-theme-choice" ? { theme: value }
              : attr === "data-effects-choice" ? { effects: value }
              : attr === "data-refresh-choice" ? { refreshSeconds: value === "off" ? 0 : Number(value) } : {};
            prefsApi().set(patch);
            if (attr === "data-refresh-choice" && typeof globalThis.__scgkegReschedule === "function") globalThis.__scgkegReschedule();
            paint();
            stamp.textContent = t("display.saved");
          }
        }, t(labelPrefix + value)));
      }
      return row;
    };

    const themeRow = seg("data-theme-choice", ["dark", "light", "amoled"], "display.theme.");
    const effectsRow = seg("data-effects-choice", ["full", "reduced"], "display.effects.");
    const refreshRow = seg("data-refresh-choice", ["off", "15", "30", "60"], "display.refresh.");

    const paint = () => {
      const current = prefsApi().get();
      lang.value = current.lang;
      qsa("[data-theme-choice]", ctx.root).forEach(button => {
        button.setAttribute("aria-pressed", button.dataset.themeChoice === current.theme ? "true" : "false");
      });
      qsa("[data-effects-choice]", ctx.root).forEach(button => {
        button.setAttribute("aria-pressed", button.dataset.effectsChoice === current.effects ? "true" : "false");
      });
      qsa("[data-refresh-choice]", ctx.root).forEach(button => {
        const want = button.dataset.refreshChoice === "off" ? 0 : Number(button.dataset.refreshChoice);
        button.setAttribute("aria-pressed", want === Number(current.refreshSeconds) ? "true" : "false");
      });
    };

    lang.addEventListener("change", () => {
      const value = lang.value;
      prefsApi().set({ lang: value });
      setLang(value);
      ctx.relanguage();
      paint();
      stamp.textContent = t("display.saved");
    });

    ctx.root.append(
      pageHead("page.display", "page.display.sub"),
      card({ head: cardHead("display.title") },
        field(t("display.language"), lang, t("display.langHint")),
        h("div", { class: "stack tight" },
          h("span", { class: "field-label", text: t("display.theme") }),
          themeRow,
          h("p", { class: "hint", text: t("display.themeHint") })
        ),
        h("div", { class: "stack tight" },
          h("span", { class: "field-label", text: t("display.effects") }),
          effectsRow,
          h("p", { class: "hint", text: t("display.effectsHint") })
        ),
        h("div", { class: "stack tight" },
          h("span", { class: "field-label", text: t("display.autoRefresh") }),
          refreshRow,
          h("p", { class: "hint", text: t("display.refreshHint") })
        ),
        h("p", { class: "hint", text: t("display.persistHint") }),
        stamp
      )
    );
    paint();
    ctx.refresh = async () => { paint(); };
  }
};
