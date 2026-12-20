/* ==================================================================== page assembly
   Reads the data set (extract.py) and the notes (notes.json, optional) and builds the sections. Every chart comes
   from charts.js; everything that names systems and workloads from config.js. */
const DATA = JSON.parse(document.getElementById("bench-data").textContent);
const NOTES = (() => { try { return JSON.parse(document.getElementById("bench-notes").textContent) || {}; } catch (e) { return {}; } })();
const SYS = DATA.systems || Object.keys(DATA.matrix);
const PROF = DATA.profiles && DATA.profiles.length ? DATA.profiles : ["ebs"];
const mx = (s, prof) => DATA.matrix[s] && DATA.matrix[s][prof];
const sfd = (t, s, prof) => DATA.sf[t] && DATA.sf[t][s] && DATA.sf[t][s][prof];
const N = (...path) => path.reduce((o, k) => o && o[k], NOTES);
const missingMsg = (test, s) => (N("missing", test) || {})[s] || (NOT_PART[test] || {})[s] || "Not run yet.";
const dShort = d => d ? fDate(d).replace(/ \d{4}$/, "") : "";
const dRange = ds => { ds = [...new Set(ds.filter(Boolean))].sort(); return !ds.length ? "" : ds.length === 1 ? dShort(ds[0]) : dShort(ds[0]) + " – " + dShort(ds[ds.length - 1]); };
const byId = id => document.getElementById(id);

/* ------------------------------------------------------------------ masthead */
function buildMast() {
  const pg = NOTES.page || {};
  byId("eyebrow").textContent = pg.eyebrow || "Durable execution benchmark · standard mode";
  byId("title").textContent = pg.title || "Restate, Temporal, DBOS and durable-nats on three availability zones";
  byId("lede").textContent = pg.lede || "The same TypeScript workloads on the same AWS hardware. Each server tier spans three availability zones, and every acknowledged write sits in two of them. Each system runs one configuration from its production docs, frozen before the first measured run. Crashes, timeouts and overloads are reported as results.";
  byId("asof").textContent = DATA.generated;
  for (const line of pg.stamp || []) H("span", null, byId("stamp"), line);
  byId("provenance").textContent = pg.provenance || "Every result comes from the latest standard-mode run of its system, storage profile and test; the status table gives the dates, and each panel the date of its run.";
  const k = byId("keys");
  for (const s of SYS) { const sp = H("span", { class: "key" }, k); sp.appendChild(keySvg(s, 13)); H("span", null, sp, sysName(s)); }
}
/* what ran, per system and profile, with the dates of the runs shown */
function buildStatus() {
  const t = H("table", null, byId("status"));
  const th = H("thead", null, t);
  const groups = [["Matrix W1–W4 and A1", null], ["S2", ["s2"]], ["S3", ["s3"]], ["S4", ["s4"]], ["F1", ["f1a", "f1b"]], ["F2", ["f2a", "f2b"]]];
  let r = H("tr", null, th);
  H("th", null, r, "");
  for (const prof of PROF) H("th", { colspan: groups.length }, r, PROFNAME[prof] || prof);
  r = H("tr", null, th);
  H("th", null, r, "System");
  for (const prof of PROF) for (const [g] of groups) H("th", null, r, g);
  const tb = H("tbody", null, t);
  for (const s of SYS) {
    const tr = H("tr", null, tb);
    sysKey(H("td", null, tr), s, true);
    for (const prof of PROF) for (const [, tests] of groups) {
      const td = H("td", null, tr);
      let dates;
      if (!tests) { const o = mx(s, prof); dates = o ? Object.values(o.w).map(e => e.date) : []; }
      else dates = tests.map(x => sfd(x, s, prof)).filter(Boolean).map(x => x.date);
      if (dates.length) H("span", { class: "chip done" }, td, dRange(dates) || "done");
      else if (tests && tests.every(x => (NOT_PART[x] || {})[s])) H("span", { class: "chip na" }, td, "not part of the test");
      else H("span", { class: "chip none" }, td, "not run");
    }
  }
}

/* ------------------------------------------------------------------ how a max is found */
function allMaxes() {
  const out = [];
  for (const s of SYS) for (const prof of PROF) { const o = mx(s, prof); if (o) for (const w of WLS) { const e = o.w[w]; if (e && e.max) out.push({ s, prof, w, e }); } }
  return out;
}
function buildKnee() {
  const host = byId("knee-text");
  const a = allMaxes(), held = a.filter(x => x.e.max.hold);
  const holdLen = fDur((held[0] && held[0].e.max.hold) || MAX_HOLD_S);
  const p = H("p", null, host);
  H("b", { style: "color:var(--ink)" }, p, "On this page. ");
  if (held.length === a.length) p.appendChild(document.createTextNode(`Every max was held for ${holdLen}.`));
  // the search drawn step by step: the one the notes name, else the first held search, else the first one
  const pick = N("ladder") ? a.find(x => x.s === NOTES.ladder.sys && x.w === NOTES.ladder.wl && (!NOTES.ladder.prof || x.prof === NOTES.ladder.prof)) : null;
  const L = pick || held.find(x => x.e.max.rate) || a.find(x => x.e.max.rate);
  const fig = byId("ladder-fig");
  if (!L) { fig.hidden = true; return; }
  const ph = H("div", { class: "panel-h" }, fig);
  H("h4", null, ph, "One max search, step by step");
  H("span", { class: "meta" }, ph, `${sysLong(L.s)} · ${WLID[L.w]} · ${PROFNAME[L.prof] || L.prof} · ${dShort(L.e.date)}`);
  ladderChart(H("div", { class: "chart" }, fig), L.e.max, L.s, L.w);
  const steps = (L.e.max.seq || L.e.max.steps).filter(x => x.k !== "ref");
  const firstFail = steps.filter(x => !x.ps && x.r > L.e.max.rate).reduce((m, x) => !m || x.r < m.r ? x : m, null);
  H("p", { class: "small muted" }, fig, (L.e.max.hold ? `Filled: the step passed; hollow: it failed. The wide bars with a ring are held steps (${fDur(L.e.max.hold)}), the others 60 s. ` : "Filled: the step passed; hollow: it failed. Every step was 60 s. ")
    + `The max is the highest rate that passed${L.e.max.hold ? " a held step" : ""}: ${fTput(L.e.max.rate, L.w, L.s)}`
    + (firstFail ? `; the lowest rate that failed above it was ${fTput(firstFail.r, L.w, L.s)}.` : ".")
    + (L.e.max.seq ? " This chart shows every step of the search; the latency charts below leave some of the steps above the max out." : ""));
}

