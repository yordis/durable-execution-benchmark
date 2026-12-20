# Load generator

A Go program that drives the workloads of `../WORKLOAD.md` against Restate, Temporal, DBOS or durable-nats. It runs in the cluster, usually as 3 instances, one per load-generator node.

```sh
loadgen run     --system S --workload W [flags]    # run a workload and write results
loadgen preload --system S [--part k/n]            # A1: create the entities (not timed)
loadgen verify  --system S --acks a.csv,b.csv      # A1: check the counters after a run
loadgen report  --out DIR i0 i1 i2                 # merge the results of all instances of one run
loadgen <command> -h                               # all flags
```

Here `S` is `restate`, `temporal`, `dbos` or `durable-nats`, and `W` is `w1a`, `w1b`, `w2a`, `w2b`, `w3a`, `w3b`, `w4` or `a1`.

## How it sends load

**Open loop:**
- Arrivals follow a Poisson process at the configured rate (`--arrivals uniform` is also available), whatever the latency.
- Latency is measured from the scheduled send time, so a slow system can't hide its backlog (no coordinated omission).
- More than `--max-inflight` requests in flight are dropped and reported as `dropped`.
- Over HTTP (Restate, DBOS, durable-nats), every request in flight holds one connection, and one destination address allows one connection per local port: about 28,000 with Linux's default `net.ipv4.ip_local_port_range` (32768–60999), about 64,000 with `1024 65535`. Attempts beyond that fail with cause `client_ports`, a limit of the load generator, not of the system. Temporal multiplexes its requests over `--temporal-connections` gRPC connections and has no such limit.
- Memory: about 30 KiB per request in flight on every target (measured with stub servers), so 200,000 in flight take about 6 GiB.

**IDs and retries:**
- Every request has one ID, `<run-id>-<instance>-<n>`. It is the Restate idempotency key, the Temporal workflow or update ID, the DBOS workflow ID, or the durable-nats workflow ID.
- A failed attempt is retried with the same ID, with backoff, until `--request-deadline` (5 min) after the scheduled time. That covers connection errors, timeouts, HTTP 5xx and 429, and Temporal's Unavailable and ResourceExhausted.
- Each system deduplicates on the ID, so a retry never runs the work twice.
- Failures and failed attempts are counted by cause, for example `resource_exhausted:concurrent_limit` or `http_503`.
- Failed attempts back off from 50 ms, doubling up to `--max-backoff` (1 s), with jitter.

**Connections:**
- Restate: HTTP/2 without TLS (h2c, prior knowledge; the protocol the Restate operator declares for the ingress port), over a pool of `--restate-connections` (32) clients used round-robin. Each client keeps its own connection and opens another only at the server's concurrent-stream limit. Each connection opens through `--restate-ingress` (the Kubernetes Service), which picks a pod per connection, so the pool spreads over the pods. A connection that sends no frame for `--restate-keepalive` (30 s) is pinged, and closed if the ping isn't answered within `--restate-keepalive-timeout` (15 s), the defaults of gRPC and so of Temporal's client; its requests then fail and are retried on another connection.
- Temporal: the Go SDK's gRPC (HTTP/2) connections, `--temporal-connections` (4) clients round-robin.
- DBOS: HTTP/1.1 keep-alive to the app pods.
- durable-nats: as DBOS, to its app pods.

**Submission rule of asynchronous runs** (S3, S4, F1, F2; `../WORKLOAD.md` §3.5): the orchestrator passes `--request-deadline 60s --reattach-after 10s --reattach-max 30s` for every system. `--reattach-after` cuts an attempt still unanswered after that long and sends it again at once with the same ID (this replaces `--attempt-timeout`); each further cut waits twice as long, up to `--reattach-max`, with ±10% jitter: 10, 20, then 30 s. The system attaches the new attempt to the request already there:
- Restate: a repeated send finds the invocation (`PreviouslyAccepted`), and a repeated idempotent call waits for it;
- Temporal: a repeated start finds the running workflow, and a repeated update returns that update's outcome;
- DBOS: a repeated start finds the workflow with that ID.
- durable-nats: as DBOS.

On HTTP/2 a cut resets one stream; the connection stays. Cuts are counted on their own (`reattaches`), not as failed attempts or retries. A request not accepted by `--request-deadline` after its scheduled time has failed.

