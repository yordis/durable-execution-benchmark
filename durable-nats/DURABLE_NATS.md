# durable-nats

durable-nats 0.1.0 (crate `durable-nats`, `projects/durable-nats` of the `TrogonStack/trogonai` repository, repository commit `dbdaaef599`; the server also builds the `rsworkspace` tree of that repository, which holds its `trogon-nats` path dependency) on NATS 2.14 JetStream, 3 servers. The common setup and the parity rules are in `../SETUP.md`.

durable-nats has no release artifact, so the server image is built from source (`setup/server/Dockerfile`, `cargo build --release --locked`) at the pinned commit. The TypeScript SDK is `sdks/ts` (`@durable-nats/sdk` 0.1.0) at the same commit.

**Sources** (short codes in the tables):

| Code | File |
|---|---|
| SH | durable-nats `docs/self-hosting.md` |
| DS | durable-nats source at the pinned commit, `src/` (line-free: file names only) |
| NATS | NATS server docs for the 2.14 line, JetStream and clustering. Not re-fetched while writing this file: every NATS-side value is a NATS default or comes from SH, and the rows say which |

Anything marked "unchecked" below was not verified against a running cluster or the NATS docs, and has to be confirmed by "Verify after deploy".

## 1. Setup

**NATS cluster:**
- One NATS server pod per node, so 3 pods in 3 AZs (`setup/nats.yaml`), a StatefulSet on the server nodes. Memory request = limit 24 GiB.
- The 3 servers form one cluster, and JetStream runs on it with file storage on the profile's data volume (`../SETUP.md` §3).
- **`local` profile:** a local PersistentVolume on the node's NVMe. **`ebs` profile:** one gp3 PVC per server pod.

**Engine:**
- `connect-serve` runs as a Deployment of 3 pods, one per AZ, on the same server nodes (`setup/connect-serve.yaml`). Memory request = limit 3 GiB, so a server node holds 27 GiB of pods (`../SETUP.md` §4).
- Every pod handles every partition (no `--subscribe`). The engine does not rebalance partitions (SH, partition layout), so this is what lets a surviving pod take over the work of a lost one.
- Apps reach the engine through the `connect-serve` Service (Connect-RPC over HTTP) and NATS through the `nats` Service.

**Resources the engine would create, created by us** (`durable-nats.sh bootstrap`):
- The engine creates stream `WORKFLOW` and bucket `WORKFLOW_STATE` with one replica if they are missing, and uses existing ones as they are (SH, "Resources the engine bootstraps"; DS `stream.rs`). SH calls a single replica "a bootstrap default, not a high-availability policy". So the bootstrap script creates both with 3 replicas before the engine starts, with every other setting as in SH (§2.1).
- The request consumers `workflow-consumer-<i>` are created by the engine.

**Partitions:** 48, fixed for the whole benchmark (§2.1).

**App pods:**
- 18 pods of 2 vCPU and 4 GiB, 2 Node.js processes each (`../SETUP.md` §4). StatefulSets, so pods keep their names. W2a, W2b and W4 use 6 parent and 12 branch pods.
- Parent pods serve HTTP and start workflows. Branch pods are workers only.
- Env: `APP_ROLE`, `NODE_PROCESSES`, `NATS_URL`, `DURABLE_NATS_HTTP_URL`, `POD_NAME`, `STEP_COUNTER_DIR`.

**Retention:** the stream and the bucket keep everything (no age or size limit, SH), so nothing is deleted during a run, the S2 soak included (`../WORKLOAD.md` §8). Every run starts with a fresh stream and bucket (`durable-nats.sh reset`).

**Not supported:** A1 (durable actors, `../WORKLOAD.md` §2). durable-nats has no virtual objects or keyed actors, so the app answers 501 on `/counter/*` and the load generator refuses A1 for this system (`../loadgen/target_durable_nats.go`). S4 isn't run either: the engine does not rebalance partitions.

**Verify after deploy** (`durable-nats.sh verify`):
- 3 NATS pods and 3 engine pods, each set in 3 zones; NATS 2.14 or newer.
- The JetStream meta group has 3 servers and a leader, all current.
- Stream `WORKFLOW`: 3 replicas, file storage, limits retention, the partition transform over 48, `allow_msg_schedules` and `allow_direct` on, no age or size limit.
- Bucket `WORKFLOW_STATE`: 3 replicas, file storage, history 1, `discard: new`, `deny_delete`, direct reads.
- 48 request consumers: explicit ack, `max_ack_pending` 2, `max_deliver` -1, 3 replicas.
- The engine pods run `--partitions=48` and no `--subscribe`.
- Every app process logs its role at launch (`role: parent` or `role: branch`).

## 2. Configuration baseline (standard mode)

### 2.1 Changed from defaults