/* ------------------------------------------------------------------ overviews */
function overviewMax() {
  const host = byId("ov-max");
  const vals = allMaxes().filter(x => x.e.max.rate).map(x => x.e.max.rate);
  if (!vals.length) return;
  const xd = rateDomain(vals);
  for (const prof of PROF) {
    if (!SYS.some(s => mx(s, prof))) { pendingPanel(host, prof, "No matrix runs yet."); continue; }
    const p = panel(host, prof);
    const tgRow = scaleRow(p);
    const t = H("table", { class: "mini" }, H("div", { class: "mini-wrap" }, p));
    const hr = H("tr", null, H("thead", null, t));
    H("th", null, hr, "");
    const axisCell = H("th", { style: "width:42%;min-width:150px" }, hr);
    for (const s of SYS) { const c = H("th", { class: "num" }, hr); sysKey(c, s); }
    const tb = H("tbody", null, t);
    const rowHosts = [];
    for (const w of WLS) {
      const tr = H("tr", null, tb);
      H("td", { class: "sys-cell mono" }, tr, WLID[w]);
      rowHosts.push([w, H("div", { class: "chart", style: "min-height:22px" }, H("td", { style: "padding-right:12px" }, tr))]);
      for (const s of SYS) {
        const td = H("td", { class: "num" }, tr);
        const o = mx(s, prof), e = o && o.w[w];
        if (e && e.max && e.max.rate) {
          H("div", { style: "color:var(--ink)" }, td, fInt(e.max.rate));
          if (STEPS[w]) H("div", { class: "sub-num" }, td, fStepsOf(e.max.rate, w) + " " + stepUnit(s));
          if (e.max.limit > 1000) H("div", { class: "sub-num" }, td, "≤ " + fMs(e.max.limit));
        } else H("span", { style: "color:var(--ink-3)" }, td, e && e.max ? "no max" : "–");
      }
    }
    const axisBox = axisCell.appendChild(H("div", { class: "chart", style: "min-height:16px" }));
    const xsFor = (el, W) => el._lin ? linScale(0, xd[1], 8, W - 8) : logScale(xd[0], xd[1], 8, W - 8);
    mount(axisBox, W => {
      const svg = S("svg", { viewBox: `0 0 ${W} 16`, height: 16 }, axisBox);
      const xs = xsFor(axisBox, W);
      for (const v of axisBox._lin ? linTicks(0, xd[1], W < 220 ? 2 : 4) : logTicks(xd[0], xd[1], W < 220 ? [1] : [1, 3])) T(svg, Math.max(xs(v), 8), 12, rateTick(v), "svg-tick", v ? "middle" : "start");
    });
    for (const [w, box] of rowHosts) {
      mount(box, W => {
        const svg = S("svg", { viewBox: `0 0 ${W} 22`, height: 22 }, box);
        const xs = xsFor(box, W);
        for (const v of box._lin ? linTicks(0, xd[1], W < 220 ? 2 : 4) : logTicks(xd[0], xd[1], [1])) S("line", { x1: xs(v), x2: xs(v), y1: 2, y2: 20, class: "svg-grid" }, svg);
        S("line", { x1: 8, x2: W - 8, y1: 11, y2: 11, class: "svg-axis" }, svg);
        for (const s of SYS) {
          const o = mx(s, prof), e = o && o.w[w];
          if (!(e && e.max && e.max.rate)) continue;
          if (e.max.hold) heldRing(svg, s, xs(e.max.rate), 11, 4.3);
          marker(svg, s, xs(e.max.rate), 11, 4.3, true);
          hover(S("circle", { cx: xs(e.max.rate), cy: 11, r: 11, class: "hit" }, svg), ev => showTip(ev, `${sysLong(s)} · ${WLID[w]}`, [
            ...tputRows(e.max.rate, w, s, "max", C(s)),
            { value: fMs(e.max.limit), label: "p99 limit of the search" },
            { value: fMs(e.max.refp50), label: "reference p50, at " + fTput(10, w, s) }
          ], (e.max.hold ? `held ${fDur(e.max.hold)}` : "60 s steps, not held") + " · " + fDate(e.date)));
        }
      });
    }
    scaleToggle(tgRow, [axisBox, ...rowHosts.map(r => r[1])]);
  }
  notesList(byId("ov-max").parentNode, N("perf", "max"));
}

