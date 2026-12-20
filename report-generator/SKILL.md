---
name: report-generator
description: Build the benchmark's results page, one self-contained HTML file, from a local copy of the results. It shows each workload's latency against throughput with the knee the max search found, the max search step by step, latency at low and high load, and the time series of the S and F tests. Use when asked to generate, update or extend the results report page.
---

# Results report page

The page reads one data set, built from the result files the orchestrator writes, and draws every chart in the browser with plain SVG. It has no charting library and loads nothing at run time but its fonts. It has three sections:

1. **Throughput and latency (W1–W4 and A1).** It opens with how a max is found (the knee of each latency–throughput curve), then the max overview, latency at low and high load, and one block per workload.
2. **Stability (S2–S4).** S2 runs W4, S3 and S4 timed W1b (`WORKLOAD.md` §3.4).
3. **Failover (F1, F2).**

The setup itself (hardware, parity rules, system configurations) isn't on the page; `SETUP.md` and the system files describe it.

## Files

| Path | What it is |
|---|---|
| `scripts/extract.py` | results directory → `data.json`: picks the runs, reduces them to what the charts need, and leaves out node names, pod names, zones, batch names and system-internal state |
| `scripts/stepseries.py` | optional: the steps the app pods executed per second during S and F runs, from Prometheus |
| `scripts/build.py` | `data.json` (+ optional `notes.json`) → the page, with CSS, scripts and data inlined |
| `page/report.html` | the page's markup, including the text on how a max is found |
| `page/report.css` | styles; one colour token per system (`--c-<stack>`), light and dark |
| `page/config.js` | systems, profiles, workloads, units, test definitions |
| `page/charts.js` | formatting, scales, tooltip and every chart |
| `page/report.js` | builds the sections from the data and the notes |
| `check/*.js` | checks that render the built page in a DOM shim (Node, no browser) |

## Making the page

1. **Get the results.** The orchestrator writes each batch to `<stack>/<profile>/<mode>/<batch>/<workload>/<run>/` in the results bucket (`setup/orchestrator/orchestrate.sh`), with batch = `<YYYYMMDD>-<name>`. Copy the standard-mode batches you want into one local directory with the same layout. The per-request logs and histogram logs aren't needed and are large, so leave them out:
   ```sh
   aws s3 cp --recursive --exclude '*requests.csv.gz' --exclude '*.hlog' \
     s3://<results-bucket>/<stack>/<profile>/standard/<batch>/ results/<stack>/<profile>/standard/<batch>/
   ```
   For each workload, `extract.py` takes the latest batch that has a finished max search of it, with the low and high points of that batch; a later batch with only the workload's low point (a rerun of the low point alone) replaces the low point. For each test it takes the latest batch that has a run of that test. So a later rerun replaces an earlier one without further changes. S3 and S4 count only runs on timed W1b, in `w1b/s3` and `w1b/s4`; runs on timed W4 (`w4/s3`, `w4/s4`) aren't part of the definition and are passed over. Each S3 or S4 run's shares refer to the max of its own workload, from the batch its manifest names (`max_from_batch`); copy that batch too, so the page's W1b and W4 maxes are the ones the tests used. Batch names that contain `test` are skipped (`--exclude` changes that), and so are S and F runs that ran with a time scale other than 1. A run to leave out is passed over with `--skip <regex>` on its path `<stack>/<profile>/standard/<batch>/<workload>/<run>`; a skipped max search makes that workload come from the next batch that has one.

   **Workload directory names.** `extract.py` reads workload directories and the runs' `workload` fields as the IDs of `WORKLOAD.md` §1 (`w1a/` … `w4/`, `a1/`), which the orchestrator writes; such batches carry `"workload_naming": 2` in `batch.json` and every `run.json`. A `--skip` pattern matches the directory as stored.
2. **The data set:**
   ```sh
   python3 -I scripts/extract.py results data.json [--steps steps] [--systems restate,dbos,durable-nats,...] [--profiles ebs] [--skip REGEX ...]
   ```
   It lists what it took, with dates, so check that each date is the run you meant.
