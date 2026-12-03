/* SCGKEG WebUI charts
 * Author: GEKA (@GEKA_EP)
 * Channel: https://t.me/SCGKEG
 *
 * Dependency-free canvas renderer for analytics.daily rows:
 *   day|interface|rx_bytes|tx_bytes
 */

const COLORS = { panel: "#111827", grid: "#26344d", text: "#91a0b8", rx: "#4f9cff", tx: "#30c48d" };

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
  ctx.clearRect(0, 0, width, height);
  ctx.fillStyle = COLORS.panel;
  ctx.fillRect(0, 0, width, height);

  const margin = { top: 22, right: 16, bottom: 34, left: 62 };
  const chartWidth = Math.max(1, width - margin.left - margin.right);
  const chartHeight = Math.max(1, height - margin.top - margin.bottom);
  const data = Array.isArray(rows) ? rows.slice(-14) : [];
  const peak = Math.max(1, ...data.flatMap(row => [row.rx, row.tx]));

  ctx.font = "11px system-ui, sans-serif";
  ctx.strokeStyle = COLORS.grid;
  ctx.lineWidth = 1;
  ctx.fillStyle = COLORS.text;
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
    ctx.fillStyle = COLORS.text;
    ctx.fillText("No traffic history yet", margin.left, margin.top + chartHeight / 2);
    return;
  }

  const slot = chartWidth / data.length;
  const barWidth = Math.max(3, Math.min(18, slot / 3));
  data.forEach((row, index) => {
    const x = margin.left + index * slot + slot / 2;
    const rxHeight = (row.rx / peak) * chartHeight;
    const txHeight = (row.tx / peak) * chartHeight;
    ctx.fillStyle = COLORS.rx;
    ctx.fillRect(x - barWidth - 1, margin.top + chartHeight - rxHeight, barWidth, rxHeight);
    ctx.fillStyle = COLORS.tx;
    ctx.fillRect(x + 1, margin.top + chartHeight - txHeight, barWidth, txHeight);
    ctx.fillStyle = COLORS.text;
    ctx.fillText(String(row.day).slice(5), x - barWidth, margin.top + chartHeight + 16);
  });

  ctx.fillStyle = COLORS.rx;
  ctx.fillRect(width - 118, 8, 9, 9);
  ctx.fillStyle = COLORS.text;
  ctx.fillText("RX", width - 104, 16);
  ctx.fillStyle = COLORS.tx;
  ctx.fillRect(width - 70, 8, 9, 9);
  ctx.fillStyle = COLORS.text;
  ctx.fillText("TX", width - 56, 16);
}

export function bindResponsive(canvas, provider) {
  let lastRows = [];
  const draw = async () => {
    try {
      lastRows = await provider();
    } catch (_) {
      lastRows = [];
    }
    renderDailyChart(canvas, lastRows);
  };
  globalThis.addEventListener("resize", () => renderDailyChart(canvas, lastRows));
  return draw;
}