function overviewLatency() {
  const host = byId("ov-lat");
  legend(byId("ov-lat-legend"), SYS, [{ svg: glyph("low"), label: "low load: p50 to p99" }, { svg: glyph("high"), label: "high load (75% of max): p50 to p99" }]);
  const vals = [];
  for (const s of SYS) for (const prof of PROF) { const o = mx(s, prof); if (o) for (const w of WLS) { const e = o.w[w]; if (e) for (const k of ["low", "high"]) if (e[k] && e[k].p50 > 0) vals.push(e[k].p50, e[k].p99); } }
  if (!vals.length) return;
  const xd = latDomain(vals);
  for (const prof of PROF) {
    if (!SYS.some(s => mx(s, prof))) { pendingPanel(host, prof, "No matrix runs yet."); continue; }
    const p = panel(host, prof);
    const box = H("div", { class: "chart" }, p);
    const rowH = 12, gap = 12, sysN = SYS.length;
    mount(box, W => {
      const ml = 40, mr = 10, mt = 6, mb = 34, groupH = sysN * rowH + gap;
      const Hh = mt + WLS.length * groupH + mb;
      const svg = S("svg", { viewBox: `0 0 ${W} ${Hh}`, height: Hh, role: "img", "aria-label": "Latency at low and high load per workload" }, box);
      const xs = logScale(xd[0], xd[1], ml, W - mr);
      for (const v of logTicks(xd[0], xd[1], [1])) {
        S("line", { x1: xs(v), x2: xs(v), y1: mt, y2: Hh - mb, class: "svg-grid" }, svg);
        T(svg, xs(v), Hh - mb + 14, msTick(v), "svg-tick", "middle");
      }
      T(svg, (ml + W - mr) / 2, Hh - 6, "Latency (log scale)", "svg-title", "middle");
      WLS.forEach((w, wi) => {
        const y0 = mt + wi * groupH;
        if (wi) S("line", { x1: 0, x2: W - mr, y1: y0 - gap / 2, y2: y0 - gap / 2, class: "svg-grid" }, svg);
        T(svg, 0, y0 + sysN * rowH / 2 + 4, WLID[w], "svg-label-strong");
        SYS.forEach((s, si) => {
          const o = mx(s, prof), e = o && o.w[w];
          if (!e) return;
          const yc = y0 + si * rowH + rowH / 2;
          const lo = e.low && e.low.p50 > 0 ? e.low : null, hi = e.high && e.high.p50 > 0 ? e.high : null, lim = e.max && e.max.limit;
          const loWhy = lo && pointWhy(lo, lim), hiWhy = hi && pointWhy(hi, lim);
          const failLabel = (pt, y) => { const x = xs(pt.p99) + 5; if (x + 34 < W - mr) T(svg, x, y + 3, "FAILED", "svg-fail"); else T(svg, xs(pt.p50) - 6, y + 3, "FAILED", "svg-fail", "end"); };
          if (lo) {
            S("line", { x1: xs(lo.p50), x2: xs(lo.p99), y1: yc - 2.5, y2: yc - 2.5, style: `stroke:${C(s)};stroke-width:1.2` }, svg);
            S("line", { x1: xs(lo.p99), x2: xs(lo.p99), y1: yc - 5, y2: yc, style: `stroke:${C(s)};stroke-width:1.2` }, svg);
            marker(svg, s, xs(lo.p50), yc - 2.5, 2.9, false, { sw: 1.3, ring: 2.5 });
            if (loWhy) failLabel(lo, yc - 2.5);
          }
          if (hi) {
            S("line", { x1: xs(hi.p50), x2: xs(hi.p99), y1: yc + 2.5, y2: yc + 2.5, style: `stroke:${C(s)};stroke-width:3;stroke-linecap:round` }, svg);
            marker(svg, s, xs(hi.p50), yc + 2.5, 3.3, true, { ring: 2.5 });
            if (hiWhy) failLabel(hi, yc + 2.5);
          }
          hover(S("rect", { x: ml, y: yc - rowH / 2, width: W - ml - mr, height: rowH, class: "hit" }, svg), ev => {
            const rows = [];
            if (lo) rows.push({ color: C(s), value: fMs(lo.p50) + " / " + fMs(lo.p99), label: `low, ${fTput(lo.off, w, s)}: p50 / p99` });
            if (loWhy) rows.push({ color: "var(--bad)", value: "FAILED", label: "low: " + loWhy });
            if (hi) rows.push({ color: C(s), value: fMs(hi.p50) + " / " + fMs(hi.p99), label: `high, ${fTput(hi.off, w, s)}: p50 / p99` });
            if (hiWhy) rows.push({ color: "var(--bad)", value: "FAILED", label: "high: " + hiWhy });
            const note = lo && (lo.f || lo.d || lo.th < lo.off * 0.98) ? `low: ${fTput(lo.th, w, s)} completed, of ${fTput(lo.off, w, s)} offered` : null;
            showTip(ev, `${sysLong(s)} · ${WLID[w]}`, rows, note);
          });
        });
      });
    });
    tableDetails(p, "Show the numbers", ["Workload", "System", "Low p50", "Low p99", "High rate", "High p50", "High p99"],
      WLS.flatMap(w => SYS.map(s => {
        const o = mx(s, prof), e = o && o.w[w];
        if (!e) return null;
        const lim = e.max && e.max.limit, fl = pt => pt && pointWhy(pt, lim) ? " FAILED" : "";
        return [WLID[w], sysLong(s), fMs(e.low && e.low.p50), fMs(e.low && e.low.p99) + fl(e.low), e.high ? fTput(e.high.off, w, s) : "–", fMs(e.high && e.high.p50), fMs(e.high && e.high.p99) + fl(e.high)];
      })).filter(Boolean));
  }
  notesList(byId("ov-lat").parentNode, N("perf", "latency"));
}