**F2's pings** (`../WORKLOAD.md` §12), for Restate and Temporal: a connection to a silent node closes within about 12 s and its attempts go elsewhere. Temporal `--temporal-keepalive 10s --temporal-keepalive-timeout 2s` (SDK defaults 30 s and 15 s; 10 s is the shortest interval gRPC and the frontend allow), Restate `--restate-keepalive 10s --restate-keepalive-timeout 2s`.

**Send lag:** how late each request's first attempt started after its scheduled time. The scheduler sends open loop, so it stays near zero (about 1 ms) unless the load generator is short of CPU; then the latencies it reports include its own delay. It is recorded per phase (`send_lag` in `summary.json` and in `report`'s output) and per second (`send_lag_max_ms` in `intervals.csv`). The orchestrator flags a run whose p99 send lag exceeds 100 ms, or whose load generator pods used more than 80% of their node's CPU, counting only the time before the system fell behind (`../WORKLOAD.md` §3.1).

F2 runs also pass `--request-log`.

**Asynchronous submission** (`--async`, W1b or W4; the tests S3, S4, F1 and F2, `../WORKLOAD.md` §3.5): each request is submitted at its scheduled time as the workload's **timed variant**, a separate workflow in each app that returns its start and end times with its result, without waiting for the result: timed W1b (the default of those tests) or timed W4 (the backup). W1b and W4 themselves are unchanged. The submission succeeds once the system has accepted it durably; its latency is the submission's.
- Restate: handler `seqTimed` (W1b, with the number of steps) or `fanoutRemoteTimed` (W4) through the ingress's send path, with the idempotency key: `/W/<handler>/send`, or scoped (`--restate-scope request`) `/restate/scope/<scope>/send/W/<handler>`. The ingress answers 202 (`Accepted`, or `PreviouslyAccepted` for a repeat).
- Temporal: `ExecuteWorkflow` of `seqTimed` or `fanoutRemoteTimed` with the same ID and policies as a synchronous request, without waiting for the result; a repeated start finds the existing run.
- DBOS: the app's `POST /w/seqTimed/<n>/start` or `POST /w/fanoutRemoteTimed/start`, which answers 202 once the workflow is started.
- durable-nats: the same routes as DBOS.
- Retries and the error classes are as for synchronous requests. `summary.json` records `"Async": true` in its config.

