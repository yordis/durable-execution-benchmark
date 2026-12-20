"""Build the report page's data set from a local copy of the results.

usage: python3 -I extract.py <results-dir> <out.json> [--steps DIR] [--systems a,b,...]
                             [--profiles ebs,local] [--exclude REGEX ...] [--skip REGEX ...]

<results-dir> has the layout the orchestrator writes (setup/orchestrator/orchestrate.sh):
    <stack>/<profile>/standard/<batch>/<workload>/<run>/...       batch = <YYYYMMDD>-<name>
Only standard-mode batches are read. For every system and profile it takes:
  - per workload (W1a-W4 and A1), the latest batch with that workload's max search (max/max.json), and the low and high points
    of the same batch. A later batch with that workload's low point and no max search of it (a rerun of the low point
    alone) replaces the low point, which then carries its own date;
  - per S and F test, the latest batch with a finished run of that test. S3 and S4 run timed W1b (WORKLOAD.md §9,
    §10), so only w1b/s3 and w1b/s4 count; the other tests are taken from any workload directory.
Workload directories and the runs' "workload" fields use the IDs of WORKLOAD.md §1 (w1a ... w4, a1).
"Latest" is by batch name, so a later rerun replaces an earlier run. Batches whose name matches an --exclude pattern
are skipped (default: names containing "test"), and so are S and F runs with a time scale other than 1. A run whose
path as stored (<stack>/<profile>/standard/<batch>/<workload directory>/<run>) matches a --skip pattern isn't a result (say, a run broken
by an operator error) and is passed over as if it didn't exist; for a max search, the workload then comes from the
next batch that has one.

Search steps above the max (the charts' points): a 60 s step that passed at a rate above the max passed for 60 s but
not for 10 minutes, so it is left out; of the failed steps above the max, only the three lowest rates are kept. The
search's whole sequence stays in max.seq for the step-by-step chart, and max.left counts what was left out.

--steps DIR holds measured step series from stepseries.py (<stack>-<profile>-<test>.json); each is attached to its
run as `stepsps` when its t0 matches the run's.

The output has no batch names, node names, pod names, zones or system-internal state (partition leaders, database
membership), so it can be published as it is. Every entry carries the date of its batch.
"""
import argparse, csv, datetime, glob, json, os, re, sys

ORDER = ['restate', 'dbos', 'durable-nats', 'temporal', 'temporal-6n']
WLS = ['w1a', 'w1b', 'w2a', 'w2b', 'w3a', 'w3b', 'w4', 'a1']
TESTS = ['s2', 's3', 's4', 'f1a', 'f1b', 'f2a', 'f2b']
# test key -> (workload, run directory); the other tests: any workload directory, run directory = key
RUNDIR = {'s3': ('w1b', 's3'), 's4': ('w1b', 's4')}

ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
ap.add_argument('results')
ap.add_argument('out')
ap.add_argument('--steps', help='directory with stepseries.py outputs, <stack>-<profile>-<test>.json')
ap.add_argument('--systems', help='comma-separated stacks, in page order (default: every stack found)')
ap.add_argument('--profiles', help='comma-separated storage profiles (default: every profile found)')
ap.add_argument('--exclude', action='append', default=None, help='regex on batch names to skip (repeatable)')
ap.add_argument('--skip', action='append', default=[], help='regex on run paths <stack>/<profile>/standard/<batch>/<workload>/<run> that are not results (repeatable)')
A = ap.parse_args()
RES = A.results
EXCLUDE = [re.compile(p) for p in (A.exclude if A.exclude is not None else ['test'])]
SKIP = [re.compile(p) for p in A.skip]


def skipped(rundir):
    rel = os.path.relpath(rundir, RES)
    return any(x.search(rel) for x in SKIP)


def jl(p):
    try:
        with open(p) as f:
            return json.load(f)
    except Exception:
        return None


def iso(t):
    t = t.rstrip('Z')
    base, _, frac = t.partition('.')
    dt = datetime.datetime.fromisoformat(base).replace(tzinfo=datetime.timezone.utc)
    return dt.timestamp() + (float('0.' + frac) if frac else 0.0)


def r3(x):
    return None if x is None else round(x, 3)


def date_of(batch_dir):
    m = re.match(r'(\d{4})(\d{2})(\d{2})', os.path.basename(batch_dir))
    return f'{m[1]}-{m[2]}-{m[3]}' if m else None


