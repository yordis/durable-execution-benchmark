/* ==================================================================== chart library
   Formatting, DOM and SVG helpers, the tooltip, scales, and the charts the page is made of. Uses config.js; knows
   nothing about the page's sections. Every chart is mounted on a box and redraws when the box changes width. */

/* ------------------------------------------------------------------ names, colours */
const sysName = s => SYSNAME[s] || s;
const sysLong = s => SYSLONG[s] || SYSNAME[s] || s;
const C = s => `var(--c-${s}, var(--ink-2))`;

/* ------------------------------------------------------------------ formatting */
const nf0 = new Intl.NumberFormat("en-US", { maximumFractionDigits: 0 });
const nf1 = new Intl.NumberFormat("en-US", { maximumFractionDigits: 1 });
const fRate = v => v == null ? "–" : (v < 20 && v % 1 ? nf1.format(v) : nf0.format(v));
const fInt = v => v == null ? "–" : nf0.format(v);
const wfUnit = wl => OWN_UNIT[wl] || "workflows/s";
const fStepsOf = (v, wl) => v == null || !STEPS[wl] ? null : fRate(v * STEPS[wl]);
/* "2,145 workflows/s · 51,480 steps/s"; A1 in its own unit */
function fTput(v, wl, sys) {
  if (v == null) return "–";
  const st = fStepsOf(v, wl);
  return fRate(v) + " " + wfUnit(wl) + (st ? " · " + st + " " + stepUnit(sys) : "");
}
/* tooltip rows: workflows/s, then steps/s */
function tputRows(v, wl, sys, label, color) {
  const rows = [{ color, value: fRate(v) + " " + wfUnit(wl), label }];
  const st = fStepsOf(v, wl);
  if (st) rows.push({ value: st + " " + stepUnit(sys), label: "" });
  return rows;
}
/* table cell: workflows/s, steps/s on a second line */
function tputCell(td, v, wl, sys) {
  if (v == null) { td.textContent = "–"; return td; }
  H("div", { style: "white-space:nowrap" }, td, fRate(v) + " " + wfUnit(wl));
  const st = fStepsOf(v, wl);
  if (st) H("div", { class: "sub-num" }, td, st + " " + stepUnit(sys));
  return td;
}
function fMs(ms) {
  if (ms == null || isNaN(ms)) return "–";
  if (ms < 10) return ms.toFixed(1) + " ms";
  if (ms < 1000) return Math.round(ms) + " ms";
  if (ms < 10000) return (ms / 1000).toFixed(2).replace(/0$/, "") + " s";
  if (ms < 100000) return (ms / 1000).toFixed(1) + " s";
  return Math.round(ms / 1000) + " s";
}
const fDur = s => s == null ? "" : s < 120 ? s + " s" : (s % 60 ? (s / 60).toFixed(1) : s / 60) + " min";
const fDate = d => { if (!d) return ""; const [y, m, dd] = d.split("-").map(Number); return `${dd} ${["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"][m - 1]} ${y}`; };
/* the workload key of a run's workload name: "timed W4" -> "w4" */
const wlKey = name => { const m = /[wa]\d[a-c]?/i.exec(name || ""); return m ? m[0].toLowerCase() : "w4"; };

/* ------------------------------------------------------------------ DOM helpers */
const NS = "http://www.w3.org/2000/svg";
function S(tag, attrs, parent) {
  const e = document.createElementNS(NS, tag);
  if (attrs) for (const k in attrs) if (attrs[k] != null) e.setAttribute(k, attrs[k]);
  if (parent) parent.appendChild(e);
  return e;
}
function H(tag, attrs, parent, text) {
  const e = document.createElement(tag);
  if (attrs) for (const k in attrs) if (attrs[k] != null) {
    if (k === "class") e.className = attrs[k]; else e.setAttribute(k, attrs[k]);
  }
  if (text != null) e.textContent = text;
  if (parent) parent.appendChild(e);
  return e;
}
function T(parent, x, y, text, cls, anchor, extra) {
  const t = S("text", Object.assign({ x, y, class: cls || "svg-tick", "text-anchor": anchor || "start" }, extra || {}), parent);
  t.textContent = text;
  return t;
}

/* ------------------------------------------------------------------ markers: shape and colour per system */
function shapePath(shape, x, y, r) {
  switch (shape) {
    case "square": { const a = r * 0.9; return `M${x - a},${y - a}h${2 * a}v${2 * a}h${-2 * a}Z`; }
    case "triangle": { const a = r * 1.2; return `M${x},${y - a}L${x + a * 0.95},${y + a * 0.68}L${x - a * 0.95},${y + a * 0.68}Z`; }
    case "diamond": { const a = r * 1.22; return `M${x},${y - a}L${x + a},${y}L${x},${y + a}L${x - a},${y}Z`; }
    case "hexagon": { const a = r * 1.15, h = a * 0.866; return `M${x - a},${y}L${x - a / 2},${y - h}L${x + a / 2},${y - h}L${x + a},${y}L${x + a / 2},${y + h}L${x - a / 2},${y + h}Z`; }
    default: return `M${x - r},${y}a${r},${r} 0 1,0 ${2 * r},0a${r},${r} 0 1,0 ${-2 * r},0Z`;
  }
}
/* filled = passed, hollow = failed; a surface ring keeps overlapping markers apart */
function marker(g, sys, x, y, r, filled, opts) {
  opts = opts || {};
  const d = shapePath(SHAPE[sys] || "circle", x, y, r);
  S("path", { d, style: `fill:var(--sheet);stroke:var(--sheet);stroke-width:${opts.ring || 3.5}` }, g);
  return S("path", { d, style: `fill:${filled ? C(sys) : "var(--sheet)"};stroke:${C(sys)};stroke-width:${opts.sw || 1.6};stroke-linejoin:round;opacity:${opts.op == null ? 1 : opts.op}` }, g);
}
/* a held step (the max must hold for minutes): an outer ring around the marker */
function heldRing(g, sys, x, y, r, op) {
  S("path", { d: shapePath(SHAPE[sys] || "circle", x, y, r + 2.8), style: `fill:none;stroke:${C(sys)};stroke-width:1;opacity:${0.6 * (op == null ? 1 : op)}` }, g);
}
function keySvg(sys, size) {
  const s = size || 14;
  const svg = S("svg", { width: s, height: s, viewBox: `0 0 ${s} ${s}`, "aria-hidden": "true" });
  marker(svg, sys, s / 2, s / 2, s * 0.3, true, { ring: 0.01 });
  return svg;
}
function sysKey(parent, sys, long) {
  const sp = H("span", { class: "cell-key" }, parent);
  sp.appendChild(keySvg(sys, 13));
  H("span", null, sp, long ? sysLong(sys) : sysName(sys));
  return sp;
}

