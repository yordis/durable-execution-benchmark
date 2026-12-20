/* ==================================================================== configuration
   Everything that names a system, a storage profile or a workload. Adding a system: a stack name here (SYSNAME,
   SYSLONG, SHAPE), its color tokens --c-<stack> in report.css (light and dark), and its row in WLINFO.impl. */

/* Systems, in page order. The data set lists the stacks it holds (DATA.systems); stacks not named here are shown
   under their stack name with a circle. */
const SYSNAME = { restate: "Restate", dbos: "DBOS", "durable-nats": "durable-nats", temporal: "Temporal", "temporal-6n": "Temporal 6n" };
const SYSLONG = { restate: "Restate", dbos: "DBOS", "durable-nats": "durable-nats", temporal: "Temporal, 3 nodes", "temporal-6n": "Temporal, 6 nodes" };
/* identity is carried by shape and colour together, so a chart reads without colour too */
const SHAPE = { restate: "circle", dbos: "square", "durable-nats": "hexagon", temporal: "triangle", "temporal-6n": "diamond" };
/* the systems whose implementations WLINFO describes, one row each */
const IMPL_SYSTEMS = ["restate", "temporal", "dbos", "durable-nats"];

/* Storage profiles (SETUP.md §3) */
const PROFNAME = { local: "Local NVMe", ebs: "EBS gp3" };
const PROFMETA = { local: "c8gd.4xlarge · 950 GB instance store", ebs: "c8g.4xlarge · gp3 1,000 GiB, 20k IOPS" };

/* The max must hold for 10 minutes (WORKLOAD.md §3.3). */
const MAX_HOLD_S = 600;
/* Search steps above the max that the latency charts and tables show: the failed ones with the lowest rates, this many
   (extract.py FAILED_ABOVE_MAX). A 60 s step that passed above the max isn't shown: it passed for 60 s, not for 10
   minutes. The step-by-step chart shows every step. */
const FAILED_SHOWN = 3;

/* Workloads (WORKLOAD.md §1, §4–§7). Two groups: the workflow latency/scalability tests W1–W4 (W1 inline steps, W2
   activities, W3 parallel steps, W4 sub-workflows) and the stateful actor latency/scalability tests (A1). */
const WLS = ["w1a", "w1b", "w2a", "w2b", "w3a", "w3b", "w4", "a1"];
const WLID = { w1a: "W1a", w1b: "W1b", w2a: "W2a", w2b: "W2b", w3a: "W3a", w3b: "W3b", w4: "W4", a1: "A1" };

/* Throughput units (WORKLOAD.md §3.1). One request starts one top-level workflow, so rates are in workflows/s, each
   with the durable steps it runs in steps/s (activities/s for Temporal, whose steps are activities). W4's 8
   sub-workflows aren't counted as workflows. A1 has its own unit. */
const STEPS = { w1a: 3, w1b: 10, w2a: 3, w2b: 10, w3a: 8, w3b: 24, w4: 24 };
const OWN_UNIT = { a1: "actor updates/s" };
const stepUnit = sys => /^temporal/.test(sys || "") ? "activities/s" : "steps/s";

