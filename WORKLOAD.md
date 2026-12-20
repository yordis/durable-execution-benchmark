# Workloads

This file defines the benchmark: the workloads and tests, how they run and how they are measured, and what a system must support to take part. It describes one complete, fresh execution of the benchmark.

The benchmark scenarios represent different real-world usage patterns. Additional scenarios may be added in the future. By nature of the diversity of real-world use cases, this benchmark is not complete and only gives an indication of performance characteristics.

The workloads will evolve over time and we plan to rerun them occasionally, as new versions of the systems get released.

Other files:
- **How each system implements the definition:** `restate/WORKLOAD_RESTATE.md`, `temporal/WORKLOAD_TEMPORAL.md`, `dbos/WORKLOAD_DBOS.md` and `durable-nats/WORKLOAD_DURABLE_NATS.md`. To add a system, give it a directory of its own, as in §2.4.
- **Topology rules, nodes, storage profiles, run mode and parity rules:** `SETUP.md`.
- **Results of the latest benchmark run:** `RESULTS.md`.

## 1. Overview

**Workflow Latency/Scalability Tests (W)**

These tests determine the latencies (p50/p99) for different workloads at different throughput rates and find the maximum throughput that the systems can sustain before the latencies of executions increase massively, meaning that the system cannot keep up anymore (frequently called the knee of the throughput/latency chart). See §3.2, §3.3 for details.

| Benchmark | ID | Workflow | What one request does | Load | Headline metrics |
|---|---|---|---|---|---|
| W1: inline steps (§4) | W1a | Sequential 3 step workflow | One execution runs 3 durable steps, one after another | Low, max, high | p50/p99, max throughput |
| | W1b | Sequential 10 step workflow | The same with 10 steps | Low, max, high | p50/p99, max throughput |
| W2: activities (§5) | W2a | Sequential 3 activities workflow | W1a with each step a durable function on a separate pool of app pods | Low, max, high | p50/p99, max throughput, W2a − W1a |
| | W2b | Sequential 10 activities workflow | W1b with each step a durable function on a separate pool of app pods | Low, max, high | p50/p99, max throughput, W2b − W1b |
| W3: parallel steps (§6) | W3a | Single parallel step workflow | One execution runs 8 durable steps in parallel and joins them | Low, max, high | p99, max throughput |
| | W3b | Parallel step-sequences workflow | One execution runs 8 branches of 3 steps each in the same execution or process and joins them | Low, max, high | p99, max throughput |
| W4: sub-workflows (§6) | W4 | Parallel sub-workflows workflow | One execution starts 8 sub-workflows of 3 steps each on a separate pool of app pods and joins them | Low, max, high | p99, max throughput, W4 − W3b, spread over the branch pods |

**Stateful Actor Latency/Scalability Tests (A)**

The same measurements as the W tests, for durable actors: keyed state whose updates the system serializes per key.

| ID | Workload | What one request does | Load | Headline metrics |
|---|---|---|---|---|
| A1 (§7) | Actor writes with hot actor subset | Exactly-once increment of one of 10 counters on one of 1M actors. Updates to an actor are serialized, and 20% of the traffic goes to 100 hot actors | Low (100/s), max, high | p99 hot and uniform, max throughput, correctness |

**Stability Tests (S):**

These tests evaluate how the systems behave under sustained load or overload, using both step- and activity workflows.

| ID | Test | Load | Headline metrics |
|---|---|---|---|
| S2 (§8) | Soak, at the standard retention | 70% of max for 2 h | p99 per 15 min window; holds the load or not |
| S3 (§9) | Overload, on timed W1b | 30% of max for 5 min, 150% for 10 min, back to 30% for 15 min | Outcomes, the per-second series, time to accept work again and to work off the backlog |
| S4 (§10) | Scale-out under load, on timed W1b | 50% of max for 2 min, then 130% for 12 min; after 2 min of the 130%, 3 server nodes join, one per AZ, and the app tier doubles | Recovered or not, time to keep up, time to drain |

**Failover tests (F):**

Tests that examine the behavior under failures: Application pod failures and DB / Orchestrator failures.

| ID | Test | Fault | Headline metrics |
|---|---|---|---|
| F1a (§11) | Rolling app pod kills | One app container killed every 30 s for 9 min, each of the 18 once | Outcomes, the per-second series, impact per kill, re-executed steps |
| F1b (§11) | App node burst | Every app container on one app node at once | The same |
| F2a (§12) | One AZ's server tier down, then back | The system's server node(s) in one AZ cut off for 3 min | Outcomes, the per-second series, times to recover from the loss and from the return |
| F2b (§12) | One AZ's server tier lost | The same, for the rest of the run (20 min) | Whether the system gets back to its baseline on two AZs |


