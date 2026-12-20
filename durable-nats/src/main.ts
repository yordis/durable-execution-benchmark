// durable-nats implementation of the benchmark workloads (WORKLOAD.md). HTTP contract identical to dbos/src/main.ts.
import cluster from "node:cluster";
import { randomUUID } from "node:crypto";
import * as http from "node:http";
import * as os from "node:os";
import express, { type Request, type Response } from "express";
import { Client, Worker, defaultCodec, type Context } from "@durable-nats/sdk";
import { type Started, type Timed, forkWorkers, serveMetrics, startedStep, step } from "./bench.js";

const NATS_URL = process.env.NATS_URL ?? "nats://127.0.0.1:4222";
const HTTP_URL = process.env.DURABLE_NATS_HTTP_URL ?? "http://127.0.0.1:8080";
/** One worker group for every process. The SDK dispatches ctx.rpc to the group of the calling worker, so the parent/branch
 * split is a function version (V_*): branch pods serve them, parent pods do not. */
const GROUP = process.env.DURABLE_NATS_GROUP ?? "bench";
const ROLE = process.env.APP_ROLE ?? "parent";
/** Versions of the functions that only the branch pods register (W2, W4). Routes rpc to `workers.<group>.<version>`.
 * One version per function: functions sharing a versioned subject each get their own queue group there, so every
 * delivery would arrive once per function (duplicates, dropped by the worker). */
const V_STEP = "branch-step";
const V_BRANCH = "branch-w4";
const V_BRANCH_TIMED = "branch-w4t";
const RESULT_TIMEOUT_MS = Number(process.env.RESULT_TIMEOUT_MS ?? 300000);

/** Parent workflows are versioned too, one version per function, so each start goes to a single queue-group consumer
 * (an unversioned subject has no queue group: every worker process receives the delivery and all but one lose the
 * acquire race). */
const parentVersion = (fn: string) => `parent-${fn}`;

const range = (n: number) => Array.from({ length: n }, (_, i) => i);
const branchCtx = (ctx: Context, version: string) => ctx.with({ version });

/**
 * The SDK has no in-generator join: futures from ctx.beginStep are flushed (awaited) by the engine when the generator
 * returns, and the returned value is encoded after that. So the generator returns an object that the futures' reactions
 * fill in, which run before the flush completes. A failed child fails the workflow through the flush.
 */
function collect<T>(futures: { promise: Promise<T> }[], done?: (values: T[]) => void): T[] {
  const out = new Array<T>(futures.length);
  let remaining = futures.length;
  futures.forEach((f, i) =>
    f.promise.then(
      (v) => {
        out[i] = v;
        if (--remaining === 0) done?.(out);
      },
      () => {},
    ),
  );
  return out;
}

// Steps: in-process, no I/O.
async function stepFn(_ctx: Context, i: unknown) {
  return step(i as number);
}
async function stepTimedFn(_ctx: Context, i: unknown) {
  return startedStep(i as number);
}

// ---- parent workflows (group "bench", legacy registration) ----

/** W1a, W1b: n sequential steps. */
function* seq(ctx: Context, n: unknown) {
  let r = "";
  for (const i of range(n as number)) r = yield* ctx.step<string>(stepFn, i);
  return r;
}

/** Timed W1b: {start, end, result}; start is durable in the first step. */
function* seqTimed(ctx: Context, n: unknown) {
  const first = yield* ctx.step<Started<string>>(stepTimedFn, 0);
  let r = first.value;
  for (const i of range(n as number).slice(1)) r = yield* ctx.step<string>(stepFn, i);
  return { start: first.start, end: Date.now(), result: r } satisfies Timed<string>;
}

/** W2a, W2b: n sequential steps, each a ctx.rpc to the branch pods. */
function* seqRemote(ctx: Context, n: unknown) {
  let r = "";
  for (const i of range(n as number)) r = yield* branchCtx(ctx, V_STEP).rpc<string>("remoteStep", i);
  return r;
}

/** W3a: 8 parallel steps, joined. */
function* fanout(ctx: Context) {
  const fs = [];
  for (const i of range(8)) fs.push(yield* ctx.beginStep<string>(stepFn, i));
  return collect(fs);
}