/* ------------------------------------------------------------------ tooltip */
const tip = document.getElementById("tip");
function showTip(ev, title, rows, note) {
  tip.replaceChildren();
  H("div", { class: "t" }, tip, title);
  for (const r of rows) {
    const row = H("div", { class: "r" }, tip);
    const k = H("span", { class: "k" }, row);
    k.style.background = r.color || "transparent";
    H("b", null, row, r.value);
    H("span", null, row, r.label);
  }
  if (note) H("div", { class: "n" }, tip, note);
  tip.hidden = false;
  moveTip(ev);
}
function moveTip(ev) {
  const pad = 14, w = tip.offsetWidth, h = tip.offsetHeight;
  let x = ev.clientX + pad, y = ev.clientY + pad;
  if (x + w > window.innerWidth - 8) x = ev.clientX - w - pad;
  if (y + h > window.innerHeight - 8) y = ev.clientY - h - pad;
  tip.style.left = Math.max(8, x) + "px";
  tip.style.top = Math.max(8, y) + "px";
}
const hideTip = () => { tip.hidden = true; };
/* hit areas are larger than the marks: an r = 11 circle or a full-height rectangle */
function hover(el, fn) {
  el.addEventListener("pointerenter", ev => fn(ev));
  el.addEventListener("pointermove", ev => moveTip(ev));
  el.addEventListener("pointerleave", hideTip);
}

/* ------------------------------------------------------------------ scales & ticks */
function logScale(d0, d1, r0, r1) {
  const l0 = Math.log10(d0), l1 = Math.log10(d1);
  const f = v => r0 + (Math.log10(Math.max(v, d0 / 10)) - l0) / (l1 - l0) * (r1 - r0);
  f.d = [d0, d1];
  return f;
}
function linScale(d0, d1, r0, r1) { const f = v => r0 + (v - d0) / (d1 - d0) * (r1 - r0); f.d = [d0, d1]; return f; }
function logTicks(d0, d1, mults) {
  const out = [];
  for (let e = Math.floor(Math.log10(d0)); e <= Math.ceil(Math.log10(d1)); e++)
    for (const m of mults) { const v = m * Math.pow(10, e); if (v >= d0 * 0.999 && v <= d1 * 1.001) out.push(v); }
  return out;
}
function niceStep(range, n) {
  const raw = range / n, p = Math.pow(10, Math.floor(Math.log10(raw)));
  const m = raw / p;
  return (m < 1.5 ? 1 : m < 3 ? 2 : m < 7 ? 5 : 10) * p;
}
const niceTop = (v, n) => { const st = niceStep(v, n); return Math.ceil(v / st) * st; };
function linTicks(d0, d1, n) {
  const st = niceStep(d1 - d0, n), out = [];
  for (let v = Math.ceil(d0 / st) * st; v <= d1 + 1e-9; v += st) out.push(+v.toFixed(6));
  return out;
}
const msTick = v => v >= 1000 ? (v / 1000) + " s" : v + " ms";
const rateTick = v => v >= 1e6 ? (v / 1e6) + "M" : v >= 1000 ? (v / 1000) + "k" : String(v);
function decadeFloor(v) { return v > 0 ? Math.pow(10, Math.floor(Math.log10(v))) : 1; }
function decadeCeil(v) { return v > 0 ? Math.pow(10, Math.ceil(Math.log10(v))) : 10; }
/* a log rate domain on 1-2-5 steps with some room above the highest value */
function rateDomain(vals) {
  const lo = Math.min(...vals), hi = Math.max(...vals);
  const lo2 = [1, 2, 5].map(m => m * decadeFloor(lo)).filter(v => v <= lo).pop() || decadeFloor(lo);
  const hi2 = [1, 2, 5, 10].map(m => m * decadeFloor(hi)).find(v => v >= hi * 1.15) || decadeCeil(hi);
  return [lo2, hi2];
}
const latDomain = vals => vals.length ? [decadeFloor(Math.min(...vals)), decadeCeil(Math.max(...vals))] : [1, 1000];

/* log / linear switch for a chart's throughput axis; latency stays on a log scale. Each target is a mounted chart
   box that reads its own _lin flag. */
let scaleN = 0;
function scaleToggle(row, targets) {
  const g = H("div", { class: "scale-tg", role: "group", "aria-label": "Throughput axis scale" }, row);
  H("span", null, g, "Throughput axis");
  const seg = H("span", { class: "seg" }, g);
  const id = "scale-" + (++scaleN);
  const bs = [["log", "Log"], ["lin", "Linear"]].map(([v, l]) => {
    const b = H("button", { type: "button", id: id + "-" + v, "aria-pressed": v === "log" ? "true" : "false" }, seg, l);
    b.addEventListener("click", () => {
      for (const x of bs) x.setAttribute("aria-pressed", x === b ? "true" : "false");
      for (const t of targets) { t._lin = v === "lin"; if (t._w) t._draw(t._w); }
    });
    return b;
  });
}
const scaleRow = parent => H("div", { class: "scale-row" }, parent);

/* responsive rendering: every chart redraws when its box changes width */
const RO = new ResizeObserver(entries => {
  for (const e of entries) {
    const el = e.target, w = Math.round(e.contentRect.width);
    if (w > 0 && w !== el._w) { el._w = w; el._draw(w); }
  }
});
function mount(el, draw) { el._draw = w => { el.replaceChildren(); draw(w); }; RO.observe(el); }

/* ------------------------------------------------------------------ pass / fail */
/* a search step keeps the harness's verdict; a low or high point is judged here with the search's limit */
function passOf(p, limit) {
  if (p.ps != null && p.k !== "low" && p.k !== "high") return p.ps;
  if (!p.sch) return false;
  const lost = (p.f || 0) + (p.d || 0) + (p.u || 0);
  return p.ok >= 0.99 * p.sch && lost === 0 && limit != null && p.p99 != null && p.p99 <= limit;
}
/* a low or high point fails if it misses the max-search pass criteria with that workload's own search limit
   (WORKLOAD.md §3.2); returns null when it passes, else the reason */