const WLINFO = {
  w1a: { name: "Sequential 3 step workflow", group: "W1: inline steps", what: "One execution runs 3 durable steps, one after another.",
    impl: { restate: "Service handler with 3 ctx.run calls", temporal: "Workflow with 3 activities, dispatched eagerly to the worker that runs the workflow", dbos: "Workflow with 3 steps, started by the app's HTTP handler, which waits for the result in-process", "durable-nats": "Workflow with 3 ctx.run steps, started by the app's HTTP handler, which waits on the run's result" } },
  w1b: { name: "Sequential 10 step workflow", group: "W1: inline steps", what: "The same as W1a, with 10 steps.",
    impl: { restate: "Service handler with 10 ctx.run calls", temporal: "Workflow with 10 activities (eager dispatch)", dbos: "Workflow with 10 steps", "durable-nats": "Workflow with 10 steps" } },
  w2a: { name: "Sequential 3 activities workflow", group: "W2: activities", what: "W1a with each step a durable function on a separate pool of app pods (6 parent pods, 12 branch pods). Each result is durable before the next step starts. W2a minus W1a is the cost of sending each step to another pod.",
    impl: { restate: "Handler calls Branch.step(i) 3 times in sequence, in the request's scope", temporal: "Activities on task queue branch, polled only by the branch pods, so never eager", dbos: "Child workflow per step on queue branch; the parent polls its result every 100 ms", "durable-nats": "3 ctx.rpc calls in sequence to function version branch-step, which only the branch pods serve (ctx.rpc cannot target another group)" } },
  w2b: { name: "Sequential 10 activities workflow", group: "W2: activities", what: "W1b with each of its 10 steps sent to the branch pods, one after another. W2b minus W1b is the cost of sending.",
    impl: { restate: "10 Branch.step calls in sequence", temporal: "10 activities on task queue branch", dbos: "10 child workflows on queue branch, awaited in turn", "durable-nats": "10 ctx.rpc calls to version branch-step on the branch pods" } },
  w3a: { name: "Single parallel step workflow", group: "W3: parallel steps", what: "One execution runs 8 durable steps in parallel and joins them: 8 steps per request.",
    impl: { restate: "RestatePromise.all over 8 ctx.run calls", temporal: "8 activities and Promise.all", dbos: "8 steps and Promise.allSettled", "durable-nats": "8 steps in parallel" } },
  w3b: { name: "Parallel step-sequences workflow", group: "W3: parallel steps", what: "8 branches of 3 steps each, in the same execution or process, joined: the same 24 steps as W4 without sending them to another pod.",
    impl: { restate: "Durable coroutines: 8 × spawn(branch), then all", temporal: "8 async branches in the workflow function, 3 activities each", dbos: "8 × startWorkflow(branch) without a queue, so the children run in the parent's process", "durable-nats": "8 parallel branches of 3 steps each" } },
  w4: { name: "Parallel sub-workflows workflow", group: "W4: sub-workflows", what: "One execution starts 8 sub-workflows of 3 steps each on the branch pods and joins them: 24 steps and 8 child records per request. W4 minus W3b is the cost of sending. S2, F1, F2 and the b variants of S3 and S4 run this workload.",
    impl: { restate: "8 Branch.run calls in the request's scope, joined with RestatePromise.all", temporal: "8 child workflows on task queue branch, each running 3 activities there", dbos: "8 children on queue branch, dequeued only by branch pods; the parent awaits each with getResult", "durable-nats": "8 beginStep children, each one ctx.rpc to version branch-w4 on the branch pods, joined" } },
  a1: { name: "Actor writes with hot actor subset", group: "A: stateful actors", what: "Exactly-once increment of one of 10 counters on one of 1M preloaded actors. Updates to an actor are serialized; 80% of requests are uniform over all actors, 20% go to 100 hot ones.",
    impl: { restate: "Virtual Object Counter, exclusive handler add, state keys c0–c9", temporal: "One entity workflow per actor; Update-with-Start, continue-as-new when suggested", dbos: "One transaction per request: UPDATE … SET vals[i] = vals[i] + d, committed with the completion marker", "durable-nats": "Not supported: durable-nats has no actor or keyed-state primitive" } },
};
/* what one unit of throughput is, per workload */
const WLUNIT = {
  w2a: "Throughput in workflows/s and steps/s: each workflow runs 3 steps (activities in Temporal), so steps/s is 3 × workflows/s. A remote step counts as a step also where the system runs it as a child workflow (DBOS).",
  w2b: "Throughput in workflows/s and steps/s: each workflow runs 10 steps (activities in Temporal), so steps/s is 10 × workflows/s. A remote step counts as a step also where the system runs it as a child workflow (DBOS).",
  w3b: "Throughput in workflows/s and steps/s: each workflow runs 24 steps (activities in Temporal), so steps/s is 24 × workflows/s. DBOS's 8 child workflows per request aren't counted as workflows.",
  w4: "Throughput in workflows/s and steps/s: each workflow runs 24 steps (activities in Temporal), so steps/s is 24 × workflows/s. Its 8 sub-workflows aren't counted as workflows.",
  a1: "Throughput in actor updates/s. One update is one call of the actor's Virtual Object handler in Restate (no ctx.run step), one Update to the actor's entity workflow in Temporal (no activity), and one workflow with one transaction step in DBOS."
};