/** W3b and W4 (local): 3 sequential steps. */
function* branchLocal(ctx: Context, i: unknown) {
  yield* ctx.step<string>(stepFn, i);
  yield* ctx.step<string>(stepFn, i);
  return yield* ctx.step<string>(stepFn, i);
}

/** W3b: 8 parallel branches of 3 sequential steps in this execution. */
function* fanoutLocal(ctx: Context) {
  const fs = [];
  for (const i of range(8)) fs.push(yield* ctx.beginStep<string>(branchLocal, i));
  return collect(fs);
}

/** A local child that makes one rpc: ctx.rpc blocks, so a parallel fan-out of rpcs goes through beginStep children. */
function* callBranch(ctx: Context, i: unknown) {
  return yield* branchCtx(ctx, V_BRANCH).rpc<string>("branch", i);
}
function* callBranchTimed(ctx: Context, i: unknown) {
  return yield* branchCtx(ctx, V_BRANCH_TIMED).rpc<Started<string>>("branchTimed", i);
}

/** W4: 8 rpc sub-workflows of 3 steps on the branch pods, joined. */
function* fanoutRemote(ctx: Context) {
  const fs = [];
  for (const i of range(8)) fs.push(yield* ctx.beginStep<string>(callBranch, i));
  return collect(fs);
}

/** Timed W4: {start: earliest branch start, end: when all 8 results were in, result: the 8 results}. */
function* fanoutRemoteTimed(ctx: Context) {
  const fs = [];
  for (const i of range(8)) fs.push(yield* ctx.beginStep<Started<string>>(callBranchTimed, i));
  const res: Timed<string[]> = { start: 0, end: 0, result: [] };
  collect(fs, (rs) => {
    res.start = Math.min(...rs.map((r) => r.start));
    res.result = rs.map((r) => r.value);
    res.end = Date.now();
  });
  return res;
}

// ---- branch functions (served only by the branch pods, versions V_*) ----

/** W2 child: one step; its settled promise is the durable result. */
async function remoteStep(_ctx: Context, i: unknown) {
  return step(i as number);
}

/** W4 child: 3 sequential steps. */
function* branch(ctx: Context, i: unknown) {
  yield* ctx.step<string>(stepFn, i);
  yield* ctx.step<string>(stepFn, i);
  return yield* ctx.step<string>(stepFn, i);
}

/** Timed W4 child: the first step also returns when it began. */
function* branchTimed(ctx: Context, i: unknown) {
  const first = yield* ctx.step<Started<string>>(stepTimedFn, i);
  yield* ctx.step<string>(stepFn, i);
  const value = yield* ctx.step<string>(stepFn, i);
  return { start: first.start, value } satisfies Started<string>;
}

// ---- HTTP ----

const podId = () => `${process.env.POD_NAME ?? os.hostname()}${cluster.isWorker ? `-${cluster.worker?.id}` : ""}`;

