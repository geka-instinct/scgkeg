/* SCGKEG WebUI v2 — local cache
 * Last-known data from the device, kept in this app's own storage so a page
 * paints instantly with what it last saw and then refreshes in the background.
 * The cache is a display shortcut only: every action is validated and applied
 * by the scripts on the device.
 */
const PREFIX = "scgkeg.webui.cache.v1:";
const memory = new Map();

export function readCache(key) {
  if (memory.has(key)) return memory.get(key);
  try {
    const raw = window.localStorage.getItem(PREFIX + key);
    if (raw === null) return null;
    const value = JSON.parse(raw);
    memory.set(key, value);
    return value;
  } catch (_) {
    return null;
  }
}

export function writeCache(key, data) {
  const wrap = { at: Date.now(), data };
  memory.set(key, wrap);
  try {
    window.localStorage.setItem(PREFIX + key, JSON.stringify(wrap));
  } catch (_) { /* storage unavailable: the cache lives in memory for this session */ }
  return wrap;
}

export function dropCache(key) {
  memory.delete(key);
  try { window.localStorage.removeItem(PREFIX + key); } catch (_) { /* ignore */ }
}