## 2. Requirements for every system

### 2.1 What a system must support

| Capability | Needed by |
|---|---|
| Durable execution of a request, whose steps are durable before the next step starts (§2.2) | all |
| Deduplication on a request ID that the client chooses: a repeated submission with the same ID finds the first one and never starts a second execution | all: the load generator retries with the same ID |
| A durable function or sub-workflow that runs on a separate pool of app processes and returns its result to the caller | W2a, W2b, W4 |
| Steps or branches that run concurrently in one execution and are joined | W3a, W3b |
| Keyed state with exactly-once updates, serialized per key, for 1M keys | A1 |
| Asynchronous submission: the system answers once it has accepted the request durably, and the request's result can be fetched later by its ID | S3, S4, F1, F2 |
| A server tier on 3 nodes in 3 AZs that acknowledges a write only once it exists in 2 AZs (`SETUP.md` §5), and keeps serving when one AZ is lost | all; F2 |
| Adding server nodes to a running cluster | S4 only |

- A system that lacks a capability doesn't run the workloads that need it. Its file says why, and the report lists the gap.
- Where a system offers a capability in another form, its file says how the workload maps onto it, and its results carry that note.

### 2.2 Rules for the app code

| Rule | Detail |
|---|---|
| Language | TypeScript on Node.js, with each system's own SDK (versions in `SETUP.md` §1) |
| Step | An in-process function that returns 128 bytes and does no I/O |
| Durable step | A step's result is durable before the next step starts, and a completed step isn't run again after a crash or a replay. A mechanism that makes step results durable only later, together with other work, doesn't count as a durable step |
| Primitives | Each workload uses the system's general-purpose primitive for its shape: a durable function, workflow or service handler, a sub-workflow, keyed state, a queue. The system's file names the primitive per workload |
| Request ID | Every logical request carries one ID, which the system deduplicates on (§2.1) |
| App tier | The same pod layout for every system: 18 pods of 2 vCPU and 4 GiB, each running 2 Node.js processes. W2a, W2b and W4 split them into 6 parent pods and 12 branch pods (`SETUP.md` §4) |
| Correctness | Every workload has a post-run check, listed with the workload. Each step counts its executions in a per-pod metric, so re-executions show up |

### 2.3 Configuration

- **Standard mode:** each system runs one configuration, frozen before the first measured run (`SETUP.md` §2).
- **Part of the definition, not tuning:** a setting that a workload or test needs, such as a feature it uses, a limit it imposes, a retention it sets or the pool a piece of its code runs on. It changes the same way in every system, and the system's file lists it.
- **Timeouts:** failure-detection timeouts stay at their defaults.

### 2.4 The system's directory

Each system has a top-level directory, `<system>/`, with:
- `WORKLOAD_<SYSTEM>.md`: how the system meets this definition (below);
- `<SYSTEM>.md`: its deployment and configuration baseline (`SETUP.md` §6);
- the app that implements the workloads, its deployment scripts and manifests (`setup/`), and example env files for the run orchestrator (`env/`).

The load generator gets a target for the system (`loadgen/target_<system>.go`), and the orchestrator calls the system's script, `<system>/setup/<system>.sh`.

`WORKLOAD_<SYSTEM>.md` says how the system meets this definition, in this order:
1. **Execution model:** the primitive each workload uses, how a step is made durable, the request ID, and how the load generator reaches the system (protocol, connections).
2. **W1–W4 and A1,** one section each: the implementation, the settings the workload needs, and any metrics specific to the system.
3. **Asynchronous submission** (§3.5): how a request is submitted and deduplicated, how its result is collected, and where timed W4 takes its start and end times.
4. **S2:** the system's retention settings, which no completed execution reaches during the run.
5. **S4:** how nodes join, and how the replication rule is checked after the join; or why the system doesn't run S4.
6. **F2:** which nodes the fault takes down, and how the client's connections notice the loss.
7. **Code sketch.**

## 3. Running and measuring

### 3.1 Load generator