def lat(l):
    if not l:
        return {}
    if not l.get('max_ms'):  # no completed request: no latency, not 0 ms
        return dict(p50=None, p90=None, p99=None, p999=None, mx=None)
    return dict(p50=r3(l.get('p50_ms')), p90=r3(l.get('p90_ms')), p99=r3(l.get('p99_ms')),
                p999=r3(l.get('p999_ms')), mx=r3(l.get('max_ms')))


# ---------------- what is there ----------------
def subdirs(p):
    return sorted(d for d in os.listdir(p) if os.path.isdir(os.path.join(p, d))) if os.path.isdir(p) else []


stacks = A.systems.split(',') if A.systems else sorted(subdirs(RES), key=lambda s: (ORDER.index(s) if s in ORDER else 99, s))
profiles = A.profiles.split(',') if A.profiles else sorted({p for s in stacks for p in subdirs(os.path.join(RES, s))})


def wl_label(workload):
    """a run manifest's workload ("timed w1b") -> its name in WORKLOAD.md ("timed W1b")"""
    wl = (workload or '').split()
    if not wl:
        return None
    n = wl[-1]
    return ('timed ' if wl[0] == 'timed' else '') + n.upper()[:2] + n[2:]


def batches(s, prof):
    """standard batches of a stack and profile, latest first"""
    base = os.path.join(RES, s, prof, 'standard')
    out = [os.path.join(base, b) for b in subdirs(base) if not any(x.search(b) for x in EXCLUDE)]
    return sorted(out, key=os.path.basename, reverse=True)


# ---------------- matrix ----------------
def stepinfo(s, kind, hold):
    ms = s.get('measured_s')
    d = dict(k=kind, r=s.get('rate') or s.get('offered_rate'), off=r3(s.get('offered_rate')), th=r3(s.get('throughput')),
             sch=s.get('scheduled'), ok=s.get('ok'), f=s.get('failed', 0), d=s.get('dropped', 0),
             u=s.get('unfinished', 0), ps=s.get('pass'), ms=ms, held=bool(hold and ms == hold))
    d.update(lat(s.get('latency')))
    return d


FAILED_ABOVE_MAX = 3  # failed search steps kept above the max, lowest rates first


def shown_steps(steps, mx):
    """the search steps the charts show: none that passed for 60 s above the max (only a held step makes a max), and of
    the failed steps above the max only the FAILED_ABOVE_MAX lowest rates. Returns (shown, left-out counts)"""
    if not mx:
        return steps, {}
    above = lambda x: x['r'] is not None and x['r'] > mx
    passed = [x for x in steps if above(x) and x['ps'] and not x['held']]
    failed = sorted((x for x in steps if above(x) and not x['ps']), key=lambda x: x['r'])
    out = {id(x) for x in passed + failed[FAILED_ABOVE_MAX:]}
    left = {k: n for k, n in (('passed', len(passed)), ('failed', len(failed[FAILED_ABOVE_MAX:]))) if n}
    return [x for x in steps if id(x) not in out], left


def evalpt(p):
    e = jl(p)
    if not e:
        return None
    d = dict(off=r3(e.get('offered_rate')), th=r3(e.get('throughput')), sch=e.get('scheduled'), ok=e.get('ok'),
             f=e.get('failed', 0), d=e.get('dropped', 0), u=e.get('unfinished', 0), ps=e.get('pass'))
    d.update(lat(e.get('latency')))
    return d


matrix = {}
for s in stacks:
    for prof in profiles:
        bl = batches(s, prof)
        out = {'w': {}}
        for w in WLS:
            b = next((b for b in bl if os.path.exists(os.path.join(b, w, 'max', 'max.json')) and not skipped(os.path.join(b, w, 'max'))), None)
            if not b:
                continue
            d = w
            m = jl(os.path.join(b, d, 'max', 'max.json'))
            hold = m.get('hold_s')
            steps = [stepinfo(dict(m['reference'], measured_s=60), 'ref', None)]
            steps += [stepinfo(x, x['phase'], hold) for x in m['steps']]
            shown, left = shown_steps(steps, m['max_rate'])
            ent = dict(date=date_of(b),
                       max=dict(rate=m['max_rate'] or None, limit=m['p99_limit_ms'], hold=hold,
                                refp50=r3(m['reference']['latency']['p50_ms']), byLimit=m.get('max_rate_by_p99_limit_ms'),
                                steps=shown, done=True))
            if left:  # the whole sequence, in the order the steps ran, for the step-by-step chart
                ent['max'].update(seq=steps, left=left)
            for pt in ('low', 'high'):
                e = None if skipped(os.path.join(b, d, pt)) else evalpt(os.path.join(b, d, pt, 'main', 'evaluation.json'))
                if e:
                    ent[pt] = e
            # a later rerun of the low point alone (a batch with <w>/low and no <w>/max) replaces it
            for lb in bl:
                if os.path.basename(lb) <= os.path.basename(b):
                    break
                lp = os.path.join(lb, w, 'low')
                if not os.path.exists(os.path.join(lb, w, 'max')) and not skipped(lp):
                    e = evalpt(os.path.join(lp, 'main', 'evaluation.json'))
                    if e:
                        e['date'] = date_of(lb)
                        ent['low'] = e
                        break
            out['w'][w] = ent
        if out['w']:
            matrix.setdefault(s, {})[prof] = out


