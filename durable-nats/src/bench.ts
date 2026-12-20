// Shared benchmark helpers. This file is identical in restate/, temporal/ and dbos/.
// Definitions: WORKLOAD.md §2.2 (steps, correctness metric) and §3.5 (timed W4).
import cluster from "node:cluster";
import * as fs from "node:fs";
import * as http from "node:http";
import * as os from "node:os";
import * as path from "node:path";
import { AggregatorRegistry, Counter, Registry, collectDefaultMetrics } from "prom-client";

/** Pod identity: the Kubernetes pod name, else the host name. */
export const POD = process.env.POD_NAME ?? os.hostname();

const registry = new Registry();
registry.setDefaultLabels({ pod: POD });

// Node.js process metrics (CPU, heap, GC, event-loop lag and utilization), to see whether an event loop saturates.
collectDefaultMetrics({ register: registry });

const stepExecutions = new Counter({
  name: "bench_step_executions_total",
  help: "Step executions in this process; re-executions after failures show up as extra counts",
  registers: [registry],
});

// Step counter that survives SIGKILL (F1, WORKLOAD.md §11). A killed container restarts with fresh
// processes, and its Prometheus counter starts again at 0. With STEP_COUNTER_DIR set (unset: off), each
// process that runs steps writes its cumulative count to its own file, <dir>/<hostname>-<pid>-<start ms>,
// at offset 0 on every step, as 20 decimal digits. The write lands in the page cache, which outlives the
// process, so a killed process loses no count; the start time keeps a restarted container's files apart
// even when PIDs repeat. The harness sums every file in the pod.
const stepCounterDir = process.env.STEP_COUNTER_DIR;
let stepCounterFd: number | undefined;
let stepCount = 0;

function countStepDurably(): void {
  if (stepCounterFd === undefined) {
    fs.mkdirSync(stepCounterDir!, { recursive: true });
    stepCounterFd = fs.openSync(path.join(stepCounterDir!, `${os.hostname()}-${process.pid}-${Date.now()}`), "w");
  }
  stepCount++;
  fs.writeSync(stepCounterFd, String(stepCount).padStart(20, "0"), 0);
}

/** A step: an in-process function that returns 128 bytes and does no I/O. */
export function step(i: number): string {
  stepExecutions.inc();
  if (stepCounterDir) countStepDurably();
  const head = `step-${i}:`;
  return head + "x".repeat(128 - head.length);
}

// Cluster mode (forkWorkers): the worker processes hand their metrics to the primary, which serves
// the pod's /metrics with every counter summed over the workers.
// (Constructing the AggregatorRegistry installs prom-client's IPC listeners, in the primary and the workers.)
if (cluster.isWorker) AggregatorRegistry.setRegistries([registry]);
const aggregator = new AggregatorRegistry();
const clusterMode = () => cluster.isPrimary && Object.keys(cluster.workers ?? {}).length > 0;

/**
 * Cluster mode: with NODE_PROCESSES > 1 (default 1), the primary forks that many worker processes,
 * each with its own event loop, sharing the service port. Returns true in a process that serves
 * requests: a worker, or the only process. If a worker exits, the primary exits too, so the pod restarts.
 */
export function forkWorkers(n: number = Number(process.env.NODE_PROCESSES ?? 1)): boolean {
  if (n <= 1 || !cluster.isPrimary) return true;
  let stopping = false;
  for (let i = 0; i < n; i++) cluster.fork();
  cluster.on("exit", (w, code, signal) => {
    if (stopping) {
      if (Object.keys(cluster.workers ?? {}).length === 0) process.exit(0);
      return;
    }
    console.error(`worker ${w.process.pid} exited (${signal ?? code}); exiting`);
    process.exit(1);
  });
  for (const sig of ["SIGTERM", "SIGINT"] as const) {
    process.on(sig, () => {
      stopping = true;
      for (const w of Object.values(cluster.workers ?? {})) w?.process.kill(sig);
    });
  }
  return false;
}

/**
 * Serves Prometheus metrics on METRICS_PORT (default 9464) at /metrics. The server is unref'd: it never
 * keeps the process alive, so a worker that shuts down on SIGTERM exits. In cluster mode only the
 * primary serves, with the workers' metrics summed.
 */
export function serveMetrics(port: number = Number(process.env.METRICS_PORT ?? 9464)): void {
  if (cluster.isWorker) return;
  http
    .createServer((req, res) => {
      if (req.url !== "/metrics") {
        res.writeHead(404).end();
        return;
      }
      const reg = clusterMode() ? aggregator : registry;
      (reg === aggregator ? aggregator.clusterMetrics() : registry.metrics()).then(
        (body) => res.writeHead(200, { "content-type": reg.contentType }).end(body),
        (err) => res.writeHead(500).end(String(err)),
      );
    })
    .listen(port)
    .unref();
}

// Timed W4 (S3, S4, F1, F2: WORKLOAD.md §3.5). The asynchronous tests run a separate variant of W4 that returns
// {start, end, result}; W4 itself is unchanged. Each branch's first step records when it began (the app's clock)
// and returns that time with its value, so the time is durable in a step every system writes anyway: no extra
// durable operation in any system, and a replayed or recovered branch keeps it. The parent returns the earliest of
// its 8 branches' start times, the time it had all 8 results (end), and the 8 results, as W4 does. The load
// generator measures completion from the request's scheduled time to `end`, so when it collects a result doesn't
// matter.
export interface Timed<T> {
  start: number;
  end: number;
  result: T;
}

/** A timed branch's result: its value and when its first step began. */
export interface Started<T> {
  start: number;
  value: T;
}

/** The first step of a timed branch: step(i), with the time it began (Unix ms). */
export function startedStep(i: number): Started<string> {
  const start = Date.now();
  return { start, value: step(i) };
}