**Collecting the results** (`--async`, `--collectors` 16): the timed workflows return `{start, end, result}` (Unix ms): `start` is when the first step began (W4: the earliest of its branches' first steps), recorded in that step, so no system makes an extra durable write for it; `end` is when the workflow had its last result; `result` is the plain workload's. A fixed pool of collectors fetches the result of every submitted request, accepted or not (a submission that timed out may still have reached the system), oldest first:
- Restate: `GET /restate/attach/<invocation ID>`, the ID from the send's answer, or for a send without an answer `POST /restate/attach` with the idempotency key and scope; looking once without waiting reads `/restate/output` instead (470 while running);
- Temporal: the SDK's wait for the workflow result (a long poll on its history); looking once, `DescribeWorkflowExecution` first;
- DBOS: `GET /w/result/<id>?timeoutMs=…` on the app, which reads the workflow's status and waits with `DBOS.getResult`: 200 with the result, 204 not finished, 404 unknown, 422 failed.
- durable-nats: the same route and statuses as DBOS.

A collector stays with one request, in calls of up to `--collect-wait` (30 s), until it has the result or `--window` (30 min) has passed since the request's scheduled time; then it looks once more without waiting, so a request that finished is recorded with its times however late its collector got to it. A call answered at once without a result (not known yet, or an error) is repeated after a backoff of 100 ms that doubles up to 5 s. Collectors take the oldest request first, so collection trails the scheduled times by at most the window. A failed workflow is a result (`workflow_error`): Restate's error marked `x-restate-error-source: invocation`, Temporal's workflow status, DBOS's 422. Completion time is the result's `end` minus the scheduled time, so collecting late doesn't change it, and the pool's size bounds the load collection adds. The load generator checks each result (W1b: 128 bytes; W4: 8 of them) and exits once every request is collected. The request log is always written then, with the workflow's start and end and the collection's status per request; `summary.json` has per phase `collection`: the statuses of accepted requests (`by_status`) and of those not accepted (`not_accepted_by_status`; `ok`: run anyway), failed collection calls by cause, and the histograms of completion time (end − scheduled), start delay (start − scheduled) and execution (end − start), of accepted requests.

**Phases:**
- A warmup (`--warmup`), then one measured phase per rate in `--rate` (for example `--rate 500,1000,2000`), each lasting `--duration`, or as long as its value in `--durations` (for example `--rate 300,1500,300 --durations 5m,3m,15m`).
- `--settle` adds an unmeasured phase at the new rate before every measured phase after the first, named `settle<n>` (the first step's settle is the warmup).
- Phases follow each other at fixed offsets from the start: each starts exactly where the previous one ended.
- At every phase boundary the load generator prints a line to stdout, which the orchestrator uses to time faults and joins from the first measured phase:
  `PHASE <index> <warmup|settle|measured> name=<name> rate=<requests/s> t=<RFC 3339 UTC>`, and at the end `PHASE <n> end t=<…>`.
- After the last phase, requests still in flight get up to `--drain` to finish.

**Per instance:**
- Rates are per instance; with 3 instances, pass a third of the total.
- Keep `--seed` the same on all instances, because the A1 hot set derives from it.

| System | W1–W4 and A1 |
|---|---|
| Restate | HTTP/2 to the ingress (`--restate-ingress`, see Connections): `W/seq`, `W/seqRemote` (W2a, W2b), `W/fanout`, `W/fanoutRemote`, `W/fanoutCo`, `Counter/{e}/add`. With `--restate-scope request`, W1–W4 call `restate/scope/{scope}/call/W/…` instead, where the scope is the first 32 hex digits of the SHA-256 of the request ID |
| Temporal | Go SDK to the frontend (`--temporal-address`, `--temporal-connections` clients round-robin; `dns:///<headless service>:7233` spreads over all frontends). W1–W4: start the workflow and wait for its result; A1: Update-with-Start |
| DBOS | HTTP/1.1 to the app (`--dbos-url`): `/w/seq/:n`, `/w/seqRemote/:n` (W2a, W2b), `/w/fanout`, `/w/fanoutRemote`, `/w/fanoutLocal`, `/counter/{e}/add` |
| durable-nats | HTTP/1.1 to the app (`--durable-nats-url`): the same routes as DBOS for W1–W4. A1 is not supported: `--workload a1`, `preload` and `verify` fail with a permanent error (`target_durable_nats.go`) |

**Temporal retries never start a second run:** the workflow ID uses conflict policy `USE_EXISTING` and reuse policy `REJECT_DUPLICATE`, so a retry gets the result of the existing run.

## Workloads

| | Parameters |
|---|---|
| W1a, W1b | 3 and 10 steps |
| W2a, W2b | 3 and 10 steps, each a durable call to the branch pods; on Temporal, an activity on the branch pods' task queue |
| W3a/b/c | none; the result must have 8 entries |
| A1 | Actors `e-0` … `e-<n-1>` (`--entities`, default 1M). `--hot-share` (0.2) of requests go to `--hot-keys` (100) actors chosen from `--seed`; the rest are uniform. Index 0–9 is uniform, delta 1–9. Latency is also reported per class (`hot`, `uniform`) |

**A1 correctness:**
1. `preload` creates every actor with all counters at 0: Restate `Counter/{e}/init`, Temporal entity workflows, DBOS rows. `--part k/n` splits the work over instances.
2. After the run, `verify --acks` reads the `a1-acks.csv` of every instance and the counters of every touched actor:
   - Restate: `Counter/{e}/get`;
   - Temporal: the `vals` query;
   - DBOS: SQL on table `entity`.
3. A counter must equal the sum of its acknowledged deltas. It may exceed that only by the deltas of failed requests, whose outcome is unknown. `verify.json` has the counts and exits non-zero on a mismatch.

## Output (in `--out`)

| File | Contents |
|---|---|
| `summary.json` | Per phase: its kind (`warmup`, `settle` or `measured`) and planned length (`planned_s`), offered rate, scheduled, ok, failed, dropped, retries, throughput, failures and attempt errors by cause, latency percentiles (overall and per class), send lag (`send_lag`). Each latency entry also carries its full histogram in `hdr` (µs; HdrHistogram V2 compressed, base64, the encoding `.hlog` files use). Also the full configuration |
| `intervals.csv` | Per second: ok, failed, dropped, p50, p99, max, by the second a request finished in; and the largest send lag of the second (`send_lag_max_ms`) |
| `attempts.csv` | Per second: failed attempts by cause, and `reattach` for re-attaches. Only causes with a count above zero are written |
| `requests.csv.gz` | With `--request-log`: one row per request. Columns: scheduled time (Unix ms), latency in ms (until success or the final failure), attempts, re-attaches, result (`ok`, the failure cause, or `dropped`), `seq`, the request's sequence number (its ID is `<run ID>-<instance>-<seq>`), and in asynchronous runs what the collectors found: `start_unix_ms` and `end_unix_ms` from the workflow's result and `collected` (`ok`, `bad_result`, `workflow_error`, `not_completed`; empty if not collected; requests whose submission failed are collected too). Per-second latency by scheduled second, the windows around a fault and the outcomes of asynchronous runs come from this file. Always written in asynchronous runs |
| `latency.hlog` | One HdrHistogram per second (µs), tagged with the phase current when the second ended. A standard HdrHistogram interval log |
| `a1-acks.csv` | A1: acknowledged and unknown deltas per counter, the input of `verify` |

Uploading the results is left to the orchestrator.

Latency is attributed to the phase in which a request was scheduled, and counts only successful requests.

## Merging the instances: `report`

`loadgen report --out DIR <dir> <dir> …` (or `--in a,b,c`) reads the output directories of all instances of one run and writes to `DIR`:

| File | Contents |
|---|---|
| `report.json` | Per phase: the summed counts (including `reattaches`), offered rate and throughput; failures by cause; the merged latency (count, mean, p50, p90, p99, p99.9, max, `hdr`), per class for A1; each instance's own p99 (`instance_p99_ms`); the send lag; and in asynchronous runs the merged `collection` (statuses, collection errors, completion time, start delay, execution) |
| `intervals.csv` | Per wall-clock second, over all instances: ok, failed, dropped, p50, p99, max, and the largest send lag of any instance. The phase column is the phase most instances were in |
| `attempts.csv` | Per wall-clock second and cause, over all instances: failed attempts, and `reattach` for re-attaches. Written if any instance has the file |
| `requests.csv.gz` | All instances' request logs, one after the other, with the instance name as the first column. Written if any instance has one |

The per-phase latencies are exact: `report` merges the full histograms from each `summary.json`. Summaries written before those histograms were added fall back to `latency.hlog`, and that phase is marked `"latency_source": "hlog-approximate"`. The log assigns each one-second interval to the phase its midpoint falls in, so requests in flight at a phase boundary count toward the phase in which they finished, and it has no per-class histograms.

`report` refuses directories from different runs (system, workload or run ID), with different phases, or with the same instance name twice.

## Outcomes of asynchronous runs: `outcomes`

`loadgen outcomes --out DIR <dir> <dir> …` classifies every request of an asynchronous run by what happened to it in the system (`../WORKLOAD.md` §3.5), from the instances' request logs: the submission's result and what the collectors found. Completion time runs from the scheduled send time to the end time in the workflow's result.

| Outcome | Rule |
|---|---|
| completed | accepted and collected with a complete result, at most `--window` (30 min) after the scheduled time; also counted per `--slow` threshold (`5m,10m`) it exceeds |
| failed: not accepted | `not_accepted`: the submission failed (by cause in `not_accepted_by_cause`; what the collectors then found in `not_accepted_collected`, where `ok` means the system ran it anyway) |
| failed: not completed | `completed_late` (after the window), `bad_result` (incomplete result), `workflow_error` (the system failed it), `accepted_not_completed` (no result within the window) |
| failed: client | `not_sent`: dropped at the load generator's in-flight limit, a client limit, listed apart |

Requests belong to the phase they were scheduled in. Output:

| File | Contents |
|---|---|
| `outcomes.json` | Per phase and over the measured phases (`measured`): scheduled, completed, failed by reason, `not_accepted` and `not_completed` (the two kinds of failure), completions slower than each threshold, the shares of the scheduled requests (`failed`, `not_accepted`, `not_completed`, `slower_than_300s`, `slower_than_600s`), and percentiles (p50, p90, p99, p99.9, max, ms) of completion time, start delay and execution time |
| `outcomes.csv` | Per scheduled second: scheduled, completed, failed, not accepted, not completed, slower than each threshold, and p50, p99 and max completion time |

## Build

```sh
go build -o loadgen .                                                    # Go 1.27
docker buildx build --platform linux/arm64 -t <registry>/loadgen:<tag> .   # static binary, distroless image
```