/* S and F tests (WORKLOAD.md §8–§12): section, heading, the default description, and the name of each measured
   phase. A phase's share of the max, from the run's manifest, is appended to its name. S3 and S4 run timed W1b
   (WORKLOAD.md §3.4). */
const ASYNC_TEXT = "Submitted asynchronously: the load generator submits at the test's rate without waiting for the result, each request with its ID, so a retried submission never creates a second execution. A submission not accepted within 60 s of its scheduled time fails, and collectors fetch every request's result, for up to 30 minutes after its scheduled time.";
const TESTS = {
  s2: { code: "S2", title: "Soak: 2 hours at 70% of max", intro: "W4 at 70% of max for 2 hours, measured in eight 15-minute windows; the system holds the load if every window passes the max search's pass criteria. Completed executions are kept for the standard retention, so nothing is deleted during the run." },
  s3: { code: "S3", title: "Overload", phases: ["baseline", "overload", "recovery"], wl: "w1b",
    intro: "Timed W1b (10 sequential steps) at shares of each system's W1b max: a 5-minute baseline, a 10-minute overload above the max, and a 15-minute recovery at the baseline rate. " + ASYNC_TEXT },
  s4: { code: "S4", title: "Scale-out under load", phases: ["baseline", "before join", "after join"], wl: "w1b",
    intro: "Timed W1b at shares of each system's W1b max: a baseline, then an overload above the max. 2 minutes into the overload, 3 standby server nodes, one per zone, join the cluster through each system's documented procedure, and the app pool doubles from 18 to 36 pods on 3 standby app nodes, so app CPU doesn't cap the scale-out. Submitted asynchronously, as S3. The cluster recovered if completions keep up (t_keepup) and the backlog is back at its baseline level (t_drain) within 10 minutes of the join." },
  f1a: { code: "F1a", title: "App crashes: rolling kills", phases: ["baseline", "kills every 30 s", "after"],
    intro: "After a 5 min baseline, one app container gets SIGKILL every 30 s for 9 minutes, each of the 18 pods once in a fixed random order; Kubernetes restarts it in place. Both pools are hit: parents waiting for children, and children in flight. Re-executed steps come from the per-pod step counters." },
  f1b: { code: "F1b", title: "App crashes: one app node at once", phases: ["baseline", "after the burst"],
    intro: "Every app container on one app node (6 pods, both pools) is killed at the same moment, after a 5 min baseline; 5 minutes observed afterwards." },
  f2a: { code: "F2a", title: "Zone outage of the server tier; the node returns", phases: ["baseline", "outage", "node back"],
    intro: "At t0 every server node of the system in one zone goes silent: all its traffic is dropped (peers see no closed connections), its kubelet stops, and the system's processes on it are killed. App, load generator and infra nodes keep running. Then the network and kubelet come back, and the processes restart with their data." },
  f2b: { code: "F2b", title: "Zone outage of the server tier, for the rest of the run", phases: ["baseline", "outage to the end"],
    intro: "The same fault, but the node doesn't come back during the 20 minutes after t0. Does the system return to its baseline on two zones?" }
};
const STABILITY = ["s2", "s3", "s4"];
const FAILOVER = ["f1a", "f1b", "f2a", "f2b"];
/* systems a test doesn't apply to, and why (WORKLOAD.md); a notes file can add or replace these */
const S4_NOT_PART = { dbos: "Not part of the test: every DBOS write goes to one Postgres primary, and the open-source stack has no way to add write capacity on new nodes.",
  "durable-nats": "Not part of the test: the engine does not discover or rebalance partition assignments, so it has no way to take on new nodes.",
  "temporal-6n": "Not part of the test: S4 runs on Temporal's 3-node layout." };
const NOT_PART = { s4: S4_NOT_PART };