- **Placement:** Go, in the cluster (`loadgen/`). 3 instances, one per load generator node, each sends a third of the total rate.
- **Open loop:** arrivals are Poisson. Requests go out at their scheduled times whatever the latency, so a slow system doesn't slow the offered load.
- **Synchronous runs** (the W load points and S2): the client waits for each result. A failed attempt is retried with the same ID until 5 min after its scheduled time. Latency counts from the scheduled send time, so retries and queueing in the load generator are included.
- **Asynchronous runs** (S3, S4, F1, F2): §3.5.
- **Timing:** W1–W4 and A1 measure latency as the client observes it. Node clocks are synchronized with Amazon Time Sync.
- **Time series:** one row (`intervals.csv`) and one latency histogram (`latency.hlog`) per second. Prometheus records CPU, memory, disk use and disk writes per server node.

**The load generator must keep up.** A run whose load generator ran short of CPU measures the load generator, not the system. Every run records:
- the highest 1-min CPU of any load generator pod, against its node's cores;
- the send lag: how late each request's first attempt started after its scheduled time, per phase (p50, p99, max) and per second (`send_lag_max_ms` in `intervals.csv`).

**Only the time before the system falls behind counts.** Once a system falls behind, a synchronous load generator holds every unanswered request open and retries timed-out ones on new connections, so it can saturate as a consequence of the system's overload rather than as its cause.
- **Falling behind:** the first of 5 seconds in a row in which the system completed fewer than 80% of the offered rate, not counting the run's first 10 s.
- **A run that never fell behind** is flagged `saturated` when that CPU exceeds 80% of the node's cores, or the p99 send lag exceeds 100 ms.
- **A run that fell behind** is flagged `saturated` only if the load generator was short before that second: a 1-min CPU above 80% of the node's cores up to it, or a send lag above 100 ms in each of 5 seconds in a row starting at or before it.
- **A run that fell behind in its first seconds** has no 1-min CPU reading before that second. The send lag alone decides, and `evaluation.json` records the CPU as not measured (`cpu_measured: false`).
- `evaluation.json` records the second the system fell behind (`behind_at`), the values before it, and the whole-run verdict (`saturated_anytime`).
- **Checking a stored run again:** `setup/orchestrator/lgcheck.sh` applies the same rule to a run's stored files and writes `loadgen-check.json` next to its `evaluation.json`.

Flagged runs are reported as such and aren't used as results.

**Throughput units.** Rates are set and reported per request, and one request starts one top-level workflow. Every throughput a result shows is given in workflows/s together with the durable steps those workflows run, in steps/s (activities/s for Temporal, whose steps are activities):

| Workload | Steps per workflow | Not counted as workflows |
|---|---|---|
| W1a, W2a | 3 | W2a's remote steps, also where a system runs them as child workflows |
| W1b, W2b | 10 | W2b's remote steps, as for W2a |
| W3a | 8 | — |
| W3b | 24 | child executions a system creates for the branches |
| W4 | 24 | the 8 sub-workflows per request |

A1 keeps its own unit, actor updates/s, because one update isn't the same unit of work in every system. Each system's file says what one is.

### 3.2 Runs and load points

**Every run starts from a reset system:** fresh cluster state, fresh app pods and, for A1, a fresh preload.

**Load points, W1–W4 and A1:**

| Point | Total rate | Timing |
|---|---|---|
| Low | 100 requests/s for every system (A1: 100 actor updates/s) | 60 s warmup, then 5 min measured |
| Max | The max search (§3.3) | 30 s warmup per step; 60 s measured per ramp step, 10 min per confirmation and bisection step |
| High | 75% of that system's max | 60 s warmup, then 5 min measured |

**Pass or fail:** a low or high point that fails the max-search pass criteria (§3.3), with the p99 limit of that workload's search, is reported as failed. The max holds for 10 min on the search's system state, but a lower rate can still fail on a reset system. Such a point is kept as measured and reported as failed; it doesn't change the max.

**Order:** each workload's max search runs before its high point. All S and F tests run after the W4 max search of the same system, layout, storage profile and mode.

**Quiet check:** the same for every system.
- After each reset, the harness waits 2 min, then records the CPU used by the server tier's containers, as a 1-min average from Prometheus. That is the idle level.
- The server tier is quiet when four readings in a row, 15 s apart, are at most the idle level plus 1 core or plus 25%, whichever is larger.
- The check runs after an A1 preload (§7) and between max-search steps. Between steps it starts once the app pods' step counter has stood still for 60 s and the system reports no queued work.
- Each wait ends after 30 min at the most. The run manifest records every wait, its length and whether it ended quiet.

### 3.3 Max search

The search runs on one system state: one reset before it, and the quiet check before each step.

