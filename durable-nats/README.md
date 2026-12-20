# durable-nats benchmark app

HTTP app that implements the benchmark route contract (same as `dbos/`) on top of the
durable-nats TypeScript SDK (`@durable-nats/sdk`). `src/bench.ts` is a byte-identical copy of
`dbos/src/bench.ts`.

## Routes

| Route | Workload |
| --- | --- |
| `POST /w/seq/:n` | W1a / W1b: n sequential local steps |
| `POST /w/seqRemote/:n` | W2: n sequential remote steps (RPC to branch pods) |
| `POST /w/fanout` | W3a: 8 parallel local steps |
| `POST /w/fanoutLocal` | W3b: 8 parallel local children, 3 steps each |
| `POST /w/fanoutRemote` | W4: 8 parallel remote children, 3 steps each |
| `POST /w/seqTimed/:n/start`, `POST /w/fanoutRemoteTimed/start` | async start, 202, idempotent on ID |
| `GET /w/result/:id?timeoutMs=` | 200 result, 204 not ready, 404 unknown, 422 failed/canceled, 503 other |
| `POST /counter/:entity/add` | A1: 501 (documented gap, no keyed state primitive) |

The workflow ID is the `idempotency-key` header. A duplicate ID attaches to the first execution.

## Environment

| Variable | Default | Meaning |
| --- | --- | --- |
| `APP_ROLE` | `parent` | `parent` serves HTTP and starts workflows; `branch` only runs remote functions |
| `NODE_PROCESSES` | 1 | node:cluster workers |
| `NATS_URL` | `nats://127.0.0.1:4222` | broker |
| `DURABLE_NATS_HTTP_URL` | `http://127.0.0.1:8080` | durable-nats server HTTP API |
| `DURABLE_NATS_GROUP` | `bench` | worker group (the SDK cannot RPC across groups, so one group is used and branch routing uses function versions) |
| `RESULT_TIMEOUT_MS` | 300000 | sync wait for a workflow result |
| `PORT`, `METRICS_PORT` | 3000, 9464 | app and Prometheus ports |
| `POD_NAME` | hostname | worker id prefix |

## Build

The SDK is not on npm. The Dockerfile takes it as a named build context:

    docker buildx build --build-context sdk=<path to durable-nats>/sdks/ts -t bench-durable-nats-app .

For local development, build `sdks/ts` (`npm install && npx tsc && npm pack`) and place the
tarball at `vendor/sdk.tgz` (gitignored), then `npm install && npm run build`.

## Local smoke test

    DURABLE_NATS_SRC=<path to durable-nats checkout> ./local/smoke.sh

Builds the server and app images, starts NATS, server, parent and branch with compose, and hits
every route once (including duplicate ID and async start plus result). `KEEP=1` leaves the stack up.