function pointWhy(p, limit) {
  if (!p || limit == null) return null;
  const why = [];
  const lost = (p.f || 0) + (p.d || 0) + (p.u || 0);
  if (p.sch && p.ok < 0.99 * p.sch) why.push("under 99% succeeded");
  if (lost) why.push("requests failed or dropped");
  if (p.p99 == null || p.p99 > limit) why.push(`p99 above the ${fMs(limit)} limit`);
  return why.length ? why.join(", ") : null;
}
const failTag = (parent, why) => { if (why) H("span", { class: "failed-tag", title: "Failed: " + why }, parent, "FAILED"); };
const KIND = { ref: "reference step", up: "ramp step", down: "ramp step, down", confirm: "confirmation step", bisect: "bisection step", extend: "extension step", low: "low point", high: "high point" };
const kindLabel = p => (KIND[p.k] || p.k || "") + (p.ms ? ", " + fDur(p.ms) + (p.held ? " held" : "") : p.k === "low" || p.k === "high" ? ", 5 min" : "");
function pointRows(sys, p, wl) {
  const rows = [
    { color: C(sys), value: fMs(p.p50), label: "p50" },
    { color: C(sys), value: fMs(p.p99), label: "p99" },
    ...tputRows(p.th, wl, sys, "throughput"),
    { value: p.sch ? fInt(p.ok) + " of " + fInt(p.sch) : fInt(p.ok), label: "succeeded" }
  ];
  if (p.f) rows.push({ color: "var(--bad)", value: fInt(p.f), label: "failed" });
  if (p.d) rows.push({ color: "var(--bad)", value: fInt(p.d), label: "dropped by the generator" });
  if (p.why) rows.push({ color: "var(--bad)", value: "FAILED", label: p.why });
  return rows;
}

/* ------------------------------------------------------------------ latency against rate */
/* cfg: { series: [{ sys, pts: [{ x, p50, p99, pass, k, held, none, ... }], max }], xd, yd, wl, xType ("lin" for a
   fixed linear axis, e.g. minutes), xTicks, xFmt, xTitle, yTitle, height, maxFmt, tipX,
   rowsFn, noteFn, aria }. The throughput axis is log unless the box's toggle set _lin; then it runs from 0 to the
   highest rate drawn. */