**Reference step:** 10 requests/s, 30 s warmup and 60 s measured. Its merged p50 over all instances sets the search's p99 limit:
- **p99 limit** = max(1 s, 10 × the reference p50).
- **Why relative:** a step passes while the tail stays within 10× the system's own unloaded latency, so the max measures capacity rather than base latency. A system whose base latency is near 1 s would fail a fixed 1 s limit at every rate.
- **Why the floor:** systems with a p50 under 100 ms keep 1 s, which is more than 10× their latency. The floor only loosens the limit for the faster systems, so a slower system never gets a looser budget, relative to its own latency, than a faster one.
- **Why 10/s:** the low point already loads some systems, so its latency isn't an unloaded latency.

**Search:** the max must hold for 10 minutes. Short steps find the range; held steps fix the max.
- **Ramp** (30 s warmup, 60 s measured per step): the first step runs at the start rate, a parameter of the run (500 requests/s unless set per workload). It should pass, so that the search ramps up from a passing rate rather than stepping down from an overload, which would leave later steps on an overloaded system state. The rate steps up ×1.5 per step until a step fails. If the first step fails, the rate steps down ×1/1.5 until a step passes.
- **Confirmation** (30 s warmup, 10 min measured): the highest rate that passed the ramp is held. If it fails, the rate steps down ×1/1.5 in held steps until one passes.
- **Bisection:** 3 held steps follow, each at the midpoint of the highest rate that passed a held step and the lowest rate that failed.
- **Max** = the highest rate that passed a held step. If no held step passes, there is no max.
- **Results that aren't monotonic are kept:** a held step can fail at a rate that passed 60 s, and a later point at a lower rate (the high point) can fail although the max held. Such a step or point is reported as failed, as measured, and doesn't change the max.

**A step passes if,** over its measured phase and all load generator instances:
- at least 99% of the scheduled requests succeed;
- no request fails, is dropped (more than `--max-inflight` in flight) or is still unfinished after the drain;
- p99 latency is at most the search's limit. The check uses the largest per-instance p99, which bounds the merged p99 from above.

**Extension above the max:** it records how the system behaves above its max, so that other limits can be evaluated later without new runs.
- After the bisection, the search continues from the highest rate it measured, in ×1.25 steps of 60 s measured on the same system state, with the same settling and quiet check before each step.
- It stops after the first step whose p99 exceeds 10 s, or that loses more than 1% of its scheduled requests (failed, dropped or unfinished), or after 10 steps.
- The extension doesn't change the max.

**Reported:**
- every max, with the search's p99 limit, because the limits differ by system and workload;
- for every step, its length and the merged latency over all instances (p50, p90, p99, p99.9, max; per key class for A1), next to the pass criteria;
- the max under fixed p99 limits of 1, 2, 5 and 10 s, from the held steps: the highest held rate that passes under that limit, below the lowest held rate that fails under it. Only the search's own limit gets bisection steps, so these are coarser, and none is above the highest held step.

### 3.4 Load-shape and failover tests: common rules

- **Workloads:** S2 runs W4. F1 and F2 run timed W4, which also returns its start and end times (§3.5). S3 and S4 run timed W1b (§3.5).
- **Max:** every percentage refers to the max (§3.3) of the workload the test runs, W4 or W1b, of the same system, layout, storage profile and mode.
- **Reset:** every run starts from a reset system (§3.2).
- **Settings:** a setting that a test changes is part of its definition (§2.3).
- **Load generator:** S2 is synchronous (§3.1), so rejected requests come back as retries, as they would from real clients. S3, S4, F1 and F2 submit asynchronously (§3.5). There `--max-inflight` is raised so that it doesn't bind, and any drops are reported.
- **Measured at the client:** the results come from what the load generator sent and what it got back, the same way for every system. The harness doesn't collect system-internal state, such as partition leaders, history shards, replica catch-up or which node is the database primary.
- **Faults** (F1, F2): the harness injects every fault at a fixed time from the start of the measured phase. The run manifest records each fault with its timestamp and its target: pods, node and AZ.
- **Run names:** the test and workload replace the workload, for example `restate/local/standard/S3-W4`.

### 3.5 Asynchronous submission and outcomes (S3, S4, F1, F2)

These tests ask whether a system accepts work and keeps up with it under overload and failures. A request counts as failed only if the system didn't accept it or didn't complete it, never because it was slow.

