"""scout.py 的三轨图：台词密度 / 重播热度 / 弹幕数量，共用时间轴的小多图。

生成一个独立 HTML（无外部依赖），浏览器直接打开即可。
"""
from __future__ import annotations

import html
import json
from pathlib import Path

TEMPLATE = r"""<!doctype html>
<html lang="zh">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>直播侦察图</title>
<style>
:root {
  color-scheme: light;
  --surface-1: #fcfcfb; --surface-2: #f1f0ec; --band: #e6e4dd;
  --text-primary: #0b0b0b; --text-secondary: #52514e; --text-muted: #85847f;
  --grid: #e4e3de; --axis: #c9c8c2;
  --series-1: #2a78d6; --series-2: #eb6834; --series-3: #1baf7a;
}
@media (prefers-color-scheme: dark) {
  :root:where(:not([data-theme="light"])) {
    color-scheme: dark;
    --surface-1: #1a1a19; --surface-2: #242422; --band: #33332f;
    --text-primary: #f0efec; --text-secondary: #c3c2b7; --text-muted: #8f8e86;
    --grid: #2e2e2b; --axis: #45443f;
    --series-1: #3987e5; --series-2: #d95926; --series-3: #199e70;
  }
}
:root[data-theme="dark"] {
  color-scheme: dark;
  --surface-1: #1a1a19; --surface-2: #242422; --band: #33332f;
  --text-primary: #f0efec; --text-secondary: #c3c2b7; --text-muted: #8f8e86;
  --grid: #2e2e2b; --axis: #45443f;
  --series-1: #3987e5; --series-2: #d95926; --series-3: #199e70;
}
* { box-sizing: border-box; }
body { margin: 0; background: var(--surface-1); color: var(--text-primary);
  font: 14px/1.5 -apple-system, "Hiragino Sans", "PingFang SC", system-ui, sans-serif; }
main { max-width: 1200px; margin: 0 auto; padding: 24px 16px 48px; }
h1 { font-size: 18px; margin: 0 0 4px; font-weight: 600; }
.sub { color: var(--text-secondary); margin: 0 0 20px; font-size: 13px; }
#chart { position: relative; user-select: none; }
svg { display: block; width: 100%; overflow: visible; cursor: pointer; }
.ptitle { font-size: 13px; font-weight: 600; fill: var(--text-primary); }
.pnote { font-size: 12px; fill: var(--text-muted); }
.tick { font-size: 11px; fill: var(--text-muted); font-variant-numeric: tabular-nums; }
.band { fill: var(--band); }
.bandlabel { font-size: 11px; fill: var(--text-secondary); font-weight: 600; }
#tip { position: absolute; pointer-events: none; background: var(--surface-2);
  border: 1px solid var(--axis); border-radius: 8px; padding: 8px 10px; font-size: 12px;
  width: 280px; display: none; box-shadow: 0 4px 16px rgba(0,0,0,.12); }
#tip .t { font-weight: 600; font-variant-numeric: tabular-nums; margin-bottom: 4px; }
#tip .row { display: flex; align-items: center; gap: 6px; font-variant-numeric: tabular-nums; }
#tip .sw { width: 10px; height: 2px; border-radius: 1px; flex: none; }
#tip .txt { margin-top: 6px; color: var(--text-secondary); line-height: 1.45;
  display: -webkit-box; -webkit-line-clamp: 4; -webkit-box-orient: vertical; overflow: hidden; }
#tip .hint { margin-top: 4px; color: var(--text-muted); }
details { margin-top: 28px; }
summary { cursor: pointer; color: var(--text-secondary); }
table { border-collapse: collapse; width: 100%; margin-top: 8px; font-size: 12px; }
th, td { text-align: left; padding: 4px 8px; border-bottom: 1px solid var(--grid); vertical-align: top; }
td.n { font-variant-numeric: tabular-nums; white-space: nowrap; }
a { color: var(--series-1); }
</style>
</head>
<body>
<main>
  <h1>__TITLE__</h1>
  <p class="sub">每格 1 分钟 · 灰色竖条是候选高光（数字为排名）· 悬停看字幕，点击跳到 YouTube 对应时间</p>
  <div id="chart"><svg id="svg" role="img" aria-label="台词密度、重播热度、弹幕数量随时间变化"></svg><div id="tip"></div></div>
  <details><summary>数据表</summary><table id="tbl"></table></details>
</main>
<script>
const DATA = __DATA__;
const svg = document.getElementById('svg'), tip = document.getElementById('tip');
const PANELS = [
  { key: 'chars', name: '台词密度', unit: '字/分', color: '--series-1', on: true },
  { key: 'heat',  name: '重播热度', unit: '', color: '--series-2', on: DATA.hasHeat, fmt: v => v.toFixed(2),
    off: '这场没有热度数据（播放量不够或还没生成）' },
  { key: 'rate',  name: '弹幕数量', unit: '条/分', color: '--series-3', on: DATA.hasChat,
    off: '没有聊天回放（用了 --no-chat 或该场关闭了聊天）' },
];
const rows = DATA.rows, n = rows.length;
const PH = 84, GAP = 40, TOP = 48, LEFT = 8, RIGHT = 8, AXIS = 22;
const fmtT = s => { s = Math.round(s); const h = Math.floor(s/3600), m = Math.floor(s%3600/60);
  return `${h}:${String(m).padStart(2,'0')}`; };
const ns = (tag, attrs) => { const e = document.createElementNS('http://www.w3.org/2000/svg', tag);
  for (const k in attrs) e.setAttribute(k, attrs[k]); return e; };
const css = v => getComputedStyle(document.documentElement).getPropertyValue(v).trim();
let W = 0, x = () => 0, cross;

function draw() {
  W = document.getElementById('chart').clientWidth;
  const H = TOP + PANELS.length * (PH + GAP) + AXIS - GAP + 8;
  svg.setAttribute('viewBox', `0 0 ${W} ${H}`); svg.setAttribute('height', H);
  svg.replaceChildren();
  const iw = W - LEFT - RIGHT;
  x = t => LEFT + (t / (n * 60)) * iw;

  // 候选高光竖条（贯穿三轨）
  const placed = [];  // 已放置编号的 x，用来错开挤在一起的编号
  DATA.spans.forEach(([a, b], k) => {
    const x0 = x(a * 60), x1 = x((b + 1) * 60);
    const near = placed.filter(px => Math.abs(px - (x0 + x1) / 2) < 16).length;
    placed.push((x0 + x1) / 2);
    svg.append(ns('rect', { class: 'band', x: x0, y: 18, width: Math.max(2, x1 - x0),
      height: TOP - 18 + PANELS.length * (PH + GAP) - GAP, rx: 2 }));
    const lb = ns('text', { class: 'bandlabel', x: (x0 + x1) / 2 + near * 14, y: 12, 'text-anchor': 'middle' });
    lb.textContent = k + 1; svg.append(lb);
  });

  PANELS.forEach((p, idx) => {
    const y0 = TOP + idx * (PH + GAP);   // 面板顶
    const title = ns('text', { class: 'ptitle', x: LEFT, y: y0 - 8 });
    title.textContent = p.name + (p.unit ? `（${p.unit}）` : '');
    svg.append(title);
    // 基线与中线
    svg.append(ns('line', { x1: LEFT, x2: W - RIGHT, y1: y0 + PH, y2: y0 + PH, stroke: css('--axis'), 'stroke-width': 1 }));
    svg.append(ns('line', { x1: LEFT, x2: W - RIGHT, y1: y0 + PH / 2, y2: y0 + PH / 2, stroke: css('--grid'), 'stroke-width': 1 }));
    if (!p.on) {
      const t = ns('text', { class: 'pnote', x: LEFT + 4, y: y0 + PH / 2 + 16 }); t.textContent = p.off;
      svg.append(t); return;
    }
    const vals = rows.map(r => r[p.key]);
    const max = Math.max(...vals) || 1;
    const y = v => y0 + PH - (v / max) * (PH - 4);
    let d = '';
    rows.forEach((r, i) => { const cx = x(i * 60 + 30); d += (i ? 'L' : 'M') + cx.toFixed(1) + ',' + y(vals[i]).toFixed(1); });
    const c = css(p.color);
    const area = d + `L${x(n * 60 - 30).toFixed(1)},${y0 + PH}L${x(30).toFixed(1)},${y0 + PH}Z`;
    svg.append(ns('path', { d: area, fill: c, 'fill-opacity': 0.14 }));
    svg.append(ns('path', { d, fill: 'none', stroke: c, 'stroke-width': 2, 'stroke-linejoin': 'round', 'stroke-linecap': 'round' }));
    const mx = ns('text', { class: 'tick', x: W - RIGHT, y: y0 + 10, 'text-anchor': 'end' });
    mx.textContent = '最高 ' + (p.fmt ? p.fmt(max) : max); svg.append(mx);
  });

  // 时间轴刻度
  const yAx = TOP + PANELS.length * (PH + GAP) - GAP + 16;
  const total = n * 60, steps = [60, 300, 600, 900, 1800, 3600];
  const step = steps.find(s => (total / s) * 56 <= iw) || 7200;
  for (let t = 0; t <= total; t += step) {
    const tx = ns('text', { class: 'tick', x: x(t), y: yAx, 'text-anchor': t === 0 ? 'start' : 'middle' });
    tx.textContent = fmtT(t); svg.append(tx);
  }
  cross = ns('line', { y1: 18, y2: yAx - 12, stroke: css('--text-muted'), 'stroke-width': 1, visibility: 'hidden' });
  svg.append(cross);
}

function idxAt(ev) {
  const r = svg.getBoundingClientRect();
  const px = (ev.clientX - r.left) * (W / r.width);
  return Math.max(0, Math.min(n - 1, Math.floor(((px - LEFT) / (W - LEFT - RIGHT)) * n)));
}
svg.addEventListener('mousemove', ev => {
  const i = idxAt(ev), r = rows[i], cx = x(i * 60 + 30);
  cross.setAttribute('x1', cx); cross.setAttribute('x2', cx); cross.setAttribute('visibility', 'visible');
  const line = (p, v) => p.on ? `<div class="row"><span class="sw" style="background:var(${p.color})"></span>${p.name} ${p.fmt ? p.fmt(v) : v}${p.unit ? ' ' + p.unit : ''}</div>` : '';
  const esc = s => s.replace(/[&<>]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;' }[c]));
  tip.innerHTML = `<div class="t">${fmtT(r.start)} – ${fmtT(r.start + 60)}</div>`
    + PANELS.map(p => line(p, r[p.key])).join('')
    + (r.react ? `<div class="row" style="color:var(--text-secondary)">反应 ${esc(r.react)}</div>` : '')
    + `<div class="txt">${r.text ? esc(r.text) : '（无字幕）'}</div><div class="hint">点击在 YouTube 打开这一分钟</div>`;
  tip.style.display = 'block';
  const box = document.getElementById('chart').getBoundingClientRect();
  const left = ev.clientX - box.left + 14;
  tip.style.left = Math.min(left, box.width - 290) + 'px';
  tip.style.top = (ev.clientY - box.top + 14) + 'px';
});
svg.addEventListener('mouseleave', () => { tip.style.display = 'none'; cross && cross.setAttribute('visibility', 'hidden'); });
svg.addEventListener('click', ev => {
  const t = rows[idxAt(ev)].start, u = DATA.url;
  window.open(u + (u.includes('?') ? '&' : '?') + 't=' + t + 's', '_blank', 'noopener');
});

// 数据表
const th = '<tr><th>时间</th><th>台词</th><th>热度</th><th>弹幕</th><th>反应</th><th>字幕</th></tr>';
document.getElementById('tbl').innerHTML = th + rows.map(r =>
  `<tr><td class="n">${fmtT(r.start)}</td><td class="n">${r.chars}</td><td class="n">${r.heat.toFixed(2)}</td>`
  + `<td class="n">${r.rate}</td><td class="n">${r.react}</td><td>${r.text.replace(/[&<>]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;' }[c]))}</td></tr>`).join('');

draw();
new ResizeObserver(() => draw()).observe(document.getElementById('chart'));
matchMedia('(prefers-color-scheme: dark)').addEventListener('change', draw);
</script>
</body>
</html>
"""


def write_chart(rows, spans, path: Path, title: str, url: str, has_chat: bool, has_heat: bool) -> None:
    data = {
        "url": url, "hasChat": has_chat, "hasHeat": has_heat,
        "spans": [[a, b] for a, b, _s in spans],
        "rows": [{
            "start": r["start"], "chars": r["chars"], "heat": round(r["heat"], 3), "rate": r["rate"],
            "react": " ".join(f"{k}{v}" for k, v in r["react"].most_common()),
            "text": r["text"],
        } for r in rows],
    }
    payload = json.dumps(data, ensure_ascii=False).replace("</", "<\\/")
    out = TEMPLATE.replace("__TITLE__", html.escape(title)).replace("__DATA__", payload)
    path.write_text(out, encoding="utf-8")
