/* SCGKEG WebUI charts
 * Author: GEKA (@GEKA_EP)
 * Channel: https://t.me/SCGKEG
 *
 * Dependency-free canvas renderer for analytics.daily rows:
 *   day|interface|rx_bytes|tx_bytes
 *
 * Colours come from the stylesheet's theme tokens rather than from a second
 * palette in JavaScript, so the chart follows the light, dark and AMOLED
 * themes instead of staying dark on a white page. The canvas itself is
 * transparent: the glass card behind it is the background.
 */
import { t } from "./i18n.js";

function themeColor(name, fallback) {
  try {
    const value = getComputedStyle(document.documentElement).getPropertyValue(name).trim();
    return value || fallback;
  } catch (_) {
    return fallback;
  }
}

function palette() {
  return {
    grid: themeColor("--chart-grid", "#26344d"),
    text: themeColor("--chart-text", "#91a0b8"),
    rx: themeColor("--chart-1", "#4f9cff"),
    tx: themeColor("--chart-2", "#30c48d")
  };
}

export function parseDaily(text) {
  return String(text || "")
    .trim()
    .split(/\r?\n/)
    .filter(Boolean)
    .map(line => {
      const [day, iface, rx, tx] = line.split("|");
      return { day, iface, rx: Number(rx), tx: Number(tx) };
    })
    .filter(row => row.day && Number.isFinite(row.rx) && Number.isFinite(row.tx));
}

export function formatBytes(bytes) {
  const value = Number(bytes) || 0;
  if (value >= 1073741824) return `${(value / 1073741824).toFixed(2)} GiB`;
  if (value >= 1048576) return `${(value / 1048576).toFixed(2)} MiB`;
  if (value >= 1024) return `${(value / 1024).toFixed(1)} KiB`;
  return `${Math.round(value)} B`;
}

function prepare(canvas) {
  const ratio = globalThis.devicePixelRatio || 1;
  const width = Math.max(300, canvas.clientWidth || 640);
  const height = Math.max(180, canvas.clientHeight || 240);
  if (canvas.width !== Math.floor(width * ratio) || canvas.height !== Math.floor(height * ratio)) {
    canvas.width = Math.floor(width * ratio);
    canvas.height = Math.floor(height * ratio);
  }
  const ctx = canvas.getContext("2d");
  ctx.setTransform(ratio, 0, 0, ratio, 0, 0);
  return { ctx, width, height };
}

export function renderDailyChart(canvas, rows) {
  if (!canvas) return;
  const { ctx, width, height } = prepare(canvas);
  const colors = palette();
  // Cleared, not filled: the card behind the canvas is the surface, and
  // painting an opaque panel here would hide the theme behind it.
  ctx.clearRect(0, 0, width, height);

  const margin = { top: 22, right: 16, bottom: 34, left: 62 };
  const chartWidth = Math.max(1, width - margin.left - margin.right);
  const chartHeight = Math.max(1, height - margin.top - margin.bottom);
  const data = Array.isArray(rows) ? rows.slice(-14) : [];
  const peak = Math.max(1, ...data.flatMap(row => [row.rx, row.tx]));

  ctx.font = "11px system-ui, sans-serif";
  ctx.strokeStyle = colors.grid;
  ctx.lineWidth = 1;
  ctx.fillStyle = colors.text;
  for (let i = 0; i <= 4; i += 1) {
    const value = (peak * i) / 4;
    const y = margin.top + chartHeight - (value / peak) * chartHeight;
    ctx.beginPath();
    ctx.moveTo(margin.left, y);
    ctx.lineTo(width - margin.right, y);
    ctx.stroke();
    ctx.fillText(formatBytes(value), 4, y + 4);
  }

  if (!data.length) {
    ctx.fillStyle = colors.text;
    ctx.fillText(t("traffic.chartEmpty"), margin.left, margin.top + chartHeight / 2);
    return;
  }

  const slot = chartWidth / data.length;
  const barWidth = Math.max(3, Math.min(18, slot / 3));
  data.forEach((row, index) => {
    const x = margin.left + index * slot + slot / 2;
    const rxHeight = (row.rx / peak) * chartHeight;
    const txHeight = (row.tx / peak) * chartHeight;
    ctx.fillStyle = colors.rx;
    ctx.fillRect(x - barWidth - 1, margin.top + chartHeight - rxHeight, barWidth, rxHeight);
    ctx.fillStyle = colors.tx;
    ctx.fillRect(x + 1, margin.top + chartHeight - txHeight, barWidth, txHeight);
    ctx.fillStyle = colors.text;
    ctx.fillText(String(row.day).slice(5), x - barWidth, margin.top + chartHeight + 16);
  });

  ctx.fillStyle = colors.rx;
  ctx.fillRect(width - 118, 8, 9, 9);
  ctx.fillStyle = colors.text;
  ctx.fillText(t("charts.rx"), width - 104, 16);
  ctx.fillStyle = colors.tx;
  ctx.fillRect(width - 70, 8, 9, 9);
  ctx.fillStyle = colors.text;
  ctx.fillText(t("charts.tx"), width - 56, 16);
}

// The last drawn rows are kept so a theme or language change can repaint the
// same data: re-reading the backend to change a colour would be a lie about
// how fresh the numbers are.
let lastCanvas = null;
let lastRows = [];

export function redrawLast() {
  if (lastCanvas) renderDailyChart(lastCanvas, lastRows);
}

export function bindResponsive(canvas, provider) {
  const draw = async () => {
    try {
      lastRows = await provider();
    } catch (_) {
      lastRows = [];
    }
    lastCanvas = canvas;
    renderDailyChart(canvas, lastRows);
  };
  globalThis.addEventListener("resize", () => renderDailyChart(canvas, lastRows));
  return draw;
}