function buildApp(client: Client): express.Express {
  const app = express();
  app.use(express.json());
  const workflowID = (req: Request) => req.header("idempotency-key") || randomUUID();
  const badN = (res: Response) => void res.status(400).json({ error: "n must be a positive integer" });

  /** Starts the workflow (idempotent on the ID: a repeat attaches to the first execution), waits for the result. */
  function respond(res: Response, id: string, fn: string, args: unknown[]): void {
    client.workflows
      .start(id, fn, args, { version: parentVersion(fn) })
      .then((h) => h.result({ timeoutMs: RESULT_TIMEOUT_MS }))
      .then(
        (result) => res.json(result),
        (err) => res.status(500).json({ error: String(err) }),
      );
  }
  /** Asynchronous start: 202 once the workflow's promise is durably created. */
  function respondStarted(res: Response, id: string, fn: string, args: unknown[]): void {
    client.workflows.start(id, fn, args, { version: parentVersion(fn) }).then(
      () => res.status(202).json({ workflowID: id }),
      (err) => res.status(500).json({ error: String(err) }),
    );
  }
  const nOf = (req: Request) => Number(req.params.n);
  const validN = (n: number) => Number.isInteger(n) && n >= 1;

  app.post("/w/seq/:n", (req, res) => (validN(nOf(req)) ? respond(res, workflowID(req), "seq", [nOf(req)]) : badN(res)));
  app.post("/w/seqRemote/:n", (req, res) =>
    validN(nOf(req)) ? respond(res, workflowID(req), "seqRemote", [nOf(req)]) : badN(res),
  );
  app.post("/w/fanout", (req, res) => respond(res, workflowID(req), "fanout", []));
  app.post("/w/fanoutRemote", (req, res) => respond(res, workflowID(req), "fanoutRemote", []));
  app.post("/w/fanoutLocal", (req, res) => respond(res, workflowID(req), "fanoutLocal", []));
  app.post("/w/seqTimed/:n/start", (req, res) =>
    validN(nOf(req)) ? respondStarted(res, workflowID(req), "seqTimed", [nOf(req)]) : badN(res),
  );
  app.post("/w/fanoutRemoteTimed/start", (req, res) => respondStarted(res, workflowID(req), "fanoutRemoteTimed", []));

  /**
   * Result of a started workflow: 200 with the result; 204 if it hasn't finished within timeoutMs (default 30 s, at most
   * 120 s; 0: no waiting); 404 if unknown; 422 if it failed (rejected, canceled, timed out); 503 on any other error.
   * Polls the promise every 250 ms while waiting.
   */
  app.get("/w/result/:id", async (req, res) => {
    const id = req.params.id;
    const t = Number(req.query.timeoutMs ?? 30000);
    const timeoutMs = Number.isFinite(t) ? Math.min(Math.max(t, 0), 120000) : 30000;
    const deadline = Date.now() + timeoutMs;
    try {
      for (;;) {
        const p = await client.workflows.get(id);
        if (p.state === "resolved") return void res.json(defaultCodec.decode(p.value));
        if (p.state !== "pending") return void res.status(422).json({ status: p.state, error: JSON.stringify(p.value) });
        if (Date.now() >= deadline) return void res.status(204).end();
        await new Promise((r) => setTimeout(r, Math.min(250, Math.max(deadline - Date.now(), 1))));
      }
    } catch (err) {
      const e = err as { status?: number; response?: { head?: { status?: number } } };
      const status = e?.status ?? e?.response?.head?.status;
      if (status === 404 || /not.?found/i.test(String((err as Error)?.message ?? err))) {
        return void res.status(404).json({ error: "unknown workflow" });
      }
      res.status(503).json({ error: String(err) });
    }
  });

  // A1: durable-nats has no keyed or actor state primitive usable for this workload (WORKLOAD_DURABLE_NATS.md §5).
  app.post("/counter/:entity/add", (_req, res) =>
    res.status(501).json({ error: "A1 is not implemented: durable-nats has no keyed state primitive" }),
  );
  return app;
}

async function main() {
  const worker = await Worker.connect({ url: NATS_URL, group: GROUP, pid: podId() });
  if (ROLE === "branch") {
    worker.register("remoteStep", remoteStep, { version: V_STEP });
    worker.register("branch", branch, { version: V_BRANCH });
    worker.register("branchTimed", branchTimed, { version: V_BRANCH_TIMED });
  } else {
    worker.register("seq", seq, { version: parentVersion("seq") });
    worker.register("seqTimed", seqTimed, { version: parentVersion("seqTimed") });
    worker.register("seqRemote", seqRemote, { version: parentVersion("seqRemote") });
    worker.register("fanout", fanout, { version: parentVersion("fanout") });
    worker.register("fanoutLocal", fanoutLocal, { version: parentVersion("fanoutLocal") });
    worker.register("fanoutRemote", fanoutRemote, { version: parentVersion("fanoutRemote") });
    worker.register("fanoutRemoteTimed", fanoutRemoteTimed, { version: parentVersion("fanoutRemoteTimed") });
  }
  await worker.start();

  const port = Number(process.env.PORT ?? 3000);
  if (ROLE === "branch") {
    http.createServer((_req, res) => res.writeHead(200).end("ok")).listen(port);
  } else {
    const client = await Client.connect({ natsUrl: NATS_URL, httpUrl: HTTP_URL, group: GROUP });
    buildApp(client).listen(port);
  }
  console.log(`role: ${ROLE} ${podId()} up on ${port}`);
}

if (forkWorkers()) {
  main().catch((err) => {
    console.error(err);
    process.exit(1);
  });
}
serveMetrics();