**Stream `WORKFLOW` and bucket `WORKFLOW_STATE`:**

| Setting | Default | Standard mode | Reason | Source |
|---|---|---|---|---|
| `num_replicas` (stream and bucket) | 1 | 3 | Parity (replication, `../SETUP.md` §5). A JetStream write is acknowledged after a quorum of the replicas, 2 of 3, which sit in 3 AZs | SH, "Resources the engine bootstraps"; NATS (JetStream R3 quorum, unchecked in the docs) |
| Everything else (subjects, transform, `max_age` 0, `max_bytes` -1, `discard`, `duplicate_window` 120 s, `allow_direct`, `allow_msg_schedules`, KV history 1, `deny_delete`) | as SH lists | unchanged | none: the bootstrap script writes the values SH lists, so the engine finds what it would have created | SH; DS `stream.rs` (`ensure_stream`, `ensure_kv`) |

**Engine (`connect-serve`):**

| Setting | Default | Standard mode | Reason | Source |
|---|---|---|---|---|
| `--partitions` | 16 | 48 | Sizing: 16 per server node, one per vCPU, as Restate's partition sizing. It is fixed at the first bootstrap and must not change afterwards, so it is frozen for every run and both profiles | SH, partition layout ("Set `--partitions` before the first bootstrap and keep it consistent") |
| `--subscribe` | all partitions | not set (all) | Choice: every pod handles every partition, so a lost pod's work continues on the others; the engine doesn't rebalance | SH, partition layout |
| `--nats-url` | `nats://127.0.0.1:4222` | the `nats` Service | Deployment | SH |
| `--http-addr` | `0.0.0.0:8080` | unchanged | none | SH |
| `--max-deliver`, `--retry-ttl`, `--task-execution-limit` | engine defaults | unchanged | none | SH |

**NATS server:**

| Setting | Default | Standard mode | Reason | Source |
|---|---|---|---|---|
| `jetstream.store_dir` | `/tmp/nats/jetstream` | `/data/jetstream`, the profile's data volume | Parity (storage: all durable state on the data disks, `../SETUP.md` §5) | NATS config |
| `cluster` | none | 3 servers, routes to all 3 | Required for R3 | NATS config |
| `max_payload`, `sync_interval`, other limits | defaults | unchanged | See §2.2 for `sync_interval` | NATS config |

**Resources:**

| Setting | Standard mode | Reason |
|---|---|---|
| NATS memory | 24 GiB request = limit | Sizing: 27 GiB budget per server node (`../SETUP.md` §4), 3 GiB of it for `connect-serve`. JetStream file storage relies on the page cache of the node; no `GOMEMLIMIT` is set |
| `connect-serve` memory | 3 GiB request = limit | Sizing: the rest of the 27 GiB budget |
| CPU | request = half of the node's allocatable CPU after the daemonsets, for each of the two pods; no limit | `../SETUP.md` §4 (pods have no CPU limits) |

### 2.2 Durability details

- **Replication:** every acknowledged JetStream write is stored by a quorum of 2 of its 3 replicas, which sit in 3 AZs. That matches the replication rule (a write exists in 2 AZs).
- **fsync:** the NATS server flushes JetStream file stores on a timer (`sync_interval`, default 2 minutes), not on every write, and acknowledges once the replicas have the message. We leave the default, which fits the durability rule (`../SETUP.md` §5.1): replication makes a write durable, and no per-write fsync is added. This is unchecked against the NATS docs; verify the default for the pinned NATS version before the first measured run, and set `sync_interval: always` only if the other systems are changed to match.
- **An acknowledged write is lost only if** all replicas holding it crash at OS level before the timer flushes them.
- **Engine writes:** the engine writes its own state to the bucket (R3) and uses stream message schedules for timers; both inherit the stream's replication.

### 2.3 Notes

- **Partition count:** the value is a benchmark decision. SH gives no sizing rule and the default is 16. Consumers have `max_ack_pending: 2`, so a partition processes at most 2 requests at once; 48 partitions bound the engine's in-flight requests to 96. Concurrency above that queues in the stream.
- **Observability:** the engine has no health or metrics endpoint. The harness watches pod CPU and memory, the NATS monitoring port (8222) and `durable-nats status --all --json` (`durable-nats.sh idle`). Per-run metrics from the apps are on port 9464.
- **Failover:** a lost NATS server is replaced by its pod rejoining as the same peer (the server name is the pod name). JetStream elects new leaders for the streams it led. A lost engine pod's partitions are served by the other 2 pods; unacknowledged requests are redelivered after `ack_wait` (30 s, the observed default, SH).
- **S4:** not run, since the engine doesn't discover or rebalance partition assignments (SH).
- **Maturity:** durable-nats is version 0.1.0 and has no published release; results are for the commit pinned above.