**Timed W4:** W4's 8 branches on the branch pods, 3 sequential steps each, joined by the parent. It returns the plain W4 result together with when the work started and when it produced the result: `{start, end, result}`, in Unix ms. W4 itself is unchanged, and the W load points run it.
- **`start`:** each branch's first step records when it began and returns that time with its value. `start` is the earliest of the 8. The time is durable as part of a step that every system writes anyway, so no system makes an extra durable write for it, and a replayed or recovered workflow keeps it.
- **`end`:** when the workflow has all 8 branch results, before the system records the completion. A replayed or recovered workflow must return the same result as the original run, so a system that checks a replayed result against the recorded one takes `end` inside a step. The system's file says where it takes `end`.
- **Precision:** a completion time compares the load generator's clock (the scheduled time) with the app's, the worker's or a server's clock (`end`). The clocks are synchronized, typically to within a millisecond, but the systems take `end` at slightly different points. So these completion times aren't exact latencies. They show whether a system keeps up with the offered rate, at the scale of seconds and minutes. The W load points measure response latency.
- **Timed W1b:** W1b's 10 sequential steps, with `start` taken in the first step and `end` as in timed W4. S3 and S4 run it.

**Submission:**
- Asynchronous, at the test's rate. The system answers once it has accepted the request durably.
- Each submission carries the request ID, so a repeated submission finds a request the system may already have accepted, and never creates a second execution.
- A submission still unanswered after 10 s is cut and sent again at once. The next cuts come after 20 s and 30 s, each ±10%. An attempt that fails at once (an error answer, a refused connection) is retried after a backoff of 50 ms that doubles up to 1 s.
- A request the system hasn't accepted 60 s after its scheduled time has failed: **not accepted** (`--request-deadline 60s --reattach-after 10s --reattach-max 30s`).
- The rule is the same for every system and every one of these tests. F2 adds connection pings (§12).