3. **Measured steps (optional).** The dashed line in the S and F charts shows the steps the app pods executed. It comes from Prometheus, which keeps a limited history, so take it soon after the runs. Run it after step 2, because it needs each run's start time from `data.json`, then repeat step 2 with `--steps steps`:
   ```sh
   python3 -I scripts/stepseries.py data.json steps s3 s4 f1a f1b f2a f2b [--context <kubectl context>]
   ```
   The files are named `<stack>-<profile>-<test>.json`, with the test key of the data set (`s3`, `s4`, …). Summed over a run, a series should come close to the run's own step counter (`steps.exec` in the data). Within about 1% is normal; a larger gap means the series misses part of the run.
5. **Notes (optional):** the prose for these results, in `notes.json` (see below).
6. **Build and check:**
   ```sh
   python3 -I scripts/build.py data.json report.html --notes notes.json
   node check/render.js report.html       # must end with 0 bad values
   node check/linear-axes.js report.html  # with linear throughput axes, each chart ends at its highest point
   node check/failed.js report.html       # every point marked FAILED, with its reason
   ```
   Then open the page in a browser at desktop and phone width (about 400 px), in light and dark mode. The checks find broken values, not layout problems: look for labels that overlap, for empty panels and for clipped text.
7. **Publish** the single HTML file on any static host. Nothing else is needed.

## The page, chart by chart

Every system has a fixed colour and a fixed marker shape (`SHAPE` in `config.js`): circle, square, triangle, diamond. Identity never depends on colour alone. Charts are mounted on their box, redraw when it changes width, and have a hover tooltip on every point or a crosshair. Throughput axes are logarithmic, with a Log/Linear switch per panel. Latency axes are always logarithmic. Each storage profile gets its own panel; two profiles sit side by side.

**Masthead.** Title, lede and stamp lines come from the notes. The status table gives each system, profile and test group the dates of the runs shown, or "not run", or "not part of the test".

### Throughput and latency

- **How a max is found.** This opens the section. The text is in `page/report.html` and follows `WORKLOAD.md` §3.2–§3.3:
  - the reference step at 10 workflows/s sets the p99 limit, max(1 s, 10 × its p50);
  - the ramp steps up ×1.5 with 60 s steps until a step fails;
  - the highest passing ramp rate is held for 10 minutes, stepping down ×1/1.5 in held steps until one passes;
  - three held bisection steps follow;
  - the max is the highest rate that passed a held step;
  - the pass criteria, the extension steps above the max, and the low and high points.

  `report.js` adds one sentence saying how long the maxes on the page were held (`hold_s` in `max.json`).

  Next to the text is **one max search, step by step**, the ladder chart. It has one bar per step in the order the steps ran, up to the step's rate. A filled marker means the step passed, a hollow one that it failed. Held steps have a wide bar and a ring around the marker, with each step's kind and length under its bar. The rule across the chart is the max. The chart shows the first held search in the data, or the one `notes.ladder` names. It is the only chart with every step of the search, including the steps above the max that the latency charts leave out (`max.seq`). Its caption, computed from the data, gives the max and the lowest failing rate above it.
- **Maximum throughput.** One row per workload. A strip on a shared log axis places every system's max as its marker; a held max has a ring. To the right, one cell per system gives the max in workflows/s, the steps/s below it, and the p99 limit when it is above 1 s. The tooltip shows the limit, the reference p50, whether the max was held, and the run's date.
- **Latency at low and high load.** A dumbbell per system and workload on a log latency axis, from p50 (marker) to p99 (end of the bar). The thin bar with a hollow marker is the low point, the thick bar with a filled marker the high point. A point that fails the pass criteria with its search's limit gets a red FAILED label. "Show the numbers" opens a table of the same values.
- **One block per workload.** It holds:
  - the workload's description, its throughput unit and each system's implementation (`WLINFO`, `WLUNIT`), with an illustration of the request's shape;
  - **latency against offered rate**, the knee chart. The max search's points (see "Search steps above the max" under the rules), plus the low and high points, are each placed at their offered rate, at its p50 (marker and line), with a whisker to its p99 and the p99 band between the lines. Hollow markers failed. Held steps have a ring. A step where no request succeeded is an ✕ on the top edge. Above the max the line and band fade. Each system's max is a labelled vertical rule; the labels stack so they don't collide. Where a 60 s ramp step and a held step share a rate, the line follows the held one. With a linear axis the chart runs from 0 to its highest point. A second axis line converts workflows/s to steps/s;
  - a table of max, p99 limit, low and high p50/p99 with FAILED tags, and the run dates. "Measured points shown" lists the same points as the chart, and a line under the runs says how many steps above the max each system left out.

