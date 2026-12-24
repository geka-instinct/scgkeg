/* SCGKEG WebUI preferences
 * Author: GEKA (@GEKA_EP)
 * Channel: https://t.me/SCGKEG
 *
 * Classic script, loaded in <head> before the stylesheet, because the theme
 * and the text direction have to be on <html> before the first paint: a
 * module runs after the document parses, which would flash the wrong theme
 * and, in Arabic, the wrong direction.
 *
 * Only display preferences live here. They are page state, not module state,
 * so they never touch the module's config files.
 */
(function () {
  var KEY = "scgkeg.webui.settings";
  // Migrate legacy Full once; a later explicit Full choice must persist.
  var MIGRATION_KEY = "scgkeg.webui.effects-migration";
  var MIGRATION_VERSION = "reduced-v1";
  var FORCE_REDUCED_THIS_LOAD = false;
  var DEFAULTS = { theme: "dark", lang: "", effects: "reduced", refreshSeconds: 30 };
  var THEMES = ["dark", "light", "amoled"];
  var LANGS = ["en", "ar"];
  var EFFECTS = ["full", "reduced"];
  var REFRESH_SECONDS = [0, 15, 30, 60];
  var THEME_COLOR = { dark: "#0a1110", light: "#f0f4eb", amoled: "#000000" };

  function pick(value, allowed, fallback) {
    return allowed.indexOf(value) === -1 ? fallback : value;
  }

  function pickNumber(value, allowed, fallback) {
    var number = Number(value);
    return allowed.indexOf(number) === -1 ? fallback : number;
  }

  function deviceLang() {
    var tag = String((typeof navigator !== "undefined" && navigator.language) || "en").toLowerCase();
    return tag.indexOf("ar") === 0 ? "ar" : "en";
  }

  function read() {
    var stored = {};
    try {
      stored = JSON.parse(window.localStorage.getItem(KEY) || "{}") || {};
    } catch (_) {
      stored = {};
    }
    var prefs = {
      theme: pick(stored.theme, THEMES, DEFAULTS.theme),
      lang: pick(stored.lang, LANGS, DEFAULTS.lang),
      effects: pick(FORCE_REDUCED_THIS_LOAD ? "reduced" : stored.effects, EFFECTS, DEFAULTS.effects),
      refreshSeconds: pickNumber(stored.refreshSeconds, REFRESH_SECONDS, DEFAULTS.refreshSeconds)
    };
    // No stored choice means the device language decides, and it is not
    // written back until the user picks one, so the page follows a device
    // language change instead of freezing the first guess.
    if (!prefs.lang) prefs.lang = deviceLang();
    return prefs;
  }

  function migrateSavedFullEffects() {
    try {
      if (window.localStorage.getItem(MIGRATION_KEY) === MIGRATION_VERSION) return;
      var raw = window.localStorage.getItem(KEY);
      if (raw) {
        try {
          var stored = JSON.parse(raw);
          if (stored && typeof stored === "object" && stored.effects === "full") {
            FORCE_REDUCED_THIS_LOAD = true;
            stored.effects = "reduced";
            window.localStorage.setItem(KEY, JSON.stringify(stored));
          }
        } catch (_) { /* invalid storage is handled by read() */ }
      }
      window.localStorage.setItem(MIGRATION_KEY, MIGRATION_VERSION);
    } catch (_) {
      // Storage can be unavailable in a locked-down WebView; default still applies.
    }
  }

  migrateSavedFullEffects();
  var prefs = read();

  function apply() {
    var root = document.documentElement;
    if (!root) return;
    root.setAttribute("data-theme", prefs.theme);
    root.setAttribute("data-effects", prefs.effects);
    root.setAttribute("lang", prefs.lang);
    root.setAttribute("dir", prefs.lang === "ar" ? "rtl" : "ltr");
    var meta = document.querySelector('meta[name="theme-color"]');
    if (meta) meta.setAttribute("content", THEME_COLOR[prefs.theme] || THEME_COLOR.dark);
  }

  function save() {
    try {
      window.localStorage.setItem(KEY, JSON.stringify({
        theme: prefs.theme,
        lang: prefs.lang,
        effects: prefs.effects,
        refreshSeconds: prefs.refreshSeconds
      }));
    } catch (_) {
      // Storage can be unavailable in a locked-down WebView. The page still
      // works for this session; the settings page says the choice is not kept.
    }
  }

  window.__scgkegPrefs = {
    key: KEY,
    themes: THEMES,
    langs: LANGS,
    effects: EFFECTS,
    refreshSeconds: REFRESH_SECONDS,
    get: function () {
      return { theme: prefs.theme, lang: prefs.lang, effects: prefs.effects, refreshSeconds: prefs.refreshSeconds };
    },
    set: function (patch) {
      var next = patch || {};
      if (next.theme !== undefined) prefs.theme = pick(next.theme, THEMES, prefs.theme);
      if (next.lang !== undefined) prefs.lang = pick(next.lang, LANGS, prefs.lang);
      if (next.effects !== undefined) prefs.effects = pick(next.effects, EFFECTS, prefs.effects);
      if (next.refreshSeconds !== undefined) prefs.refreshSeconds = pickNumber(next.refreshSeconds, REFRESH_SECONDS, prefs.refreshSeconds);
      apply();
      save();
      return window.__scgkegPrefs.get();
    },
    apply: apply
  };

  apply();
})();