**Collection:**
- Each load generator has a fixed pool of 16 collectors. They fetch the result of every submitted request, oldest first, with each system's own means.
- Requests that weren't accepted are collected too: a submission that timed out may still have reached the system, which then runs it.
- A collector stays with one request, in waits of up to 30 s, until it has the result or 30 min have passed since the request's scheduled time. Then it looks once more without waiting, so a request that finished is recorded with its times however late its collector got to it.
- Collection therefore trails the scheduled times by at most 30 min, and a run ends at most about 30 min after its last request.
- The completion time is the result's `end` minus the scheduled time, so the moment of collection doesn't change it, and the pool's size bounds the load that collection adds.
- A workflow that failed in the system is reported as failed, not waited for.
- The load generator checks every result: all 8 branch results must be present (timed W1b: the last step's 128 bytes).

**Outcomes,** per request (`loadgen outcomes`, from the request logs):
- **(a) Failed,** of two kinds, reported separately:
  - **not accepted:** the submission still failed 60 s after the scheduled time, by cause. For these requests, what the collectors found is reported too: `ok` means the system ran the request anyway;
  - **not completed:** accepted, but not completed within 30 min of the scheduled time, completed with an incomplete result, or failed in the system.

  Requests the load generator couldn't send, because its limit on submissions in flight was full, also count as failed, but are listed apart as a client limit.
- **(b) Completed in more than 5 min.**
- **(c) Completed in more than 10 min,** a part of (b).

Each is reported as a count and as a share of the requests scheduled, per phase (by the phase a request was scheduled in) and over the measured phases. With them come percentiles (p50, p90, p99, p99.9, max) of the completion time, of the start delay (start − scheduled time) and of the execution time (end − start), and the counts and completion times per scheduled second.

**Per-second series:** every one of these tests, in every system, reports the same five values per second, all from the load generator's submissions and the collected results.

| Series | Counted per second | File, column |
|---|---|---|
| Offered | requests scheduled | `outcomes.csv`, `scheduled` (by the second a request was scheduled in) |
| Accepted | submissions the system accepted | `completion.csv`, `accepted` (by the second the system accepted it) |
| Not accepted | requests not accepted within 60 s | `outcomes.csv`, `not_accepted` (by scheduled second) |
| Completed | accepted requests that completed | `completion.csv`, `completed` (by the workflow's `end`) |
| Backlog | accepted so far minus completed so far | `completion.csv`, `backlog` |

Also per second: failed submission attempts by cause and re-attaches (`attempts.csv`), and p50, p99 and max completion time by scheduled second (`outcomes.csv`).

**Derived times,** from the series, relative to each test's event (S3: the end of the overload; S4: the join; F1, F2: the fault):
- **t_accept:** until the start of the first 30 s with no failed submission attempt;
- **t_keepup:** until the start of the first 60 s in which completions are at least the accepted submissions;
- **t_clear:** until the system has completed as many requests as it had accepted by the event;
- **t_drain:** until the backlog is back to its largest level during the baseline (the first measured phase).

## 4. W1: inline steps (W1a, W1b)

**One request:** one execution runs N durable steps in sequence, inline in the workflow, and returns the last step's result: N = 3 in W1a (sequential 3 step workflow), N = 10 in W1b (sequential 10 step workflow).

**Pods:** all 18 app pods run the workflow and its steps.

**Metrics:** latency at the low and high points, and max throughput (§3.2, §3.3).

**Correctness:** step executions = N × completed requests, when no faults are injected.

## 5. W2: activities (W2a, W2b)

**One request:** W1a and W1b again, with each step sent to the branch pool as its own durable function (an activity), the way W4 sends its sub-workflows: W2a is the sequential 3 activities workflow, W2b the sequential 10 activities workflow. The execution on a parent pod calls it and waits for its result, which is durable before the next step starts.

**Requirement:** every step runs on a branch pod, never in the caller's process. A system that would run it in the caller's process, for example by dispatching it eagerly to the caller's own worker, routes it to the branch pool.

**Pods:** 6 parent pods and 12 branch pods.

**Metrics:** as W1a and W1b, plus W2a − W1a and W2b − W1b: what it costs to send each step to another process.

**Correctness:** step executions = N × completed requests, counted on the branch pods.

## 6. W3, W4: parallel steps and sub-workflows (W3a, W3b, W4)

Fan-out of 8, then join. W3 (parallel steps) runs the 8 branches inside the execution; W4 (sub-workflows) runs them as sub-workflows on the branch pool.

| | One request | Durable work per request |
|---|---|---|
| W3a: single parallel step workflow | One execution runs 8 single steps in parallel and joins them | 8 steps |
| W3b: parallel step-sequences workflow | One execution runs 8 branches of 3 sequential steps each, concurrently, in the same execution or process, and joins them | 24 steps; child executions only where the system's mechanism for concurrent branches creates them |
| W4: parallel sub-workflows workflow | One execution on a parent pod starts 8 sub-workflows on the branch pool, each running 3 steps in sequence, and joins their results | 24 steps; 8 child executions |

**Pods:** W3a and W3b on all 18 app pods; W4 on 6 parent pods and 12 branch pods.

**Metrics:**
- latency at the low and high points, and max throughput;
- **W4 − W3b,** the key derived metric. Both run the same 24 steps, so the difference is what it costs to send them to another process;
- for W4, the spread of branch work across the branch pods.

**Correctness:** every response contains all 8 branch results, and step executions match, as in W1a.

## 7. A1: actor writes with hot actor subset

1M durable actors, written with exactly-once increments; a small hot subset of actors gets a fifth of the traffic.

**Contract:**
- 1M actors, `e-0` to `e-999999`, each holding 10 int64 counters, preloaded with every counter at 0. The preload isn't timed.
- A request is (actor, index 0–9, delta 1–9), with index and delta drawn uniformly. It returns the new value.
- Each increment applies exactly once per request ID, and updates to one actor are serialized.

**Start after the preload:** the run starts once the system has processed the preload, not just accepted it, and has finished the work the preload left behind:
1. The system reports the preload processed. The system's file says how the harness knows.
2. The server tier is quiet (§3.2). This covers work that queue checks can't see, such as compaction after a million writes.

**Key distribution:** 80% of requests are uniform over all 1M keys, and 20% go to a fixed hot set of 100 random keys.

| Total rate | Per hot key | Per uniform key |
|---|---|---|
| 10k/s | 20/s | ~0.008/s (one every 2 min) |
| 50k/s | 100/s | ~0.04/s |

**Metrics:**
- throughput and latency, split into hot and uniform keys;
- bytes on disk per actor;
- the system-specific metrics in its file.

**Correctness:** every counter equals its preloaded value plus the sum of acknowledged deltas.

## 8. S2: soak

**Question:** can a system hold a high load for 2 hours while its state grows, and do its latencies drift?

**Retention:** the standard one, as in every run: completed executions are kept 24 h (`SETUP.md` §5). No system deletes anything during the run, and request IDs stay deduplicated for the whole run. The system's file lists its settings.

**Load:** W4 at 70% of max for 2 h, after a 60 s warmup. The run is measured in 8 windows of 15 min.

**Metrics, per window:**
- completed against offered requests, and failures;
- p50, p99 and p99.9;
- per server node: CPU, memory, disk use and disk write rate.

**Result:**
- The system **holds the load** if every window passes the max-search pass criteria (§3.3).
- **Drift:** p50 and p99 in window 8 against window 1.

## 9. S3: overload

**Question:** does a system keep accepting work during a short overload, and how soon does it work off the backlog afterwards?

**Submission:** asynchronous (§3.5), so the client doesn't hold a connection or a waiting call per request. Completions and outcomes are measured, not response latency.

**Load:** timed W1b (§3.5), at percentages of the W1b max (§3.4).

| Phase | Load | Length |
|---|---|---|
| Warmup | 30% of max | 60 s, not measured |
| Baseline | 30% of max | 5 min |
| Overload | 150% of max | 10 min |
| Recovery | 30% of max | 15 min |

After the recovery phase, the harness keeps collecting results without load for up to 1 h, so a t_clear beyond the recovery phase is still measured.

**Metrics** (§3.5), from the end of the overload:
- the outcomes (a)–(c), per phase and over the run;
- the per-second series: offered, accepted, not accepted, completed, backlog; and failed submission attempts by cause;
- **t_accept:** when the system accepts every submission again;
- **t_keepup:** when completions keep up with accepted submissions;
- **t_clear:** the time to work off the overload's backlog;
- **t_drain:** when the backlog is back to its baseline level.

## 10. S4: scale-out under load

**Question:** can an overloaded cluster recover by using nodes that join it?

**Systems:** every system that can add server nodes to a running cluster. A system that can't doesn't run S4, and its file says why.

**Submission:** asynchronous (§3.5).

**Layout:**
- The 3-node server tier, plus 3 standby server nodes of the same instance type, one per AZ. They run, but hold no pods of the system until they join.
- The app tier (`SETUP.md` §4), plus 3 standby app nodes of the same instance type, one per AZ, which hold no pods until the join.
- After the join, every AZ has 2 server nodes, so no zone is left behind, and the app tier has twice its pods: 36 instead of 18.

**Load:** timed W1b (§3.5), at percentages of the W1b max (§3.4).

| Phase | Load | Length |
|---|---|---|
| Warmup | 50% of max | 60 s, not measured |
| Baseline | 50% of max | 2 min |
| Overload, before the join | 130% of max | 2 min |
| Overload, after the join | 130% of max | 10 min |

**Join:**
- Each system follows its documented procedure for adding nodes to a running cluster, on all 3 nodes at once at the join time. The new nodes get the same configuration and the same per-node resources as the existing ones.
- Steps that the docs offer as optional are left out.
- **App tier:** at the same time the app tier doubles with pods of the same size on the standby app nodes, so app CPU doesn't cap the scale-out: W1b's layout has one pool, which grows from 18 to 36 pods, 6 per standby node.
- **Replication after the join:** every acknowledged write must still reach 2 AZs (`SETUP.md` §5). The system's file says how this is checked after the run.

**Metrics** (§3.5), from the join:
- the outcomes (a)–(c), and the per-second series: offered, accepted, not accepted, completed, backlog;
- **t_keepup, t_drain, t_clear** and **t_accept.**

How the work spreads over the new nodes is system-internal and isn't collected (§3.4).

**Result:** the cluster **recovered** if t_keepup and t_drain both fall within the 10 min after the join. Otherwise it is reported as "not recovered within 10 min".

## 11. F1: app pod failures

**Question:** what do crashing app processes cost in throughput and completion time while Kubernetes restarts them?

**Workload:** timed W4 at 50% of max (§3.5). It uses both app pools, so kills hit parents that wait for children as well as children in flight.

**The fault:**
- The container gets SIGKILL, with no graceful shutdown, so both Node.js processes of the pod die at once.
- Kubernetes restarts the container in the same pod, as its restart policy says. The pod keeps its name.
- A pod is killed at most once per run, so the kubelet's restart back-off doesn't grow.

**Variants,** each a separate run from a reset system:

| | F1a: rolling kills | F1b: one app node at once |
|---|---|---|
| Warmup | 60 s | 60 s |
| Baseline | 5 min | 5 min |
| Faults | Every 30 s for 9 min, one container. Each of the 18 pods once, in a random order from a fixed seed | At t0, every app container on one app node (6 pods, both pools) |
| After the faults | 3 min | 5 min |

**Metrics:**
- the outcomes (a)–(c) and the per-second series (§3.5);
- t_accept, t_keepup, t_clear and t_drain from the fault: in F1a from each kill, in F1b from the burst;
- **t_avail:** from a fault until the start of the first 30 s with no failed attempt and completions at 99% or more of the offered rate;
- **t_recover:** from a fault until the start of the first 30 s in which the per-second p99 completion time is at most twice the baseline p99;
- over F1a's kill phase: goodput, and p50, p99 and p99.9 completion time against the baseline;
- time until a killed pod is Ready again, and until it receives work again;
- re-executed steps per kill, from the per-pod step counters.

**Correctness:** every accepted request took effect exactly once, and every collected result holds all 8 branch results.

## 12. F2: server node outage (one AZ)

**Question:** how long does failover take when one AZ's server tier fails, and what happens to completions right around the failure? Does the system get back to normal, once the node returns (F2a) or without it (F2b)?

**Workload:** timed W4 at 50% of max (§3.5).

**Variants,** each a separate run from a reset system:

| Phase | F2a: the node returns | F2b: the node never returns |
|---|---|---|
| Warmup | 60 s | 60 s |
| Baseline | 5 min | 5 min |
| Outage, from t0 | 3 min | 20 min of load, to the end of the run. The node stays down until the last request's 30 min (§3.5) have passed |
| Return (t_back = t0 + 3 min), observed | 10 min | none |

F2b's 20 minutes cover the longest stall the systems' connection timeouts can cause (DBOS's apps, about 15.5 min: `dbos/WORKLOAD_DBOS.md` §9). After an F2b run, the harness brings the node back before the next reset; that part isn't measured.

**The fault, an AZ outage of the server tier only:**
- **Which nodes:** every server node of the system in one AZ, the F2 zone: the same AZ for every system and run (`F2_ZONE_ID`, `setup/README.md`). For a system whose writes all go to one node, such as a database primary, the AZ of that node at t0. The system's file names the nodes.
- At t0, on each of them:
  - all network traffic to and from the node stops, so peers see silence, not closed connections;
  - its kubelet stops, so Kubernetes marks the node NotReady after its usual grace period, as in a real outage;
  - every process of the system on the node is killed.
- The app, load generator and infra nodes in that AZ keep running.
- **F2a:** at t_back, the network and the kubelet come back. The kubelet restarts the processes on the same node with their data intact, as after a reboot; the instance store survives a reboot. The outage ends before Kubernetes would evict the node's pods (5 min after the node is marked unreachable).
- **F2b:** nobody intervenes during the run. About 5 min after the node is marked unreachable, Kubernetes evicts its pods as usual. The run manifest records which of them were replaced elsewhere and which stayed pending.

**The load generator:**
- **Submission** as in every asynchronous test (§3.5). In F2 this matters most: a submission on a connection to the lost node gets no answer, and the cut sends it again on another connection. The system finds the request it may already have accepted. Cuts are counted on their own (re-attaches), not as failed attempts.
- **Connections:** a client that keeps long-lived connections to the server tier pings them in F2: after 10 s without traffic, and closes a connection whose ping gets no answer within 2 s. So a connection to the lost node is closed within 12 s, and its submissions fail and are retried on another connection. A cut resets one stream; the connection stays. The client defaults apply in every other run. The system's file gives the details, or says why no pings are needed.
- **Output:** every F2 run also writes one row per request (`--request-log`: its scheduled time, submission latency, attempts, re-attaches, result and sequence number, and the workflow's start and end and the collection's status), the failed attempts by cause and the re-attaches per second (`attempts.csv`), and the outcomes (§3.5).

**Metrics:**
- as F1: the outcomes, the per-second series, t_accept, t_keepup, t_clear, t_drain, t_avail and t_recover, from t0 and, in F2a, from t_back. Re-attaches are reported per second, apart from failed attempts;
- **around each event:** per-second p50, p99 and max completion time from 30 s before to 120 s after it, and the p99 and max of the requests scheduled from 10 s before to 60 s after it;
- **F2b, over the last 5 min of the outage:** throughput and p50/p99 against the baseline, that is, whether the system is back to normal on two AZs, and how many requests are still not completed at the end of the run;
- **correctness,** as in F1.

How the system handles the loss and the return internally (new partition leaders, shards taken over, a new database primary, a returning node catching up) is system-internal and isn't collected (§3.4). The client-side series show its effect.