function latencyChart(host, cfg) {
  mount(host, W => {
    const narrow = W < 460;
    // a second x-axis line converts workflows/s to steps/s
    const xSub = !cfg.xTitle && STEPS[cfg.wl] ? "× " + STEPS[cfg.wl] + " = steps/s (Temporal: activities/s)" : null;
    const H0 = (cfg.height || (narrow ? 250 : 290)) + (xSub ? 12 : 0);
    const m = { l: 64, r: 10, t: 12, b: xSub ? 50 : 38 };
    const lin = !!host._lin, xLog = cfg.xType !== "lin" && !lin;
    const xHi = Math.max(...cfg.series.flatMap(s => s.pts.filter(p => p.none || (p.p50 != null && p.p99 != null)).map(p => p.x)));
    const linMax = isFinite(xHi) && xHi > 0 ? xHi : cfg.xd[1];
    const xs = xLog ? logScale(cfg.xd[0], cfg.xd[1], m.l, W - m.r) : cfg.xType === "lin" ? linScale(cfg.xd[0], cfg.xd[1], m.l, W - m.r) : linScale(0, linMax, m.l, W - m.r);
    // max labels along the top, in rows that don't collide
    const labels = [];
    for (const s of cfg.series) if (s.max != null) {
      const txt = (cfg.maxFmt || (v => "max " + fTput(v, cfg.wl, s.sys)))(s.max);
      labels.push({ s, x: xs(s.max), w: txt.length * 6.3 + 14, txt });
    }
    labels.sort((a, b) => a.x - b.x);
    const rowsEnd = [];
    for (const L of labels) {
      const x0 = Math.min(Math.max(L.x - L.w / 2, m.l - 40), W - L.w);
      let r = 0;
      while (rowsEnd[r] != null && rowsEnd[r] > x0 - 6) r++;
      rowsEnd[r] = x0 + L.w; L.row = r; L.x0 = x0;
    }
    m.t += rowsEnd.length * 15;
    const Hh = H0 + rowsEnd.length * 15;
    const ys = logScale(cfg.yd[0], cfg.yd[1], Hh - m.b, m.t);
    const svg = S("svg", { viewBox: `0 0 ${W} ${Hh}`, height: Hh, role: "img", "aria-label": (cfg.aria || "Latency against rate") + (cfg.xType === "lin" ? "" : lin ? ", linear rate axis" : ", log rate axis") }, host);
    const g = S("g", null, svg);
    for (const v of logTicks(cfg.yd[0], cfg.yd[1], [1])) {
      S("line", { x1: m.l, x2: W - m.r, y1: ys(v), y2: ys(v), class: "svg-grid" }, g);
      T(g, m.l - 6, ys(v) + 3.5, msTick(v), "svg-tick", "end");
    }
    const yMid = (m.t + Hh - m.b) / 2;
    T(g, 12, yMid, cfg.yTitle || "Latency (log scale)", "svg-title", "middle", { transform: `rotate(-90 12 ${yMid})` });
    let xt;
    if (xLog) xt = narrow ? logTicks(cfg.xd[0], cfg.xd[1], [1]) : (cfg.xTicks || logTicks(cfg.xd[0], cfg.xd[1], [1, 2, 5]));
    else if (cfg.xType === "lin") xt = cfg.xTicks || linTicks(cfg.xd[0], cfg.xd[1], 6);
    else xt = linTicks(0, linMax, narrow ? 3 : 5);
    for (const v of xt) {
      S("line", { x1: xs(v), x2: xs(v), y1: m.t, y2: Hh - m.b, class: "svg-grid" }, g);
      T(g, xs(v), Hh - m.b + 14, (cfg.xFmt || rateTick)(v), "svg-tick", "middle");
    }
    S("line", { x1: m.l, x2: W - m.r, y1: Hh - m.b, y2: Hh - m.b, class: "svg-axis" }, g);
    const xTitle = cfg.xTitle || "Offered rate (" + wfUnit(cfg.wl) + ", log scale)";
    T(g, (m.l + W - m.r) / 2, Hh - (xSub ? 18 : 6), xLog || cfg.xType === "lin" ? xTitle : xTitle.replace(/[,;] log scale\)/, ")"), "svg-title", "middle");
    if (xSub) T(g, (m.l + W - m.r) / 2, Hh - 5, xSub, "svg-tick", "middle");
    const clipY = v => Math.min(Math.max(v, cfg.yd[0]), cfg.yd[1]);
    // series: p50 line and p99 band edge, solid up to the max and faded above it. Where two steps share a rate
    // (a 60 s ramp step and the held step at the same rate), the line follows the held one.
    for (const s of cfg.series) {
      const pts = s.pts.filter(p => p.p50 != null && p.p99 != null).sort((a, b) => a.x - b.x);
      s._pts = pts;
      s._void = s.pts.filter(p => p.none);
      if (!pts.length) continue;
      const byX = new Map();
      for (const p of pts) { const q = byX.get(p.x); if (!q || (p.held && !q.held)) byX.set(p.x, p); }
      const line = [...byX.values()];
      const cut = s.max != null ? s.max : Infinity;
      for (const [arr, op] of [[line.filter(p => p.x <= cut), 1], [line.filter(p => p.x >= cut), 0.38]]) {
        if (arr.length < 2) continue;
        const top = arr.map(p => `${xs(p.x)},${ys(clipY(p.p99))}`).join(" ");
        const bot = arr.slice().reverse().map(p => `${xs(p.x)},${ys(clipY(p.p50))}`).join(" ");
        S("polygon", { points: top + " " + bot, style: `fill:${C(s.sys)};opacity:${0.11 * op + (op < 1 ? 0.02 : 0)}` }, g);
        S("polyline", { points: top, style: `fill:none;stroke:${C(s.sys)};stroke-width:1.1;opacity:${0.75 * op}`, "stroke-linejoin": "round" }, g);
        S("polyline", { points: arr.map(p => `${xs(p.x)},${ys(clipY(p.p50))}`).join(" "), style: `fill:none;stroke:${C(s.sys)};stroke-width:2;opacity:${op}`, "stroke-linejoin": "round", "stroke-linecap": "round" }, g);
      }
      // every point: a p50 to p99 whisker
      for (const p of pts) {
        const op = p.x > cut ? 0.4 : 1;
        S("line", { x1: xs(p.x), x2: xs(p.x), y1: ys(clipY(p.p50)), y2: ys(clipY(p.p99)), style: `stroke:${C(s.sys)};stroke-width:1;opacity:${0.55 * op}` }, g);
        S("line", { x1: xs(p.x) - 3, x2: xs(p.x) + 3, y1: ys(clipY(p.p99)), y2: ys(clipY(p.p99)), style: `stroke:${C(s.sys)};stroke-width:1.2;opacity:${0.8 * op}` }, g);
      }
    }
    // max rules + labels
    for (const L of labels) {
      const s = L.s, pts = s._pts || [];
      const mp = pts.find(p => p.x === s.max && p.held) || pts.find(p => p.x === s.max) || pts.reduce((a, p) => (!a || Math.abs(p.x - s.max) < Math.abs(a.x - s.max)) ? p : a, null);
      const ly = 12 + L.row * 15;
      S("line", { x1: L.x, x2: L.x, y1: ly + 5, y2: mp ? ys(clipY(mp.p99)) - 5 : Hh - m.b, style: `stroke:${C(s.sys)};stroke-width:1;opacity:0.7` }, g);
      marker(g, s.sys, L.x0 + 5, ly, 3.6, true, { ring: 2 });
      T(g, L.x0 + 13, ly + 3.6, L.txt, "svg-label-strong");
    }
    // steps where no request succeeded: an X on the top edge
    for (const s of cfg.series) for (const p of (s._void || [])) {
      const x = xs(p.x), y = m.t + 1;
      S("line", { x1: x - 3.5, x2: x + 3.5, y1: y - 3.5, y2: y + 3.5, style: `stroke:${C(s.sys)};stroke-width:1.8` }, g);
      S("line", { x1: x - 3.5, x2: x + 3.5, y1: y + 3.5, y2: y - 3.5, style: `stroke:${C(s.sys)};stroke-width:1.8` }, g);
      hover(S("circle", { cx: x, cy: y, r: 11, class: "hit" }, g), ev => showTip(ev, `${sysLong(s.sys)} · ${cfg.tipX ? cfg.tipX(p) : fTput(p.x, cfg.wl, s.sys)}`, [
        { color: "var(--bad)", value: "0 of " + fInt(p.sch), label: "succeeded" },
        { value: fInt((p.f || 0) + (p.d || 0)), label: "failed or dropped" }
      ], kindLabel(p) + " · no request succeeded"));
    }
    // markers on top; a held step gets a ring
    for (const s of cfg.series) for (const p of (s._pts || [])) {
      const isMax = s.max != null && p.x === s.max && (p.held || !(s._pts || []).some(q => q.x === p.x && q.held));
      const op = p.x > (s.max != null ? s.max : Infinity) ? 0.55 : 1;
      if (p.held) heldRing(g, s.sys, xs(p.x), ys(clipY(p.p50)), isMax ? 5.2 : 3.9, op);
      marker(g, s.sys, xs(p.x), ys(clipY(p.p50)), isMax ? 5.2 : 3.9, p.pass, { op, sw: isMax ? 2.2 : 1.6 });
      hover(S("circle", { cx: xs(p.x), cy: ys(clipY(p.p50)), r: 11, class: "hit" }, g), ev => showTip(ev, `${sysLong(s.sys)} · ${cfg.tipX ? cfg.tipX(p) : fTput(p.x, cfg.wl, s.sys)}`,
        (cfg.rowsFn || ((sy, pt) => pointRows(sy, pt, cfg.wl)))(s.sys, p),
        cfg.noteFn ? cfg.noteFn(s, p) : kindLabel(p) + (p.pass ? " · passed" : (p.k === "low" || p.k === "high" ? " · FAILED" : " · failed")) + (isMax ? " · the max" : "")));
    }
  });
}

/* ------------------------------------------------------------------ one max search, step by step */
/* e: a matrix entry's max ({ rate, steps, seq, hold }); every step in the order it ran (seq when the other charts
   leave some out), without the reference step. Bars to each step's rate; filled = passed, hollow = failed; a held
   step has a wide bar and a ring. */