/* ------------------------------------------------------------------ workload illustrations */
function shapeSvg(w) {
  const W = 400, Hh = { w1a: 118, w1b: 118, w2a: 150, w2b: 150, w3a: 170, w4: 200, w3b: 190, a1: 160 }[w];
  const svg = S("svg", { viewBox: `0 0 ${W} ${Hh}`, role: "img", "aria-label": WLID[w] + " request shape" });
  const ink = "var(--ink-2)", dim = "var(--ink-3)";
  const mk = S("marker", { id: "arr-" + w, viewBox: "0 0 8 8", refX: 7, refY: 4, markerWidth: 6, markerHeight: 6, orient: "auto-start-reverse" }, S("defs", null, svg));
  S("path", { d: "M0,0.5L7.5,4L0,7.5Z", style: `fill:${ink}` }, mk);
  const arrow = (x1, y1, x2, y2, op) => S("line", { x1, y1, x2, y2, style: `stroke:${ink};stroke-width:1.1;opacity:${op || 1}`, "marker-end": `url(#arr-${w})` }, svg);
  const line = (x1, y1, x2, y2, extra) => S("line", Object.assign({ x1, y1, x2, y2, style: `stroke:${ink};stroke-width:1.1` }, extra || {}), svg);
  const step = (x, y, s) => {
    s = s || 14;
    S("rect", { x: x - s / 2, y: y - s / 2, width: s, height: s, rx: 2.5, style: "fill:var(--tint);stroke:var(--ink-2);stroke-width:1.1" }, svg);
    S("circle", { cx: x, cy: y + s / 2 + 4, r: 1.7, style: "fill:var(--accent)" }, svg);
  };
  const lane = (x, y, lw, h, label) => {
    S("rect", { x, y, width: lw, height: h, rx: 5, style: "fill:none;stroke:var(--rule-2);stroke-width:1" }, svg);
    T(svg, x + 6, y + 11, label, "svg-tick");
  };
  const client = (x, y) => {
    S("rect", { x: x - 18, y: y - 10, width: 36, height: 20, rx: 10, style: "fill:var(--sheet);stroke:var(--ink-2);stroke-width:1.1" }, svg);
    T(svg, x, y + 3.5, "req", "svg-label", "middle");
  };
  if (w === "w1a" || w === "w1b") {
    const n = w === "w1a" ? 3 : 10;
    lane(56, 22, 292, 74, "one execution");
    client(26, 60);
    arrow(44, 60, 66, 60);
    const x0 = 82, x1 = 332, dx = (x1 - x0) / (n - 1);
    for (let i = 0; i < n; i++) { if (i) arrow(x0 + (i - 1) * dx + 8, 60, x0 + i * dx - 9); step(x0 + i * dx, 60); }
    arrow(346, 60, 370, 60);
    T(svg, 384, 63.5, "ok", "svg-label", "middle");
    T(svg, 200, 112, `${n} durable steps in sequence`, "svg-tick", "middle");
  } else if (w === "w2a" || w === "w2b") {
    const n = w === "w2a" ? 3 : 10;
    lane(56, 10, 300, 46, "parent execution · parent pods");
    lane(56, 84, 300, 46, "branch pods · one durable call per step");
    client(26, 38);
    arrow(44, 38, 64, 38);
    const x0 = 84, x1 = 330, dx = (x1 - x0) / (n - 1);
    for (let i = 0; i < n; i++) {
      const x = x0 + i * dx;
      S("circle", { cx: x, cy: 38, r: 3, style: `fill:${ink}` }, svg);
      arrow(x, 42, x, 98, 0.8);
      step(x, 110);
      if (i < n - 1) line(x + 4, 38, x + dx - 4, 38, { style: `stroke:${ink};stroke-width:1.1;opacity:.6` });
    }
    arrow(340, 38, 372, 38);
    T(svg, 384, 41.5, "ok", "svg-label", "middle");
    T(svg, 200, 146, `${n} steps, each a call to another pod, awaited before the next`, "svg-tick", "middle");
  } else if (w === "w3a") {
    lane(56, 10, 290, 142, "one execution");
    client(26, 81);
    arrow(44, 81, 74, 81);
    S("circle", { cx: 82, cy: 81, r: 3.5, style: `fill:${ink}` }, svg);
    S("circle", { cx: 300, cy: 81, r: 3.5, style: `fill:${ink}` }, svg);
    for (let i = 0; i < 8; i++) {
      const y = 28 + i * 15.5;
      line(85, 81, 186, y, { style: `stroke:${dim};stroke-width:1` });
      step(200, y, 11);
      line(214, y, 297, 81, { style: `stroke:${dim};stroke-width:1` });
    }
    T(svg, 112, 26, "fan-out", "svg-tick", "middle");
    T(svg, 276, 26, "join", "svg-tick", "middle");
    arrow(304, 81, 372, 81);
    T(svg, 384, 84.5, "ok", "svg-label", "middle");
    T(svg, 200, 166, "8 single steps in parallel, then join", "svg-tick", "middle");
  } else if (w === "w4" || w === "w3b") {
    const remote = w === "w4";
    if (remote) { lane(56, 10, 300, 40, "parent execution · parent pods"); lane(118, 62, 198, 118, "8 sub-workflows · branch pods"); }
    else lane(56, 10, 300, 170, "one execution, or one process in DBOS");
    client(26, 30);
    arrow(44, 30, 74, 30);
    S("circle", { cx: 84, cy: 30, r: 3.5, style: `fill:${ink}` }, svg);
    S("circle", { cx: 318, cy: 30, r: 3.5, style: `fill:${ink}` }, svg);
    for (let i = 0; i < 8; i++) {
      const y = 76 + i * 13.5;
      line(86, 32, 140, y, { style: `stroke:${dim};stroke-width:0.9` });
      for (let j = 0; j < 3; j++) {
        const x = 168 + j * 38;
        if (j) line(x - 30, y, x - 7, y, { style: `stroke:${dim};stroke-width:0.9` });
        S("rect", { x: x - 5.5, y: y - 5, width: 11, height: 10, rx: 2, style: "fill:var(--tint);stroke:var(--ink-2);stroke-width:1" }, svg);
        S("circle", { cx: x + 7.5, cy: y + 3.5, r: 1.4, style: "fill:var(--accent)" }, svg);
      }
      line(250, y, 316, 32, { style: `stroke:${dim};stroke-width:0.9` });
    }
    arrow(322, 30, 372, 30);
    T(svg, 384, 33.5, "ok", "svg-label", "middle");
    T(svg, 200, Hh - 4, remote ? "8 × 3 = 24 steps; 8 child records in every system" : "8 × 3 = 24 steps; a child record per branch only in DBOS", "svg-tick", "middle");
  } else if (w === "a1") {
    client(26, 70);
    arrow(44, 70, 80, 70);
    T(svg, 60, 58, "add(i, d)", "svg-tick", "middle");
    lane(86, 12, 168, 118, "1M actors");
    for (let r = 0; r < 8; r++) for (let c = 0; c < 14; c++) {
      const hot = r < 2 && c < 3;
      S("rect", { x: 96 + c * 11, y: 30 + r * 11, width: 8, height: 8, rx: 1.5, style: `fill:${hot ? "var(--ink-2)" : "var(--tint)"};stroke:var(--rule-2);stroke-width:0.6` }, svg);
    }
    T(svg, 96, 126, "20% of requests → 100 hot actors", "svg-tick");
    S("rect", { x: 96 + 11 - 1.5, y: 30 + 11 - 1.5, width: 11, height: 11, rx: 2, style: "fill:none;stroke:var(--accent);stroke-width:1.5" }, svg);
    arrow(256, 70, 280, 70);
    lane(284, 30, 104, 82, "actor e-k");
    for (let i = 0; i < 10; i++) {
      const x = 292 + (i % 5) * 19, y = 46 + Math.floor(i / 5) * 34;
      S("rect", { x, y, width: 15, height: 16, rx: 2, style: `fill:${i === 6 ? "var(--accent)" : "var(--tint)"};stroke:var(--ink-2);stroke-width:0.8;opacity:${i === 6 ? 0.85 : 1}` }, svg);
      T(svg, x + 7.5, y + 25, "c" + i, "svg-tick", "middle", { style: "font-size:8.5px" });
    }
    T(svg, 200, 152, "one exactly-once increment per request ID; serialized per actor", "svg-tick", "middle");
  }
  return svg;
}