# ---------------- time series ----------------
def read_csv(p):
    if not os.path.exists(p):
        return []
    with open(p) as f:
        return list(csv.DictReader(f))


def attempt_files(main):
    p = os.path.join(main, 'merged', 'attempts.csv')
    return [p] if os.path.exists(p) else glob.glob(os.path.join(main, 'i*', 'attempts.csv'))


def phases_of(report):
    return [dict(name=p['name'], start=iso(p['start']), end=iso(p['end']), off=r3(p['offered_rate']))
            for p in report['phases']]


def bucketize(t0, series, tmin, tmax, step):
    """series: name -> {unix second: value}; rows of [seconds from t0, mean per second of each series]"""
    names, rows, t = list(series), [], tmin
    while t < tmax:
        n = min(step, tmax - t)
        rows.append([t - t0] + [round(sum(series[k].get(x, 0) for x in range(t, t + n)) / n, 2) for k in names])
        t += step
    return names, rows


def run_series(rundir, step=5, async_=False):
    main = os.path.join(rundir, 'main')
    rep = jl(os.path.join(main, 'merged', 'report.json'))
    if not rep:
        return None
    ph = phases_of(rep)
    meas = [p for p in ph if p['name'] != 'warmup']
    t0, tend = int(meas[0]['start']), int(meas[-1]['end'])
    ok, failed, dropped = {}, {}, {}
    for r in read_csv(os.path.join(main, 'merged', 'intervals.csv')):
        t = int(r['unix_s'])
        ok[t] = ok.get(t, 0) + int(r['ok'])
        failed[t] = failed.get(t, 0) + int(r['failed'])
        dropped[t] = dropped.get(t, 0) + int(r['dropped'])
    af, ar = {}, {}
    for p in attempt_files(main):
        for r in read_csv(p):
            t = int(r['unix_s']) if 'unix_s' in r else int(r['unix_ms']) // 1000
            d = ar if r['cause'] == 'reattach' else af
            d[t] = d.get(t, 0) + int(r['count'])
    fail = {t: af.get(t, 0) + dropped.get(t, 0) for t in set(af) | set(dropped)}
    res = dict(t0=t0, phases=[dict(p, start=round(p['start'] - t0, 1), end=round(p['end'] - t0, 1)) for p in ph])
    tmin = int(ph[0]['start'])
    if async_:
        comp, acc, backlog = {}, {}, {}
        for r in read_csv(os.path.join(main, 'completion.csv')):
            t = int(r['unix_s'])
            acc[t], comp[t], backlog[t] = int(r['accepted']), int(r['completed']), int(r['backlog'])
        tmax = max(comp) + 1
        names, rows = bucketize(t0, {'accepted': acc, 'failed': fail, 'completed': comp}, tmin, tmax, step)
        t, i = tmin, 0
        while t < tmax:  # backlog: the value at the end of each bucket
            last = None
            for x in range(t, min(t + step, tmax)):
                last = backlog.get(x, last)
            rows[i].append(last)
            t, i = t + step, i + 1
        names.append('backlog')
        c = jl(os.path.join(main, 'completion.json')) or {}
        res['completion'] = {k: c.get(k) for k in ('accepted', 'backlog_max', 't_clear_s', 't_drain_s', 't_keepup_s', 't_accept_s', 'event')}
    else:
        tmax = max(max(ok, default=tend), tend) + 1
        names, rows = bucketize(t0, {'completed': ok, 'failed': fail, 'final_failed': failed, 'reattach': ar}, tmin, tmax, step)
    res.update(cols=['t'] + names, rows=rows, step=step)
    ev = jl(os.path.join(main, 'evaluation.json'))
    if ev:
        res['eval'] = [dict(name=p['name'], off=r3(p.get('offered_rate')), th=r3(p.get('throughput')), ok=p.get('ok'),
                            f=p.get('failed', 0), d=p.get('dropped', 0), ps=p.get('pass'), **lat(p.get('latency')))
                       for p in ev.get('phases', [])]
        res['steps'] = dict(exec=ev.get('step_executions'), exp=ev.get('step_executions_expected'))
    # faults: kills, joins and node cuts with their times; no pod names, nodes or zones. A join counts its nodes by
    # tier, from the pools the run's manifest lists them in (app pools are named apps-<stack>)
    fl = []
    pools = {n.get('name'): n.get('pool') or '' for n in (jl(os.path.join(rundir, 'run.json')) or {}).get('nodes') or []}
    for f in jl(os.path.join(rundir, 'faults.json')) or []:
        if f.get('fault') == 'container-kill':
            fl.append(dict(kind='kill', t=round(iso(f['t']) - t0, 1)))
        elif f.get('event') == 'join':
            nodes = f.get('nodes') or []
            j = dict(kind='join', t=round(iso(f['t']) - t0, 1), nodes=len(nodes))
            if nodes and all(n in pools for n in nodes):
                j['app'] = sum(1 for n in nodes if pools[n].startswith('apps'))
                j['server'] = len(nodes) - j['app']
            fl.append(j)
        elif f.get('fault') == 'node-outage':
            fl.append(dict(kind='cut', t=round(f['cut_at_epoch'] - t0, 1), restore=f.get('restore_after_s')))
    res['faults'] = fl
    run = jl(os.path.join(rundir, 'run.json')) or {}
    res.update(max=run.get('max_rate'), limit=run.get('p99_limit_ms'), shares=run.get('shares_of_max_pct'))
    # the date of the max search the shares refer to (its batch name stays out), and the measured phases' lengths
    if run.get('max_from_batch'):
        res['maxDate'] = date_of(run['max_from_batch'])
    if run.get('durations_s'):
        res['durs'] = run['durations_s']
    # S4: how the app tier grew at the join (app_scale: the whole app pool; branch_scale: W4's branch pool, outside the definition)
    scale = {k: run[k + '_scale'] for k in ('app', 'branch') if run.get(k + '_scale')}
    if scale:
        res['scale'] = scale
    wl = wl_label(run.get('workload'))
    if wl:
        res['wl'] = wl
    return res