function ladderChart(host, e, sys, wl) {
  const steps = (e.seq || e.steps).filter(s => s.k !== "ref");
  mount(host, W => {
    const narrow = W < 460;
    const Hh = 200, ml = 52, mr = 10, mt = 36, mb = narrow ? 30 : 42;
    const svg = S("svg", { viewBox: `0 0 ${W} ${Hh}`, height: Hh, role: "img", "aria-label": `Max search steps for ${sysLong(sys)} ${WLID[wl]}` }, host);
    const xs = linScale(-0.5, steps.length - 0.5, ml, W - mr);
    const top = niceTop(Math.max(...steps.map(s => s.r)) * 1.08, 4);
    const ys = linScale(0, top, Hh - mb, mt);
    for (const v of linTicks(0, top, 4)) {
      S("line", { x1: ml, x2: W - mr, y1: ys(v), y2: ys(v), class: v ? "svg-grid" : "svg-axis" }, svg);
      T(svg, ml - 6, ys(v) + 3.5, rateTick(v), "svg-tick", "end");
    }
    T(svg, 4, 10, wfUnit(wl) + (STEPS[wl] ? ` (× ${STEPS[wl]} = ${stepUnit(sys)})` : ""), "svg-tick");
    if (e.rate) {
      // the max: a rule at its rate, labelled above the plot so the label never sits on a step
      S("line", { x1: ml, x2: W - mr, y1: ys(e.rate), y2: ys(e.rate), style: `stroke:${C(sys)};stroke-width:1;opacity:0.6` }, svg);
      S("line", { x1: W - mr - 16, x2: W - mr, y1: 20, y2: 20, style: `stroke:${C(sys)};stroke-width:1;opacity:0.6` }, svg);
      T(svg, W - mr - 20, 23.5, "max " + fTput(e.rate, wl, sys), "svg-label-strong", "end");
    }
    const short = { up: "ramp", down: "down", confirm: "hold", bisect: "bisect", extend: "ext" };
    steps.forEach((s, i) => {
      const x = xs(i), y = ys(s.r);
      S("line", { x1: x, x2: x, y1: ys(0), y2: y, style: `stroke:${C(sys)};stroke-width:${s.held ? 7 : 2};opacity:${s.held ? 0.22 : 0.35}` }, svg);
      if (s.held) heldRing(svg, sys, x, y, 4.5);
      marker(svg, sys, x, y, 4.5, s.ps);
      T(svg, x, Hh - mb + 13, short[s.k] || s.k, "svg-tick", "middle");
      if (!narrow && s.ms) T(svg, x, Hh - mb + 25, fDur(s.ms), "svg-tick", "middle");
      hover(S("circle", { cx: x, cy: y, r: 12, class: "hit" }, svg), ev => showTip(ev, `Step ${i + 1}: ${fTput(s.r, wl, sys)}`, [
        { color: C(sys), value: fMs(s.p50), label: "p50" }, { color: C(sys), value: fMs(s.p99), label: "p99" },
        { value: s.sch ? fInt(s.ok) + " of " + fInt(s.sch) : "–", label: "succeeded" }
      ], kindLabel(s) + (s.ps ? " · passed" : " · failed")));
    });
  });
}

/* ------------------------------------------------------------------ completed share per minute (S2) */
/* list: [{ sys, d }] with d.series (per-minute rows) and d.rows (the windows, for the offered rate) */
function shareChart(box, list) {
  const minutes = Math.max(1, ...list.map(({ d }) => d.series ? d.series.rows.filter(r => r[0] >= 0).length : 0));
  mount(box, W => {
    const Hh = 130, m = { l: 50, r: 10, t: 8, b: 26 };
    const svg = S("svg", { viewBox: `0 0 ${W} ${Hh}`, height: Hh, role: "img", "aria-label": "Completed share per minute" }, box);
    const xs = linScale(0, minutes, m.l, W - m.r), ys = linScale(0, 125, Hh - m.b, m.t);
    for (const v of [0, 50, 100]) { S("line", { x1: m.l, x2: W - m.r, y1: ys(v), y2: ys(v), class: v ? "svg-grid" : "svg-axis" }, svg); T(svg, m.l - 6, ys(v) + 3.5, v + "%", "svg-tick", "end"); }
    for (const v of linTicks(0, minutes, 4)) T(svg, xs(v), Hh - m.b + 14, String(v), "svg-tick", "middle");
    const rowsBy = {};
    for (const { sys, d } of list) {
      if (!d.series) continue;
      const off = d.rows[0].off, ci = d.series.cols.indexOf("completed");
      const pts = d.series.rows.filter(r => r[0] >= 0 && r[0] < minutes * 60).map(r => [r[0] / 60 + 0.5, Math.min(125, 100 * r[ci] / off)]);
      rowsBy[sys] = pts;
      S("polyline", { points: pts.map(([x, y]) => `${xs(x)},${ys(y)}`).join(" "), style: `fill:none;stroke:${C(sys)};stroke-width:1.6;stroke-linejoin:round` }, svg);
    }
    const cross = S("line", { x1: 0, x2: 0, y1: m.t, y2: Hh - m.b, style: "stroke:var(--ink-3);stroke-width:1", visibility: "hidden" }, svg);
    const ov = S("rect", { x: m.l, y: m.t, width: W - m.l - m.r, height: Hh - m.t - m.b, class: "hit" }, svg);
    ov.addEventListener("pointermove", ev => {
      const r = svg.getBoundingClientRect(), x = (ev.clientX - r.left) * (W / r.width);
      const minute = Math.max(0, Math.min(minutes - 1, Math.floor((x - m.l) / (W - m.l - m.r) * minutes)));
      cross.setAttribute("x1", xs(minute + 0.5)); cross.setAttribute("x2", xs(minute + 0.5)); cross.setAttribute("visibility", "visible");
      const rows = list.map(({ sys }) => { const pt = rowsBy[sys] && rowsBy[sys][minute]; return pt ? { color: C(sys), value: Math.round(pt[1]) + "%", label: sysLong(sys) } : null; }).filter(Boolean);
      showTip(ev, `Minute ${minute + 1}`, rows);
    });
    ov.addEventListener("pointerleave", () => { cross.setAttribute("visibility", "hidden"); hideTip(); });
  });
}

/* ------------------------------------------------------------------ time series (S3, S4, F1, F2) */
/* Offered rate (step line), accepted submissions (asynchronous runs), completions (system colour), the steps the app
   pods executed (measured, dashed, ÷ steps per workflow), failures (red area), and for asynchronous runs the backlog
   in a lower strip. Kills, joins and node cuts are vertical markers. opt.phaseLabel(phase) names each phase. */