### Stability and failover

- **S2:** p50/p99 per 15-minute window against minutes into the soak, the completed share of the offered rate per minute, and a window table.
- **S3, S4, F1a, F1b, F2a, F2b:** one section per test, in that order, with one row per system and one panel per profile, each a **time series**:
  - the offered rate as a grey step line over the phases, which are named from `TESTS` with each phase's share of the max;
  - accepted submissions (asynchronous runs, dark);
  - completions (system colour);
  - the measured steps per second divided by the steps per workflow (dashed), when `--steps` gave them;
  - requests that failed for good, or for synchronous runs failed attempts (red area);
  - for asynchronous runs, the backlog in a strip underneath;
  - kills, joins, node cuts and returns as vertical markers. A join is labelled with its server and app nodes, counted by the pools the run's manifest lists them in.

  The crosshair tooltip gives every series at that moment, in workflows/s and steps/s. Under each chart is a line with the max the run's shares refer to (the max of the workload it runs, with the date of that search), then the run's outcomes: failed, not accepted, completed after more than 5 or 10 minutes, completion p99, peak backlog, t_clear, t_drain, t_keepup, extra or re-executed steps, and the load generator's peak CPU. Synchronous runs get a note saying so.

## Rules the page follows

Keep to these in any change, and in every note.

- **Throughput units** (`WORKLOAD.md` §3.1). Every throughput number shows workflows/s and steps/s: activities/s for Temporal, whose steps are activities. That applies to axis titles, max labels, tooltips, table cells and every rate written in a note. One request is one top-level workflow; W4's sub-workflows aren't counted as workflows. A1 is in actor updates/s, with `WLUNIT` saying what one is per system. Use `fTput`, `tputRows` and `tputCell` for new numbers. In notes, write "N workflows/s (M steps/s)", or "N workflows/s = M steps/s" inside parentheses. Attempt rates (failed attempts, re-sends) are attempts/s, not throughput.
- **FAILED** (`WORKLOAD.md` §3.2): a low or high point that misses the pass criteria with its search's p99 limit is marked FAILED in the tables, tooltips and overview, even where a higher rate passed. Search steps keep the harness's verdict.
- **Search steps above the max:** a 60 s step that passed at a rate above the max passed for 60 s but not for 10 minutes, so it isn't a point in any latency chart or table; of the failed steps above the max, only the three with the lowest rates are kept (`FAILED_ABOVE_MAX` in `extract.py`, `FAILED_SHOWN` in `config.js`). Below the max every step is shown. `extract.py` applies the rule: `max.steps` holds the points shown, and when it left any out, `max.seq` holds the whole search in the order it ran and `max.left` the counts (`passed`, `failed`). Only the step-by-step chart reads `max.seq`, because the method it shows needs every step. Low and high points are separate runs and are always shown.
- **Held steps** are drawn with rings, in the step-by-step chart and at each max, and the sentence under "How a max is found" says how long every max was held.
- **Dates:** every panel and table names the date of its runs, because a system's results can come from different campaigns. An S or F run also names the date of the max search its shares refer to.
- **Only client-side results and the system's own counters.** No partition leaders, database membership, pod names, nodes or zones: `extract.py` doesn't read them, and asserts that none reach the output.
- **Charts:** a single y axis per chart (the backlog strip of the time series is a separate panel); colours from the theme tokens; text in ink colours, never in a system's colour; a legend wherever more than one series is drawn.

## Notes

`notes.json` holds the prose for one set of results. Every key is optional; text is plain (no HTML).