def phase_table(rundir):
    ev = jl(os.path.join(rundir, 'main', 'evaluation.json'))
    run = jl(os.path.join(rundir, 'run.json')) or {}
    if not ev:
        return None
    rows = []
    for i, p in enumerate(ev.get('phases', [])):
        d = dict(name=p['name'], off=r3(p.get('offered_rate')), th=r3(p.get('throughput')), ok=p.get('ok'),
                 f=p.get('failed', 0), d=p.get('dropped', 0), ps=p.get('pass'))
        d.update(lat(p.get('latency')))
        sh = run.get('shares_of_max_pct')
        if sh and i < len(sh):
            d['share'] = sh[i]
        rows.append(d)
    out = dict(rows=rows, max=run.get('max_rate'), limit=run.get('p99_limit_ms'), retention=run.get('retention'))
    wl = wl_label(run.get('workload'))
    if wl:
        out['wl'] = wl.split()[-1]
    return out


def outcome_summary(o):
    if not o:
        return None
    slow = o.get('completed_slower_than') or {}
    c = o.get('completion_ms') or {}
    over = lambda s: next((v for k, v in slow.items() if int(''.join(ch for ch in str(k) if ch.isdigit()) or 0) == s), 0)
    return dict(scheduled=o.get('scheduled'), completed=o.get('completed'), failed=o.get('failed', 0),
                not_accepted=o.get('not_accepted', 0), not_completed=o.get('not_completed', 0),
                ran_anyway=(o.get('not_accepted_collected') or {}).get('ok', 0),
                slow300=over(300), slow600=over(600),  # cumulative: over 300 s includes over 600 s
                p50=c.get('p50'), p99=c.get('p99'), mx=c.get('max'))