/* ------------------------------------------------------------------ one section per workload */
const unitText = w => WLUNIT[w] || `Throughput in workflows/s and steps/s: each workflow runs ${STEPS[w]} steps (activities in Temporal), so steps/s is ${STEPS[w]} × workflows/s.`;
function buildWorkloads() {
  const host = byId("workloads");
  for (const w of WLS) {
    if (!SYS.some(s => PROF.some(prof => { const o = mx(s, prof); return o && o.w[w]; }))) continue;
    const sub = H("div", { class: "sub", id: "wl-" + w }, host);
    const h3 = H("h3", null, sub);
    H("span", { class: "id" }, h3, WLID[w]);
    h3.appendChild(document.createTextNode(WLINFO[w].name));
    if (WLINFO[w].group) H("span", { class: "muted", style: "font-weight:400" }, h3, " · " + WLINFO[w].group);
    const wl = H("div", { class: "wl" }, sub);
    const left = H("div", { style: "display:grid;gap:14px" }, wl);
    H("p", { class: "muted", style: "max-width:70ch" }, left, WLINFO[w].what);
    H("p", { class: "small muted", style: "max-width:70ch" }, left, unitText(w));
    const ul = H("ul", { class: "impl" }, left);
    for (const s of IMPL_SYSTEMS) {
      const li = H("li", null, ul);
      const k = H("span", null, li); k.appendChild(keySvg(s, 12)); H("span", null, k, sysName(s));
      H("span", null, li, WLINFO[w].impl[s]);
    }
    const fig = H("figure", { class: "shape", style: "margin:0" }, wl);
    fig.appendChild(shapeSvg(w));
    H("figcaption", null, fig, "■ durable step   · result persisted before the next step");
    buildWorkloadCharts(sub, w);
    notesList(sub, N("workloads", w));
  }
}
/* a workload's points: the search's steps (a step where nothing succeeded has no latency: an X on the top edge),
   then the low and high points, judged with the search's limit */