function tsChart(host, run, sys, test, opt) {
  opt = opt || {};
  const async = run.cols.includes("accepted");
  const ci = n => run.cols.indexOf(n);
  const rows = run.rows, phases = run.phases, wl = wlKey(run.wl), per = STEPS[wl];
  const plabel = p => (opt.phaseLabel ? opt.phaseLabel(p) : null) || p.name;
  mount(host, W => {
    const narrow = W < 460;
    const Hm = narrow ? 200 : 220, Hb = async ? 92 : 0, gap = async ? 20 : 0;
    const m = { l: 52, r: 10, t: 24, b: 30 };
    const Hh = m.t + Hm + gap + Hb + m.b;
    const svg = S("svg", { viewBox: `0 0 ${W} ${Hh}`, height: Hh, role: "img", "aria-label": `${test} time series for ${sysLong(sys)}` }, host);
    const t0 = opt.t0 != null ? opt.t0 : rows[0][0], t1 = opt.t1 != null ? opt.t1 : rows[rows.length - 1][0] + run.step;
    const xs = linScale(t0, t1, m.l, W - m.r);
    let vmax = Math.max(...phases.map(p => p.off), opt.vmax || 0);
    for (const r of rows) for (const n of ["completed", "accepted", "failed"]) { const i = ci(n); if (i > 0 && r[i] != null) vmax = Math.max(vmax, r[i]); }
    // measured step executions per second, divided by the steps per workflow so they share the workflows/s scale
    const sps = run.stepsps && per ? run.stepsps.rows.filter(r => r[0] >= t0 && r[0] <= t1) : null;
    if (sps) for (const r of sps) vmax = Math.max(vmax, r[1] / per);
    const yTop = niceTop(vmax * 1.05, 4);
    const yB = m.t + Hm, bottom = yB + gap + Hb;
    const ys = linScale(0, yTop, yB, m.t);
    phases.forEach((p, i) => {
      if (p.name === "warmup") {
        S("rect", { x: xs(Math.max(t0, p.start)), y: m.t, width: Math.max(0, xs(p.end) - xs(Math.max(t0, p.start))), height: bottom - m.t, style: "fill:var(--tint);opacity:0.7" }, svg);
        if (!narrow) T(svg, xs(Math.max(t0, p.start)) + 3, m.t - 6, "warmup", "svg-phase");
        return;
      }
      if (i > 0) S("line", { x1: xs(p.start), x2: xs(p.start), y1: m.t - 14, y2: bottom, style: "stroke:var(--rule-2);stroke-width:1" }, svg);
      const lab = plabel(p);
      if (xs(p.end) - xs(p.start) > lab.length * 5.6 + 6) T(svg, xs(p.start) + 4, m.t - 6, lab, "svg-phase");
    });
    for (const v of linTicks(0, yTop, 4)) {
      S("line", { x1: m.l, x2: W - m.r, y1: ys(v), y2: ys(v), class: v ? "svg-grid" : "svg-axis" }, svg);
      T(svg, m.l - 6, ys(v) + 3.5, rateTick(v), "svg-tick", "end");
    }
    { const yu = (m.t + yB) / 2; T(svg, 10, yu, wfUnit(wl) + (per ? ` (× ${per} = ${stepUnit(sys)})` : ""), "svg-tick", "middle", { transform: `rotate(-90 10 ${yu})` }); }
    const span = (t1 - t0) / 60, every = span > 90 ? 15 : span > 40 ? 5 : span > 16 ? 2 : 1, minuteTicks = [];
    for (let mm = Math.ceil(t0 / 60 / every) * every; mm * 60 <= t1; mm += every) minuteTicks.push(mm);
    for (const mm of minuteTicks) T(svg, xs(mm * 60), bottom + 14, mm + (mm === minuteTicks[minuteTicks.length - 1] ? " min" : ""), "svg-tick", "middle");
    // offered rate: a step line over the phases
    let d = "";
    for (const p of phases) d += (d ? "L" : "M") + `${xs(Math.max(t0, p.start))},${ys(p.off)}H${xs(Math.min(t1, p.end))}`;
    S("path", { d, style: "fill:none;stroke:var(--ink-3);stroke-width:1.2;opacity:0.9" }, svg);
    const fi = ci("failed");
    if (fi > 0 && rows.some(r => r[fi] > 0)) {
      let a = `M${xs(rows[0][0])},${yB}`;
      for (const r of rows) a += `L${xs(r[0])},${ys(r[fi])}L${xs(r[0] + run.step)},${ys(r[fi])}`;
      S("path", { d: a + `L${xs(rows[rows.length - 1][0] + run.step)},${yB}Z`, style: "fill:var(--bad);opacity:0.22" }, svg);
      S("polyline", { points: rows.map(r => `${xs(r[0] + run.step / 2)},${ys(r[fi])}`).join(" "), style: "fill:none;stroke:var(--bad);stroke-width:1.2;opacity:0.9" }, svg);
    }
    if (async) S("polyline", { points: rows.map(r => `${xs(r[0] + run.step / 2)},${ys(r[ci("accepted")])}`).join(" "), style: "fill:none;stroke:var(--ink);stroke-width:1.4;opacity:0.75", "stroke-linejoin": "round" }, svg);
    if (sps) S("polyline", { points: sps.map(r => `${xs(r[0])},${ys(r[1] / per)}`).join(" "), style: `fill:none;stroke:${C(sys)};stroke-width:1.4;stroke-dasharray:4 3;opacity:0.9`, "stroke-linejoin": "round" }, svg);
    S("polyline", { points: rows.map(r => `${xs(r[0] + run.step / 2)},${ys(r[ci("completed")])}`).join(" "), style: `fill:none;stroke:${C(sys)};stroke-width:2`, "stroke-linejoin": "round" }, svg);
    if (async) {
      const bi = ci("backlog");
      const bTop = niceTop(Math.max(1, opt.bmax || 0, ...rows.map(r => r[bi] || 0)) * 1.05, 2);
      const y0 = yB + gap, ysb = linScale(0, bTop, y0 + Hb, y0 + 6);
      for (const v of [0, bTop / 2, bTop]) { S("line", { x1: m.l, x2: W - m.r, y1: ysb(v), y2: ysb(v), class: v ? "svg-grid" : "svg-axis" }, svg); T(svg, m.l - 6, ysb(v) + 3.5, rateTick(v), "svg-tick", "end"); }
      T(svg, m.l + 4, y0 + 4, "backlog: accepted, not yet completed", "svg-phase");
      let a = `M${xs(rows[0][0])},${ysb(0)}`;
      for (const r of rows) if (r[bi] != null) a += `L${xs(r[0] + run.step)},${ysb(r[bi])}`;
      S("path", { d: a + `L${xs(rows[rows.length - 1][0] + run.step)},${ysb(0)}Z`, style: `fill:${C(sys)};opacity:0.16` }, svg);
      S("polyline", { points: rows.filter(r => r[bi] != null).map(r => `${xs(r[0] + run.step)},${ysb(r[bi])}`).join(" "), style: `fill:none;stroke:${C(sys)};stroke-width:1.4` }, svg);
    }
    // events: joins, kills, node cuts and returns
    for (const f of run.faults.filter(f => f.kind === "join")) {
      S("line", { x1: xs(f.t), x2: xs(f.t), y1: m.t, y2: bottom, style: "stroke:var(--ink);stroke-width:1.2" }, svg);
      T(svg, xs(f.t) + 4, m.t + 10, f.server != null ? `join: ${f.server} server` + (f.app ? ` + ${f.app} app nodes` : " nodes") : `${f.nodes || 3} nodes join`, "svg-label-strong");
    }
    const kills = run.faults.filter(f => f.kind === "kill");
    const killTimes = [...new Set(kills.map(f => Math.round(f.t / 5) * 5))];
    for (const kt of killTimes) S("line", { x1: xs(kt), x2: xs(kt), y1: yB - 8, y2: yB, style: "stroke:var(--ink);stroke-width:1.5" }, svg);
    if (killTimes.length === 1) {
      S("line", { x1: xs(killTimes[0]), x2: xs(killTimes[0]), y1: m.t, y2: yB, style: "stroke:var(--ink);stroke-width:1" }, svg);
      T(svg, xs(killTimes[0]) + 4, m.t + 10, `${kills.length} pods killed`, "svg-label-strong");
    } else if (killTimes.length > 1) T(svg, xs(killTimes[0]) + 2, yB - 12, `${kills.length} kills, one pod each`, "svg-label-strong");
    const allCuts = run.faults.filter(f => f.kind === "cut");
    for (const f of allCuts.filter((f, i, a) => a.findIndex(g => Math.abs(g.t - f.t) < 5) === i)) {
      S("line", { x1: xs(f.t), x2: xs(f.t), y1: m.t, y2: bottom, style: "stroke:var(--ink);stroke-width:1.2" }, svg);
      T(svg, xs(f.t) + 4, m.t + 10, allCuts.length > 1 ? `${allCuts.length} nodes cut` : "node cut", "svg-label-strong");
      if (f.restore && f.t + f.restore < t1) {
        const tb = f.t + f.restore;
        S("line", { x1: xs(tb), x2: xs(tb), y1: m.t, y2: bottom, style: "stroke:var(--ink);stroke-width:1.2" }, svg);
        T(svg, xs(tb) + 4, m.t + 10, "node back", "svg-label-strong");
      }
    }
    // crosshair and tooltip
    const cross = S("line", { x1: 0, x2: 0, y1: m.t, y2: bottom, style: "stroke:var(--ink-2);stroke-width:1", visibility: "hidden" }, svg);
    const ov = S("rect", { x: m.l, y: m.t, width: W - m.l - m.r, height: bottom - m.t, class: "hit" }, svg);
    ov.addEventListener("pointermove", ev => {
      const r = svg.getBoundingClientRect(), x = (ev.clientX - r.left) * (W / r.width);
      const t = t0 + (x - m.l) / (W - m.l - m.r) * (t1 - t0);
      const idx = Math.max(0, Math.min(rows.length - 1, Math.floor((t - rows[0][0]) / run.step)));
      const row = rows[idx];
      cross.setAttribute("x1", xs(row[0] + run.step / 2)); cross.setAttribute("x2", xs(row[0] + run.step / 2)); cross.setAttribute("visibility", "visible");
      const ph = phases.find(p => row[0] >= p.start - 1 && row[0] < p.end) || phases[phases.length - 1];
      const wfv = v => fRate(v) + " " + wfUnit(wl), inSteps = (v, lab) => per ? lab + " · " + fStepsOf(v, wl) + " " + stepUnit(sys) : lab;
      const out = [{ color: "var(--ink-3)", value: wfv(ph.off), label: inSteps(ph.off, "offered") }];
      if (async) out.push({ color: "var(--ink)", value: wfv(row[ci("accepted")]), label: inSteps(row[ci("accepted")], "accepted submissions") });
      out.push({ color: C(sys), value: wfv(row[ci("completed")]), label: inSteps(row[ci("completed")], "completed") });
      if (sps && sps.length) {
        const tm = row[0] + run.step / 2, sp = sps.reduce((a, r) => Math.abs(r[0] - tm) < Math.abs(a[0] - tm) ? r : a);
        out.push({ color: C(sys), value: fRate(sp[1]) + " " + stepUnit(sys), label: `executed by the app pods, measured (${run.stepsps.win} s mean; ÷ ${per} = ${fRate(sp[1] / per)} ${wfUnit(wl)})` });
      }
      out.push({ color: "var(--bad)", value: run.failKind === "final" ? wfv(row[ci("failed")]) : fRate(row[ci("failed")]) + " attempts/s", label: run.failKind === "final" ? "failed for good (not accepted in time, or never completed), by scheduled time" : async ? "failed submission attempts" : "failed attempts" });
      if (ci("retried") > 0 && row[ci("retried")]) out.push({ value: fRate(row[ci("retried")]) + " attempts/s", label: "submission errors, retried" });
      if (ci("resent") > 0 && row[ci("resent")]) out.push({ value: fRate(row[ci("resent")]) + " attempts/s", label: "re-sent after 10, 20 or 30 s without an answer" });
      if (!async && ci("reattach") > 0 && row[ci("reattach")]) out.push({ value: fRate(row[ci("reattach")]) + " attempts/s", label: "re-attaches (not failures)" });
      if (async) out.push({ color: C(sys), value: fInt(row[ci("backlog")]), label: "backlog" });
      const tt = row[0];
      showTip(ev, `${tt < 0 ? "−" : ""}${Math.floor(Math.abs(tt) / 60)}:${String(Math.abs(tt) % 60).padStart(2, "0")} · ${plabel(ph)}`, out, `${run.step} s average`);
    });
    ov.addEventListener("pointerleave", () => { cross.setAttribute("visibility", "hidden"); hideTip(); });
  });
}