```json
{
  "page": { "title": "…", "eyebrow": "…", "lede": "…", "stamp": ["Restate 1.8.2-rc.1: every test, 9 Dec"], "provenance": "…" },
  "ladder": { "sys": "restate", "wl": "w4", "prof": "ebs" },
  "perf": { "max": ["notes under the max overview"], "latency": ["notes under low and high latency"] },
  "workloads": { "w1a": ["notes under W1a's charts"], "a1": ["…"] },
  "tests": { "s3": { "intro": ["paragraphs after the test's definition"], "notes": ["notes under the charts"] } },
  "missing": { "f2b": { "dbos": "why DBOS has no F2b run" }, "matrix": { "dbos": "why a matrix row is empty" } },
  "variants": { "f2a": { "temporal": "a line above this run's chart, e.g. how it differs from the others" } },
  "failover": { "callout": "a boxed paragraph at the top of the failover section" }
}
```

Test keys are those of the data set: `s2`, `s3`, `s4`, `f1a`, `f1b`, `f2a`, `f2b`.

**Writing notes.** State what the run measured, with numbers from the data, and check each number against `data.json` with a short script before publishing. Every rate needs its units (see above). Keep diagnoses that aren't confirmed marked as such. A note describes the runs shown: when a rerun replaces a run, rewrite or drop its notes. A test's definition is in `config.js` (`TESTS[t].intro`); change it there when `WORKLOAD.md` changes, not in the notes.

## Changing the page

- **Another system:** a stack name in `SYSNAME`, `SYSLONG` and `SHAPE` (`config.js`), the colour tokens `--c-<stack>` in all three theme blocks of `report.css`, and its implementation in each `WLINFO[w].impl` (plus `IMPL_SYSTEMS`).
- **A definition changes** (hold length, shares, a test's shape): update `MAX_HOLD_S`, `TESTS` or the text in `report.html` together with `WORKLOAD.md`, and rerun the affected tests: the page shows only runs of the current definitions.
- **A test gets variants:** a key per variant in `TESTS` (with `wl`, the workload its shares refer to), in `RUNDIR` in `extract.py` (workload and run directory), in `STABILITY` or `FAILOVER`, in the status table's groups (`buildStatus`) and in `NOT_PART` where it applies.
- **Another chart:** put it in `charts.js` as `fooChart(box, …)`, drawn inside `mount(box, W => …)` so that it redraws at its width. Give every point a hit area and a tooltip through `hover`, and run the three checks.

## Data set

`data.json`, as `extract.py` writes it:

- `generated`, `systems` (stacks, in page order) and `profiles`.
- `matrix[stack][profile].w[workload]`, for W1–W4 and A1: `date`, `max`, `low` and `high`.
  - `max` is `{rate, limit, hold, refp50, byLimit, steps}`, plus `seq` and `left` when steps above the max were left out (see the rules). `steps` holds the points the charts show.
  - Each step is `{k: ref|up|down|confirm|bisect|extend, r, ms, held, off, th, sch, ok, f, d, u, ps, p50, p90, p99, p999, mx}`.
  - `low` and `high` have the same latency and count fields. `low.date` is set when the low point comes from a later batch than the max search (a rerun of the low point alone).
- `sf.s2`: `{date, wl, max, limit, rows: [phase …], series}`; `series` has per-minute rows.
- `sf.<s3|s4|f1a|f1b|f2a|f2b>`: `{date, wl, t0, step, phases, cols, rows, faults, max, maxDate, shares, durs, scale}`.
  - Each row is `[seconds from t0, …cols]`.
  - `maxDate` is the date of the max search the shares refer to; `durs` the measured phases' lengths in seconds; `scale` how the app tier grew at an S4 join (`{app: 2}`; `{branch: 2}` in W4's layout, outside the definition).
  - A join in `faults` has `nodes`, and `server` and `app` when the manifest lists the nodes' pools.
  - Asynchronous runs add `completion`, `outcomes`, `steps`, `loadgen` and `failKind: "final"`.
  - `stepsps` is present when `--steps` gave it.