function pointsFor(e) {
  const limit = e.max && e.max.limit, pts = [];
  if (e.max) for (const st of e.max.steps) {
    if (!st.ok || !(st.p50 > 0)) pts.push(Object.assign({}, st, { x: st.r, pass: false, none: true, p50: null, p99: null }));
    else pts.push(Object.assign({}, st, { x: st.r, pass: st.ps }));
  }
  for (const k of ["low", "high"]) if (e[k] && e[k].p50 != null) pts.push(Object.assign({}, e[k], { k, x: e[k].off, pass: passOf(Object.assign({}, e[k], { k }), limit), why: pointWhy(e[k], limit) }));
  return pts;
}
function buildWorkloadCharts(sub, w) {
  const anyHeld = SYS.some(s => PROF.some(prof => { const o = mx(s, prof), e = o && o.w[w]; return e && e.max && e.max.hold; }));
  legend(sub, SYS, LAT_LEGEND(anyHeld));
  const pair = H("div", { class: "pair" }, sub);
  const xv = [], yv = [];
  for (const s of SYS) for (const prof of PROF) {
    const o = mx(s, prof), e = o && o.w[w];
    if (e) for (const p of pointsFor(e)) { xv.push(p.x); if (p.p50 > 0) yv.push(p.p50, p.p99); }
  }
  const xd = xv.length ? rateDomain(xv) : [10, 10000], yd = latDomain(yv);
  for (const prof of PROF) {
    const present = SYS.filter(s => { const o = mx(s, prof); return o && o.w[w]; });
    if (!present.length) { pendingPanel(pair, prof, (N("missing", "matrix") || {})[w] || "Not run yet."); continue; }
    const p = panel(pair, prof);
    const tgRow = scaleRow(p);
    const box = H("div", { class: "chart" }, p);
    scaleToggle(tgRow, [box]);
    const series = present.map(s => { const e = mx(s, prof).w[w]; return { sys: s, pts: pointsFor(e), max: e.max && e.max.rate }; });
    latencyChart(box, { series, xd, yd, wl: w, aria: `${WLID[w]} latency against offered rate, ${PROFNAME[prof] || prof}` });
    const t = H("table", { class: "mini" }, H("div", { class: "mini-wrap" }, p));
    const hr = H("tr", null, H("thead", null, t));
    for (const c of ["", "Max", "p99 limit", "Low p50 / p99", "High", "High p50 / p99"]) H("th", { class: c ? "num" : null }, hr, c);
    const tb = H("tbody", null, t);
    for (const s of SYS) {
      const tr = H("tr", null, tb);
      sysKey(H("td", { class: "sys-cell" }, tr), s);
      const o = mx(s, prof), e = o && o.w[w];
      if (!e) { H("td", { colspan: 5, style: "color:var(--ink-3)" }, tr, (N("missing", "matrix") || {})[s] || "not run yet"); continue; }
      tputCell(H("td", { class: "num", style: "color:var(--ink)" }, tr), e.max && e.max.rate, w, s);
      H("td", { class: "num" }, tr, e.max && e.max.limit ? fMs(e.max.limit) : "–");
      const lim = e.max && e.max.limit;
      const lc = H("td", { class: "num" }, tr, e.low ? fMs(e.low.p50) + " / " + fMs(e.low.p99) : "–");
      failTag(lc, e.low && pointWhy(e.low, lim));
      tputCell(H("td", { class: "num" }, tr), e.high && e.high.off, w, s);
      failTag(H("td", { class: "num" }, tr, e.high ? fMs(e.high.p50) + " / " + fMs(e.high.p99) : "–"), e.high && pointWhy(e.high, lim));
    }
    H("p", { class: "small muted" }, p, "Runs: " + present.map(s => { const e = mx(s, prof).w[w]; return `${sysName(s)} ${dShort(e.date)}` + (e.max && e.max.hold ? ` (held ${fDur(e.max.hold)})` : "") + (e.low && e.low.date && e.low.date !== e.date ? `, low point ${dShort(e.low.date)}` : ""); }).join(" · "));
    const left = present.map(s => [s, (mx(s, prof).w[w].max || {}).left]).filter(([, l]) => l);
    if (left.length) H("p", { class: "small muted" }, p, "Not shown, above the max: " + left.map(([s, l]) => `${sysName(s)}: ` + [l.passed ? `${l.passed} passing step${l.passed > 1 ? "s" : ""} of 60 s` : "", l.failed ? `${l.failed} failed step${l.failed > 1 ? "s" : ""} beyond the first ${FAILED_SHOWN}` : ""].filter(Boolean).join(" and ")).join(" · ") + ".");
    tableDetails(p, "Measured points shown", ["System", "Point", "Offered", "Throughput", "p50", "p99", "Succeeded", "Failed + dropped", "Result"],
      series.flatMap(sr => sr.pts.slice().sort((a, b) => a.x - b.x).map(pt => [sysLong(sr.sys), kindLabel(pt), fTput(pt.x, w, sr.sys), fTput(pt.th, w, sr.sys), pt.none ? "none" : fMs(pt.p50), pt.none ? "none" : fMs(pt.p99), fInt(pt.ok), fInt((pt.f || 0) + (pt.d || 0)), pt.pass ? "pass" : (pt.why ? "FAILED: " + pt.why : "fail")])));
  }
}

/* ------------------------------------------------------------------ S and F tests */
function subBlock(host, id, code, title, intro) {
  const sub = H("div", { class: "sub", id }, host);
  const h3 = H("h3", null, sub);
  H("span", { class: "id" }, h3, code);
  h3.appendChild(document.createTextNode(title));
  const pr = H("div", { class: "prose small muted" }, sub);
  for (const t of [].concat(intro).filter(Boolean)) H("p", null, pr, t);
  return sub;
}
/* the shares of max the runs used, e.g. "30%, 150% and 30% of each system's W1b max", from the first run that records
   them */
function sharesText(test) {
  for (const s of SYS) for (const prof of PROF) {
    const r = sfd(test, s, prof), sh = r && (r.shares || (r.rows && r.rows.map(x => x.share)));
    if (sh && sh.length && sh.every(x => x != null)) {
      const parts = [...new Set(sh)].length === 1 ? [sh[0] + "%"] : sh.map(x => x + "%");
      return (parts.length > 1 ? parts.slice(0, -1).join(", ") + " and " + parts[parts.length - 1] : parts[0]) + " of each system's " + (TESTS[test].wl ? WLID[TESTS[test].wl] + " " : "") + "max";
    }
  }
  return null;
}
function introOf(test) {
  const sh = sharesText(test);
  return [TESTS[test].intro + (sh ? ` In these runs: ${sh}.` : "")].concat(N("tests", test, "intro") || []);
}
function pendingLines(p, test, present) {
  for (const s of SYS.filter(s => !present.includes(s))) { const d = H("p", { class: "small muted" }, p); sysKey(d, s); d.appendChild(document.createTextNode(" " + missingMsg(test, s))); }
}
function stepTable(p, present, get, firstCol) {
  const t = H("table", { class: "mini" }, H("div", { class: "mini-wrap" }, p));
  const hr = H("tr", null, H("thead", null, t));
  for (const c of ["", "Step", "Offered", "Done", "p50", "p99", ""]) H("th", { class: c && c !== "Step" ? "num" : null }, hr, c);
  const tb = H("tbody", null, t);
  for (const s of present) {
    const d = get(s), wl = wlKey(d.wl);
    d.rows.forEach((r, i) => {
      const tr = H("tr", null, tb);
      const c0 = H("td", { class: "sys-cell" }, tr); if (!i) sysKey(c0, s);
      H("td", null, tr, firstCol(r, i));
      tputCell(H("td", { class: "num" }, tr), r.off, wl, s);
      tputCell(H("td", { class: "num" }, tr), r.th, wl, s);
      H("td", { class: "num" }, tr, fMs(r.p50));
      H("td", { class: "num", style: "color:var(--ink)" }, tr, fMs(r.p99));
      H("td", { class: "num" }, tr, r.ps ? "pass" : "fail").style.color = r.ps ? "var(--ink-3)" : "var(--bad)";
    });
  }
}

