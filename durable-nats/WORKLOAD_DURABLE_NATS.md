# Workload mapping: durable-nats

How each workload is expressed with the durable-nats TypeScript SDK. Code is in `src/main.ts`.

## Execution model

| Concept | durable-nats |
| --- | --- |
| Workflow | generator function registered with `worker.register(name, fn, {version})` |
| Local step | `yield* ctx.step(fn)` |
| Parallel local step | `ctx.beginStep(fn)` returns a future |
| Remote step | `ctx.rpc(name, ...args)` (blocking), dispatched to a worker subscribed to the target version |
| Request ID | root promise ID = `idempotency-key` header; children are `<id>.<seq>` |
| Start | `client.workflows.start(id, fn, args, {version})`, idempotent on ID |

## Routing: versions instead of groups

`ctx.rpc` always targets the calling worker's own group, so a separate "branch" group is not
reachable. All pods share one group; functions are routed by version. Parent functions use
`parent-<fn>`, branch functions use `branch-step`, `branch-w4`, `branch-w4t`. Parent pods
register only parent versions and branch pods only branch versions, so a remote call reaches
branch pods only. One version per function is required: functions sharing a versioned subject
each get their own queue group and every delivery is processed once per function. The
unversioned legacy subject has no queue group, so it is not used.

## W1a / W1b: sequential steps

`seq`: n x `ctx.step(stepFn)`.

## W2: sequential remote steps

`seqRemote`: n x `ctx.with({version: "branch-step"}).rpc("remoteStep", i)`.

## W3 / W4: fan-out

There is no in-generator join for futures (`ctx.awaitFuture` does not exist); the engine
flushes futures when the generator returns. The workflows start all futures with `beginStep`
and return an array that `future.promise.then` reactions fill before the result is encoded.
`ctx.rpc` is blocking, so W4 branches are local generator children that each perform one
`rpc("branch")`. W3a: 8 x `beginStep(stepFn)`. W3b: 8 children of 3 steps. W4: 8 children, each
one rpc to a 3-step branch function.

## A1: counter

Gap. No keyed or actor state primitive is used; the route returns 501.

## Async and result mapping

`*/start` starts the workflow and returns 202 with the ID; repeated starts with the same ID are
202. `GET /w/result/:id` polls `workflows.get` every 250 ms up to `timeoutMs` (default 30000,
max 120000, 0 means no wait). Resolved: 200 with the decoded value. Rejected, canceled or
timed out: 422. Still pending at the deadline: 204. Unknown ID (status 404): 404. Other errors: 503.
Timed variants return `{start, end, result}` with `start` taken in the first step.

## S2: retention

Settled promises and tasks stay in the origin state forever (about 600 bytes per two promises
and two tasks per the SDK resource-bounds doc; about 1.3 KB per W1a request measured). One
origin (the group) is a single state document capped by the broker payload limit (about 1 MiB).
Measured on a clean stack: 757 W1a (`seq/1`) requests succeed, then every request fails with
`PayloadTooLargeError: promise.create: resulting state of 1049893 bytes exceeds the 1048320 byte payload limit`.
The server also logs `timer reconciliation stalled: candidate count N exceeds 64`. This caps a
group at a few hundred to a few thousand workflows total, so the standard benchmark durations
cannot complete on one group. Open question for the SDK owner: a purge or retention API, or
per-workflow origins.

## S4: scaling

Partitions are fixed at bootstrap and there is no rebalancing, so S4 scales only the number of
server processes, not partitions.

## F2: fault notes

State lives in NATS JetStream (KV plus streams); the server and apps are stateless. Killing a
parent pod mid-workflow leaves the workflow to be re-acquired by another worker after the lease.

## Appendix: sketch

    function* seq(ctx, n) {
      const out = [];
      for (let i = 0; i < n; i++) out.push(yield* ctx.step(stepFn));
      return out.join("");
    }
    worker.register("seq", seq, { version: "parent-seq" });
    await client.workflows.start(id, "seq", [n], { version: "parent-seq" });