def outcome_run(p):
    """an asynchronous run with outcomes (S3, S4, F1, F2): failed for good, retried and re-sent per second"""
    ser = run_series(p, step=5, async_=True)
    if not ser:
        return None
    step, t0 = ser['step'], ser['t0']
    fin = {}
    for r in read_csv(os.path.join(p, 'main', 'outcomes.csv')):
        x = int(r['unix_s'])
        fin[x] = fin.get(x, 0) + int(r['failed'])
    retried, resent = {}, {}
    for ap_ in attempt_files(os.path.join(p, 'main')):
        for r in read_csv(ap_):
            x = int(r['unix_s']) if 'unix_s' in r else int(r['unix_ms']) // 1000
            if r['cause'] == 'reattach':
                resent[x] = resent.get(x, 0) + int(r['count'])
            elif r['cause'] != 'timeout':  # timeout = gave up at the deadline, counted in failed
                retried[x] = retried.get(x, 0) + int(r['count'])
    fi = ser['cols'].index('failed')
    ser['cols'] += ['retried', 'resent']
    for row in ser['rows']:
        a = int(row[0] + t0)
        avg = lambda d: round(sum(d.get(x, 0) for x in range(a, a + step)) / step, 2)
        row[fi] = avg(fin)
        row += [avg(retried), avg(resent)]
    o = jl(os.path.join(p, 'main', 'outcomes.json')) or {}
    ser['outcomes'] = dict(measured=outcome_summary(o.get('measured')),
                           phases=[outcome_summary(x) for x in o.get('phases', []) if x.get('measured')])
    sa = jl(os.path.join(p, 'main', 'steps-after-backlog.json'))
    if sa:
        ser['steps'] = dict(exec=sa.get('step_executions'), exp=sa.get('step_executions_expected'))
    lg = jl(os.path.join(p, 'main', 'loadgen-check.json')) or (jl(os.path.join(p, 'main', 'evaluation.json')) or {}).get('loadgen')
    if lg:
        ser['loadgen'] = {k: lg.get(k) for k in ('cpu_share', 'send_lag_p99_ms', 'saturated') if k in lg}
    ser['failKind'] = 'final'
    return ser


def usable(rundir):
    run = jl(os.path.join(rundir, 'run.json')) or {}
    return run.get('time_scale', 1) == 1


def find_run(bl, test, need):
    """the latest batch's run of <test> that has the file <need> under main/; S3 and S4 variants by workload directory"""
    w, rdir = RUNDIR.get(test, ('*', test))
    for b in bl:
        for d in sorted(glob.glob(os.path.join(b, w, rdir))):
            if os.path.exists(os.path.join(d, 'main', need)) and usable(d) and not skipped(d):
                return b, d
    return None, None


sf = {k: {} for k in TESTS}
for s in stacks:
    for prof in profiles:
        bl = batches(s, prof)
        b, p = find_run(bl, 's2', 'evaluation.json')
        t = phase_table(p) if p else None
        if t:
            ser = run_series(p, step=60)
            if ser:
                t['series'] = dict(cols=ser['cols'], rows=ser['rows'], phases=ser['phases'])
            t['date'] = date_of(b)
            sf['s2'].setdefault(s, {})[prof] = t
        for test in ('s3', 's4', 'f1a', 'f1b', 'f2a', 'f2b'):
            b, p = find_run(bl, test, 'merged/report.json')
            if not p:
                continue
            if os.path.exists(os.path.join(p, 'main', 'outcomes.csv')):
                ser = outcome_run(p)
            elif os.path.exists(os.path.join(p, 'main', 'completion.csv')):
                ser = run_series(p, step=5, async_=True)
            else:
                ser = run_series(p, step=5)
            if ser:
                ser['date'] = date_of(b)
                sf[test].setdefault(s, {})[prof] = ser

# measured step executions per second (stepseries.py): [seconds from t0, steps/s]
if A.steps:
    for t, per in sf.items():
        for s, pp in per.items():
            for prof, run in pp.items():
                st = jl(os.path.join(A.steps, f'{s}-{prof}-{t}.json'))
                if st and st.get('t0') == run.get('t0'):
                    run['stepsps'] = dict(step=st['step_s'], win=st['window_s'], rows=st['rows'])

data = dict(generated=datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%d %H:%M UTC'),
            systems=[s for s in stacks if s in matrix or any(s in v for v in sf.values())],
            profiles=[p for p in profiles if any(p in pp for pp in matrix.values()) or any(p in pp for v in sf.values() for pp in v.values())],
            matrix=matrix, sf=sf)
txt = json.dumps(data, separators=(',', ':'))
for bad in ('.ec2.internal', 'ip-10-', 'dkr.ecr', '"zone"', '"pod"', '"batch"'):
    assert bad not in txt, f'private detail in the output: {bad}'
with open(A.out, 'w') as f:
    f.write(txt)
print('wrote', A.out, len(txt), 'bytes; systems', data['systems'], 'profiles', data['profiles'], file=sys.stderr)
for s, pp in matrix.items():
    for prof, o in pp.items():
        print(' matrix', s, prof, {w: (e.get('date') if isinstance(e, dict) else None) for w, e in o['w'].items()}, file=sys.stderr)
for t, per in sf.items():
    print(' ', t, {s: {p: r.get('date') for p, r in pp.items()} for s, pp in per.items()}, file=sys.stderr)