function buildS2(host) {
  const sub = subBlock(host, "s2", TESTS.s2.code, TESTS.s2.title, introOf("s2"));
  legend(sub, SYS, LAT_LEGEND(false).slice(0, 2));
  const pair = H("div", { class: "pair" }, sub);
  const yv = [];
  for (const s of SYS) for (const prof of PROF) { const d = sfd("s2", s, prof); if (d) for (const r of d.rows) if (r.p50 > 0) yv.push(r.p50, r.p99); }
  const yd = latDomain(yv);
  for (const prof of PROF) {
    const present = SYS.filter(s => sfd("s2", s, prof));
    if (!present.length) { pendingPanel(pair, prof, "Not run yet."); continue; }
    const n = Math.max(...present.map(s => sfd("s2", s, prof).rows.length)), wl = wlKey(sfd("s2", present[0], prof).wl);
    const p = panel(pair, prof, { meta: `${WLID[wl]} · ${n} × 15 min` });
    H("div", { class: "small muted" }, p, "p50 and p99 per 15-minute window");
    const box = H("div", { class: "chart" }, p);
    const series = present.map(s => ({ sys: s, max: null, pts: sfd("s2", s, prof).rows.map((r, i) => Object.assign({}, r, { x: 7.5 + 15 * i, pass: r.ps, win: i + 1 })) }));
    latencyChart(box, { series, xd: [0, 15 * n], yd, xType: "lin", xTicks: linTicks(0, 15 * n, 8).filter(v => v % 15 === 0), xFmt: v => v + "", xTitle: "Minutes into the soak", aria: "S2 latency per window", wl,
      tipX: pt => `minutes ${15 * (pt.win - 1)}–${15 * pt.win}`,
      rowsFn: (sys, pt) => [{ color: C(sys), value: fMs(pt.p50), label: "p50" }, { color: C(sys), value: fMs(pt.p99), label: "p99" }, ...tputRows(pt.th, wl, sys, "completed"), ...tputRows(pt.off, wl, sys, "offered"), { value: fInt(pt.f), label: "failed" }],
      noteFn: (s, pt) => `window ${pt.win}` + (pt.ps ? " · passed" : " · failed") });
    H("div", { class: "small muted" }, p, "Completed per minute, as a share of the offered rate");
    shareChart(H("div", { class: "chart" }, p), present.map(s => ({ sys: s, d: sfd("s2", s, prof) })));
    stepTable(p, present, s => sfd("s2", s, prof), (r, i) => "window " + (i + 1));
    H("p", { class: "small muted" }, p, "Runs: " + present.map(s => `${sysName(s)} ${dShort(sfd("s2", s, prof).date)}`).join(" · "));
    pendingLines(p, "s2", present);
  }
  notesList(sub, N("tests", "s2", "notes"));
}