/* ------------------------------------------------------------------ panels, legends, tables */
function panel(parent, prof, opts) {
  const p = H("div", { class: "panel" }, parent);
  const h = H("div", { class: "panel-h" }, p);
  H("h4", null, h, (opts && opts.title) || PROFNAME[prof] || prof);
  H("span", { class: "meta" }, h, (opts && opts.meta) || PROFMETA[prof] || "");
  return p;
}
/* a panel without data: "Not part of the test" when the message says so, else "Not run yet" */
function pendingPanel(parent, prof, msg, title) {
  const p = panel(parent, prof, { title });
  p.classList.add("empty");
  const inner = H("div", null, H("div", { class: "pending" }, p));
  H("b", null, inner, /^Not part/.test(msg) ? "Not part of the test" : "Not run yet");
  H("span", null, inner, msg);
  return p;
}
function legend(parent, systems, extras) {
  const L = H("div", { class: "legend" }, parent);
  for (const s of systems) { const sp = H("span", null, L); sp.appendChild(keySvg(s, 13)); H("span", null, sp, sysLong(s)); }
  if (extras && extras.length) {
    H("i", { class: "sep" }, L);
    for (const e of extras) { const sp = H("span", null, L); sp.appendChild(e.svg); H("span", null, sp, e.label); }
  }
  return L;
}
function glyph(kind) {
  const svg = S("svg", { width: 26, height: 14, viewBox: "0 0 26 14", "aria-hidden": "true" });
  const ink = "var(--ink-2)";
  if (kind === "band") {
    S("rect", { x: 1, y: 2, width: 24, height: 10, style: "fill:var(--ink-3);opacity:0.18" }, svg);
    S("line", { x1: 1, x2: 25, y1: 2, y2: 2, style: `stroke:${ink};stroke-width:1` }, svg);
    S("line", { x1: 1, x2: 25, y1: 12, y2: 12, style: `stroke:${ink};stroke-width:2` }, svg);
  } else if (kind === "hollow") {
    S("circle", { cx: 13, cy: 7, r: 4, style: `fill:var(--sheet);stroke:${ink};stroke-width:1.6` }, svg);
  } else if (kind === "held") {
    S("circle", { cx: 13, cy: 7, r: 6.6, style: `fill:none;stroke:${ink};stroke-width:1;opacity:0.6` }, svg);
    S("circle", { cx: 13, cy: 7, r: 3.8, style: `fill:${ink}` }, svg);
  } else if (kind === "faded") {
    S("line", { x1: 1, x2: 25, y1: 7, y2: 7, style: `stroke:${ink};stroke-width:2;opacity:0.38` }, svg);
  } else if (kind === "max") {
    S("line", { x1: 13, x2: 13, y1: 1, y2: 13, style: `stroke:${ink};stroke-width:1` }, svg);
    S("circle", { cx: 13, cy: 9, r: 4.5, style: `fill:${ink};stroke:var(--sheet);stroke-width:1.5` }, svg);
  } else if (kind === "low") {
    S("line", { x1: 5, x2: 24, y1: 7, y2: 7, style: `stroke:${ink};stroke-width:1.2` }, svg);
    S("circle", { cx: 5, cy: 7, r: 3.5, style: `fill:var(--sheet);stroke:${ink};stroke-width:1.5` }, svg);
  } else if (kind === "high") {
    S("line", { x1: 5, x2: 24, y1: 7, y2: 7, style: `stroke:${ink};stroke-width:3` }, svg);
    S("circle", { cx: 5, cy: 7, r: 4, style: `fill:${ink}` }, svg);
  } else if (kind === "void") {
    S("line", { x1: 9, x2: 17, y1: 3, y2: 11, style: `stroke:${ink};stroke-width:1.8` }, svg);
    S("line", { x1: 9, x2: 17, y1: 11, y2: 3, style: `stroke:${ink};stroke-width:1.8` }, svg);
  }
  return svg;
}
const LAT_LEGEND = held => [
  { svg: glyph("band"), label: "p50 line, p99 band edge" },
  { svg: glyph("hollow"), label: "step failed" },
  ...(held ? [{ svg: glyph("held"), label: "held step (minutes, not 60 s)" }] : []),
  { svg: glyph("max"), label: "max" },
  { svg: glyph("faded"), label: "above the max" },
  { svg: glyph("void"), label: "step with no successful request" }
];
function tsLegend(parent, async, mixed, steps) {
  const L = H("div", { class: "legend" }, parent);
  const item = (svg, label) => { const sp = H("span", null, L); sp.appendChild(svg); H("span", null, sp, label); };
  const ln = (color, w, op, dash) => { const s = S("svg", { width: 22, height: 10, viewBox: "0 0 22 10" }); S("line", { x1: 1, x2: 21, y1: 5, y2: 5, style: `stroke:${color};stroke-width:${w};opacity:${op || 1}` + (dash ? ";stroke-dasharray:4 3" : "") }, s); return s; };
  item(ln("var(--ink-3)", 1.2), "offered rate");
  if (async) item(ln("var(--ink)", 1.4, 0.75), mixed ? "accepted submissions (asynchronous runs)" : "accepted submissions");
  const cs = S("svg", { width: 22, height: 10, viewBox: "0 0 22 10" });
  Object.keys(SYSNAME).slice(0, 4).forEach((s, i) => S("line", { x1: 1 + i * 5, x2: 6 + i * 5, y1: 5, y2: 5, style: `stroke:${C(s)};stroke-width:2.2` }, cs));
  item(cs, "completed (system colour)");
  if (steps) item(ln("var(--ink-2)", 1.4, 1, true), "steps executed by the app pods, measured, ÷ steps per workflow (system colour, dashed)");
  const fs = S("svg", { width: 22, height: 10, viewBox: "0 0 22 10" });
  S("rect", { x: 1, y: 3, width: 20, height: 7, style: "fill:var(--bad);opacity:0.22" }, fs);
  S("line", { x1: 1, x2: 21, y1: 3, y2: 3, style: "stroke:var(--bad);stroke-width:1.2" }, fs);
  item(fs, mixed ? "failed attempts (synchronous runs); failed for good (asynchronous runs)" : async ? "failed for good (not accepted in time, or never completed)" : "failed attempts (retried)");
  if (async) { const bs = S("svg", { width: 22, height: 10, viewBox: "0 0 22 10" }); S("rect", { x: 1, y: 3, width: 20, height: 7, style: "fill:var(--ink-3);opacity:0.3" }, bs); item(bs, mixed ? "backlog (lower strip, asynchronous runs)" : "backlog (lower strip)"); }
  return L;
}
/* a collapsed table, built when first opened */
function tableDetails(parent, label, head, rows) {
  const d = H("details", { class: "data" }, parent);
  H("summary", null, d, label);
  let built = false;
  d.addEventListener("toggle", () => {
    if (!d.open || built) return;
    built = true;
    const t = H("table", null, H("div", { class: "tbl" }, d));
    const tr = H("tr", null, H("thead", null, t));
    head.forEach((h, i) => H("th", { class: i > 1 ? "num" : null }, tr, h));
    const tb = H("tbody", null, t);
    for (const r of rows) { const row = H("tr", null, tb); r.forEach((c, i) => H("td", { class: i > 1 ? "num" : null }, row, c)); }
  });
  return d;
}
const notesList = (parent, notes) => { if (notes && notes.length) { const ul = H("ul", { class: "notes" }, parent); for (const n of notes) H("li", null, ul, n); } };