function runStats(p, run, sys, test) {
  const st = H("div", { class: "stats" }, p), wl = wlKey(run.wl);
  const add = (label, val) => { const sp = H("span", null, st); H("b", null, sp, val); sp.appendChild(document.createTextNode(" " + label)); };
  const isS3 = /^s3/.test(test), isS4 = /^s4/.test(test);
  // the max the run's shares refer to: the max search of the workload it runs, with that search's date
  if (run.max) add(`${WLID[wl]} max` + (run.maxDate ? `, search of ${dShort(run.maxDate)}` : ""), fTput(run.max, wl, sys));
  if (run.outcomes && run.outcomes.measured) {
    const o = run.outcomes.measured, c = run.completion || {};
    const sh = n => n ? ` (${(100 * n / o.scheduled).toFixed(1)}%)` : "";
    add("requests measured", fInt(o.scheduled));
    add("failed", fInt(o.failed) + (o.failed ? ` (${(100 * o.failed / o.scheduled).toFixed(2)}%)` : ""));
    if (o.not_accepted) add("not accepted within 60 s" + (o.ran_anyway ? `, ${fInt(o.ran_anyway)} of them ran anyway` : ""), fInt(o.not_accepted));
    if (o.not_completed) add("accepted, never completed", fInt(o.not_completed));
    add("completed after more than 5 min", fInt(o.slow300) + sh(o.slow300));
    if (o.slow600) add("after more than 10 min", fInt(o.slow600) + sh(o.slow600));
    add("completion p99", fMs(o.p99));
    if (c.backlog_max != null) add("peak backlog", fInt(c.backlog_max));
    if (isS3 || isS4) { add("t_clear", c.t_clear_s != null ? Math.round(c.t_clear_s) + " s" : "–"); add("t_drain", c.t_drain_s != null ? c.t_drain_s + " s" : "–"); }
    if (isS4 && c.t_keepup_s != null) add("t_keepup", c.t_keepup_s + " s");
    if (run.steps && run.steps.exec != null) add(test.startsWith("f1") ? "re-executed steps" : "extra step executions", fInt(run.steps.exec - run.steps.exp));
    if (run.loadgen && run.loadgen.cpu_share != null) add("load generator CPU, peak", Math.round(100 * run.loadgen.cpu_share) + "%");
    return;
  }
  if (run.completion) {
    const c = run.completion, ev = c.event === "join" ? "after the join" : "after the overload";
    add("accepted, all completed", fInt(c.accepted));
    add("peak backlog", fInt(c.backlog_max));
    add("t_keepup " + ev, c.t_keepup_s != null ? c.t_keepup_s + " s" : "–");
    add("t_clear", c.t_clear_s != null ? Math.round(c.t_clear_s) + " s" : "–");
    add("t_drain", c.t_drain_s != null ? c.t_drain_s + " s" : "–");
    add("t_accept", c.t_accept_s != null ? c.t_accept_s + " s" : "–");
    return;
  }
  const ev = run.eval || [];
  add("succeeded", fInt(ev.reduce((a, r) => a + (r.ok || 0), 0)));
  add("failed", fInt(ev.reduce((a, r) => a + (r.f || 0), 0)));
  const dr = ev.reduce((a, r) => a + (r.d || 0), 0);
  if (dr) add("dropped", fInt(dr));
  if (test.startsWith("f1") && run.steps && run.steps.exec != null) add("re-executed steps", fInt(run.steps.exec - run.steps.exp));
  if (run.max && ev[0]) add(`offered (${run.shares && run.shares[0] != null ? run.shares[0] : 50}% of max)`, fTput(ev[0].off, wl, sys));
}
function phaseLabeler(test, run) {
  const names = TESTS[test].phases || [], measured = run.phases.filter(p => p.name !== "warmup");
  return p => {
    const i = measured.indexOf(p);
    if (i < 0) return null;
    const sh = /^s[34]/.test(test) && run.shares && run.shares[i] != null ? " " + run.shares[i] + "%" : "";
    return (names[i] || p.name) + sh;
  };
}
function tsSection(host, test) {
  const has = (s, pf, f) => { const r = sfd(test, s, pf); return r && f(r); };
  const anyAsync = SYS.some(s => PROF.some(pf => has(s, pf, r => r.cols.includes("accepted"))));
  const anySync = SYS.some(s => PROF.some(pf => has(s, pf, r => !r.cols.includes("accepted"))));
  const stepRuns = SYS.flatMap(s => PROF.map(pf => sfd(test, s, pf))).filter(r => r && r.stepsps && STEPS[wlKey(r.wl)]);
  const intro = introOf(test);
  if (stepRuns.length) {
    const per = [...new Set(stepRuns.map(r => STEPS[wlKey(r.wl)]))].join(" or ");
    intro.push(`The dashed line is measured, not derived: the steps the app pods executed per second (activities for Temporal), from their step counters as Prometheus scraped them, as ${stepRuns[0].stepsps.win} s means, re-executions included. It is divided by ${per}, the steps of one workflow, so that it shares the workflows/s scale: where it runs above completions, steps are running for workflows that complete later.`);
  }
  const sub = subBlock(host, test, TESTS[test].code, TESTS[test].title, intro);
  if (!SYS.some(s => PROF.some(pf => sfd(test, s, pf)))) { pendingPanel(H("div", { class: "pair" }, sub), PROF[0], "Not run yet."); return; }
  tsLegend(sub, anyAsync, anyAsync && anySync, stepRuns.length > 0);
  const stack = H("div", { class: "ts-stack" }, sub);
  for (const s of SYS) {
    const row = H("div", { class: "sys-row" }, stack);
    const h4 = H("h4", null, row); h4.appendChild(keySvg(s, 14)); H("span", null, h4, sysLong(s));
    const pair = H("div", { class: "pair" }, row);
    for (const prof of PROF) {
      const run = sfd(test, s, prof);
      if (!run) {
        const pp = pendingPanel(pair, prof, missingMsg(test, s));
        if (!PROF.some(pf => sfd(test, s, pf))) pp.querySelector(".pending").style.minHeight = "92px";
        continue;
      }
      const wl = wlKey(run.wl);
      const p = panel(pair, prof, { meta: [run.wl || WLID[wl], dShort(run.date)].filter(Boolean).join(" · ") });
      const vt = (N("variants", test) || {})[s] || (!run.cols.includes("accepted") && test !== "s2" ? "Synchronous calls: each request is one call that returns the workflow's result, so a submission and its completion are the same event; failed attempts are retried with the same ID." : null);
      if (vt) H("div", { class: "variant" }, p, vt);
      tsChart(H("div", { class: "chart" }, p), run, s, test, { phaseLabel: phaseLabeler(test, run) });
      runStats(p, run, s, test);
    }
  }
  notesList(sub, N("tests", test, "notes"));
}

function buildStability() {
  const host = byId("stab");
  buildS2(host);
  for (const t of STABILITY.filter(t => t !== "s2")) tsSection(host, t);
}
function buildFailover() {
  const host = byId("fail");
  if (N("failover", "callout")) H("div", { class: "callout" }, host, NOTES.failover.callout);
  for (const t of FAILOVER) tsSection(host, t);
}

/* ------------------------------------------------------------------ nav highlighting */
function navSpy() {
  const links = [...document.querySelectorAll(".bar nav a")];
  const secs = links.map(a => document.querySelector(a.getAttribute("href")));
  const io = new IntersectionObserver(es => {
    for (const e of es) if (e.isIntersecting) {
      const i = secs.indexOf(e.target);
      links.forEach((l, j) => l.classList.toggle("on", j === i));
    }
  }, { rootMargin: "-40% 0px -55% 0px" });
  secs.forEach(s => s && io.observe(s));
}

buildMast();
buildStatus();
buildKnee();
overviewMax();
overviewLatency();
buildWorkloads();
buildStability();
buildFailover();
navSpy();
window.addEventListener("scroll", hideTip, { passive: true });
