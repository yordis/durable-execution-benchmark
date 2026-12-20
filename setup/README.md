# Cluster and harness setup

Everything shared by the three systems: the AWS infrastructure (`../SETUP.md` §4), the cluster add-ons, image builds and the run orchestrator. System-specific setup lives in `../<system>/setup/`.

| Path | Contents |
|---|---|
| `tools.sh` | Installs pinned kubectl, helm, terraform and jq into `~/.local/bin`, checking published checksums |
| `bootstrap-state.sh` | Creates the S3 bucket for the Terraform state (once) |
| `terraform/` | VPC, EKS, node groups, managed add-ons, S3 buckets, ECR repositories, Pod Identity roles |
| `cluster.sh` | Kubeconfig, storage classes, harness namespace, Prometheus and Grafana |
| `k8s/` | Manifests and Helm values used by `cluster.sh` |
| `build-image.sh` | Builds a `linux/arm64` image natively on the cluster's Graviton infra nodes and pushes it to ECR |
| `build-harness.sh`, `harness/` | The harness image: load generator binary, kubectl, AWS CLI, the setup scripts |
| `orchestrator/` | The run orchestrator (a Kubernetes Job) and the load generator Job template |

## Infrastructure

`terraform/` takes every account-specific value as a variable: account ID, profile, zones, bucket names, tags and the IAM principals that get cluster access. Put them in a `.tfvars` file and the backend settings in a `.s3.tfbackend` file:

```sh
bash tools.sh
bash bootstrap-state.sh <state-bucket> us-east-1
cd terraform
terraform init -backend-config=<file>.s3.tfbackend
terraform apply -var-file=<file>.tfvars        # stacks = { restate = "local", dbos = "local", durable-nats = "local", temporal = "local", temporal-6n = "local" }; {} for infra only
cd .. && BENCH_TAGS='bench=durable-exec' bash cluster.sh
```

**Network:** one VPC in 3 zones, chosen by zone ID. Nodes and pods are in private subnets. A single NAT gateway serves image pulls, and S3 is reached through a gateway endpoint.

**Cluster:** EKS 1.37 with authentication through access entries. vpc-cni, kube-proxy, coredns, eks-pod-identity-agent, aws-ebs-csi-driver and metrics-server are managed add-ons at their default versions, recorded in the Terraform outputs. NetworkPolicy enforcement is off (the VPC CNI default), the same for every system. The Restate operator creates NetworkPolicies, but nothing enforces them.

**Node groups:** every pool has one node per zone. Server and infra pools have one managed node group per zone with one node each, so a server node and its local data are never replaced in another zone. The `apps-<stack>` and `loadgen-<stack>` pools have one node group across the three zones with three nodes, because EKS allows 30 managed node groups per cluster and four stacks would need 41; the Auto Scaling group spreads the nodes over the zones, and the orchestrator refuses to start a batch unless every pool of its stack has one Ready node per zone. They use AL2023 ARM64 AMIs, 50 GiB gp3 root volumes, and IMDSv2 with a hop limit of 1, so pods get AWS access only through Pod Identity. Every pool except `infra` carries the taint `bench/pool=<pool>:NoSchedule` and the labels `bench/pool=<pool>` and `bench/stack=<stack>`; server pools also `bench/storage=<profile>`.

**Stacks** (`../SETUP.md` §4): the variable `stacks` maps each stack to its storage profile. A stack is one system deployment with its own server, apps and loadgen pools, so stacks run at the same time without sharing nodes. Changing a stack's profile replaces its server nodes; uninstall the system first (`<system>.sh uninstall`; Restate's `reset` already removes its volumes), because a StatefulSet's storage class can't change and local volumes are tied to their node.

| Pool | Instance | Nodes | Runs |
|---|---|---|---|
| server: `restate` (stack `restate`), `postgres` (`dbos`), `durable-nats` (`durable-nats`), `temporal` (`temporal`), `temporal-cassandra` and `temporal-services` (`temporal-6n`) | c8gd.4xlarge (`local`) / c8g.4xlarge (`ebs`) | 3 per pool | the stack's system |
| `apps-<stack>` | c8g.4xlarge | 3 | the stack's service, worker and app pods |
| `loadgen-<stack>` | c8g.2xlarge | 3 | the stack's load generator pods |
| `infra` | m8g.2xlarge | 2 (zones 1, 2) | operators, Prometheus, Grafana, coredns, the orchestrators, image builds |

**Server nodes, both profiles:** the node user data (`terraform/server-sysctl.sh`) sets `vm.max_map_count` to 1048575 before kubelet starts (`../SETUP.md` §4). Cassandra's and OpenSearch's init containers check it.

**`local` storage profile:**
- The node user data (`terraform/nvme-mount.sh`) formats the instance-store NVMe as XFS and mounts it at `/mnt/nvme` with `noatime`, before kubelet starts.
- The StorageClass `local-nvme` (`k8s/local-path-provisioner.yaml`, the Rancher local-path provisioner) creates each volume as a directory under `/mnt/nvme/local-path`.
- The provisioner refuses a base directory that isn't on the NVMe.
- **Allocatable memory:** 27.89 GiB on c8g.4xlarge and c8gd.4xlarge, after EKS's default reserve. That is why the per-node budget is 27 GiB (`../SETUP.md` §4).

**gp3:** the default StorageClass `gp3` (XFS, `noatime`, encrypted, the gp3 baseline of 3,000 IOPS and 125 MiB/s) is used by Prometheus and, on `ebs`, by OpenSearch.

**`ebs` storage profile:** the StorageClass `gp3-data` (`k8s/storageclass-gp3-data.yaml`) adds 20,000 IOPS and 600 MiB/s (`../SETUP.md` §3) and tags each volume with its claim's namespace. The env file sets `STORAGE_CLASS=gp3-data` and `DATA_VOLUME_SIZE=1000Gi`, and for Temporal `OPENSEARCH_STORAGE_CLASS=gp3`. Volumes are deleted with their claims (`reclaimPolicy: Delete`).

## Images

All images are `linux/arm64` and are deployed by digest. `build-image.sh` builds them on the cluster's infra nodes through the buildx kubernetes driver, so a workstation needs no emulation:

```sh
bash build-image.sh <ecr>/bench/restate-app ../restate        # prints <repo>@sha256:...
bash build-image.sh <ecr>/bench/loadgen ../loadgen
bash build-harness.sh <ecr>/bench/orchestrator <loadgen image@digest>
```

The system servers (Restate, Temporal, Cassandra, OpenSearch) run from their public release images, pinned by digest in the env files. The PostgreSQL image for DBOS is built from `../dbos/setup/postgres/`, and the durable-nats server image from source (`../durable-nats/setup/server/`, build context `src`); the NATS and nats-box images are mirrored from their public images, pinned by digest.

## Runs

The orchestrator (`orchestrator/orchestrate.sh`) runs one batch inside the cluster as a Job. A batch is one stack and storage profile, over a set of workloads and load points (`../WORKLOAD.md` §3.2). It writes to `s3://<results-bucket>/<stack>/<profile>/<mode>/<batch>/`. Batches of different stacks run at the same time: each uses its stack's namespaces (`<stack>`, `<stack>-app`) and nodes, and its Jobs carry the stack in their names.

```sh
bash orchestrator/start.sh <env file>                     # all workloads, low / max / high
bash orchestrator/start.sh <env file> POINTS=smoke        # every workload once, 100/s for 30 s
bash orchestrator/start.sh <env file> WORKLOADS="w1a w1b"   # a subset
bash orchestrator/start.sh <env file> AFTER_JOB=<job>     # queued: starts when <job> has finished
bash orchestrator/start.sh <env file> WORKLOADS=w1a POINTS=max MAX_START=12819 MAX_BISECT=3   # 60 s ramp from 12,819/s, a 10 min confirmation, 3 held bisection steps
bash orchestrator/start.sh <env file> WORKLOADS=w1a POINTS=max RESTATE_SCOPE=request          # Restate: call W1–W4 in a per-request scope
bash orchestrator/start.sh <env file> WORKLOADS=w4 POINTS="s3 f1a f1b s2 f2a f2b" MAX_FROM=<matrix batch>   # load-shape and failover tests
kubectl -n bench logs -f job/<printed job name>
```

The env file sets `SYSTEM`, `PROFILE`, `RESULTS_BUCKET` and `HARNESS_IMAGE`, `STACK` when it differs from the system (`temporal-6n`), and the system's own variables (`../restate/setup/README.md`), including `STORAGE_CLASS` and `DATA_VOLUME_SIZE`.

**Max searches** start at `MAX_START` (default 500/s), one rate or one per workload (`"w1a=<rate> w1b=<rate> …"`), in the env file or on the command line. The first step should pass, so that the search ramps up (`../WORKLOAD.md` §3.3). A search first runs a reference step at 10/s (`REF_RATE`); a step passes if p99 ≤ max(1 s, 10 × the reference p50) (`P99_FLOOR_MS`, `LIMIT_FACTOR`). The ramp's steps measure 60 s; then the highest passing rate is held for `MAX_HOLD` (600 s, the definition's 10 min; lower it only to test the mechanics), stepping down ×1/1.5 in held steps if it fails, and `MAX_BISECT` held bisection steps follow. The max is the highest rate that passed a held step. After the bisection, the extension steps up ×1.25 (`EXT_FACTOR`) from the highest rate measured until a step's p99 exceeds 10 s (`P99_CEILING_MS`) or it loses more than 1% of its requests. `max.json` lists every step with its length (`measured_s`) and merged latency (`merged/report.json` per step), the reference step, the search's limit, the held steps that passed and failed (`hold_s`, `held_passed_rates`, `held_failed_rates`) and the max under fixed p99 limits of 1, 2, 5 and 10 s, from the held steps. Low, high, `fixed` and `atmax` points are judged with the workload's search limit from `max.json` (of this batch or `MAX_FROM`'s); a low point that ran before its search is judged again after it. `bash orchestrator/max_search_test.sh` tests the search without a cluster.

**Load-shape and failover tests** (`../WORKLOAD.md` §8–§12; points `s2 s3 f1a f1b f2a f2b`) run one workload each from a reset system, at shares of the max that batch `MAX_FROM` found for the same stack and profile, in one load generator Job with several measured phases (`--rate` and `--durations` lists). Every run writes the per-request log; `evaluation.json` lists every measured phase with the max-search pass criteria under that max search's p99 limit.
- **S2** runs at the standard retention, like every other run: nothing is deleted during the run.
- **F1 and F2** deploy the fault agent (`fault/`) on the stack's nodes for the run and time the faults from the first measured phase's start, which the load generators print. F1 runs the app pods with crash-proof step counters (`STEP_COUNTER_DIR`), so `step_executions − step_executions_expected` is the number of re-executed steps; `app-pods.json` has the restarts. F2 hands the cut to the node(s) ahead of time (`node-outage.sh cut` with `AT`), so it doesn't depend on reaching them. F2's server node(s) and F1b's app node are in the zone `F2_ZONE_ID` (a zone ID of your cluster; the same for every system and run; default `use1-az1`). `faults.json` has the targets and times, `outage-<node>.log` the node's own log, and `server-pods-after-run.json` what Kubernetes did with the server pods. Restate's leaders aren't pinned in F2; Restate and Temporal also ping their connections after 10 s, with a 2 s timeout (`--restate-keepalive`, `--temporal-keepalive`). F2a's outage lasts 3 min.
- **S3, S4, F1 and F2** submit asynchronously (`loadgen --async`: Restate's send path, Temporal's start without waiting, DBOS's start endpoint; `../WORKLOAD.md` §3.5) a timed variant (`../WORKLOAD.md` §3.5): S3 and S4 timed W1b (`S34_WORKLOAD`; `w4` only outside standard mode), F1 and F2 timed W4 (`ASYNC_WORKLOAD`; `w1b` as an alternative). These are separate workflows in each app that return their start and end times with the result (the start recorded in the first step, so no extra durable write; W1b and W4 themselves are unchanged); S2 runs the batch's `WORKLOADS`. Every system submits by one rule: an unanswered submission is cut and sent again after 10, 20 and 30 s, and a request not accepted within 60 s has failed (`--request-deadline 60s --reattach-after 10s --reattach-max 30s`); the drain is 2 min. 16 collectors per load generator fetch the result of every submitted request, accepted or not (`--collectors`: Restate attach, by invocation ID or idempotency key; Temporal's wait for the result; DBOS's `/w/result/<id>`). A collector stays with one request until it has its result or 30 min have passed since its scheduled time (`--window`), then looks once more; the Job ends once every request is collected. The orchestrator then writes `outcomes.json` and `outcomes.csv` (`loadgen outcomes`: failed, split into not accepted and not completed, completed in more than 5 and 10 min, percentiles of completion time, start delay and execution), `completion.csv` (per second: accepted, completed by the workflow's end, backlog) and `completion.json` (t_clear, t_drain, t_keepup, t_accept; from the end of the overload in S3, from the join in S4, from the fault in F1 and F2), and `steps-after-backlog.json` (step executions against the completed requests). F2b keeps the node down until the last request's 30 min have passed.
  - Every one of these runs reports the same per-second series, all measured at the client (`../WORKLOAD.md` §3.5): offered and not accepted (`outcomes.csv`, by scheduled second), accepted, completed and backlog (`completion.csv`). The harness records nothing system-internal (partition leaders, shards, replicas, primaries).
- **S4** (Restate and Temporal) needs the stack's 6 standby nodes: Terraform variable `standby = ["restate", "temporal"]` adds two node groups per stack across the zones, 3 server nodes with the server pool's label and taint and 3 app nodes with `apps-<stack>`'s, all with the taint `bench/standby`, which no pod tolerates (the app pods' spread rule ignores nodes with that taint: `nodeTaintsPolicy: Honor`). The orchestrator keeps that taint on before every reset, lifts it 2 min into the overload and calls `<system>.sh join` (Restate: the operator scales the cluster to 6; Temporal: Cassandra, frontend, history and matching to 6; both: the app pool from 18 to 36 pods, the new ones on the standby app nodes; in W4's layout, outside standard mode, the branch pool from 12 to 24), records the join time in `faults.json`, and writes the replication check to `s4-check.txt`. The next reset brings the cluster back to 3 nodes (Restate deletes and recreates it; Temporal removes the 3 extra Cassandra nodes from the ring and deletes their volumes) and the app pool back to its size. S4's overload is `S4_PCT` (130, the definition; other values only outside standard mode). S4 adds 96 vCPU per stack. Delete the standby groups after S4.
- `SF_TIME_SCALE` (below 1) shortens every length and fault time, to test the mechanics; such runs aren't results.

**Each run** (one workload at one load point):
1. **Reset the system:** fresh cluster state and fresh app pods (`<system>.sh reset <layout>`); W2a, W2b and W4 use the 6 + 12 pod split.
2. **Preload:** A1 preloads 1M actors, 3 instances in parallel.
3. **Load:** one load generator Job per load point or max-search step: 3 pods, one per load generator node. Each uploads its `summary.json`, `intervals.csv`, `latency.hlog` and workload files.
4. **Checks:**
   - step executions: `bench_step_executions_total`, scraped from every app pod before and after, against steps × successful requests;
   - the load generator kept up (`../WORKLOAD.md` §3.1): `evaluation.json` has `loadgen`, with the highest 1-min CPU of any load generator pod against its node's cores (Prometheus) and the p99 and max send lag (`loadgen report`) over the whole run; `behind_at`, the second the system fell behind (the first of `LG_BEHIND_RUN_S`, 5, seconds in a row with completions under `LG_BEHIND_SHARE`, 0.8, of the offered rate, after the first `LG_SKIP_S`, 10, seconds; from the merged `intervals.csv`); and `before_behind`, the CPU up to that second (`cpu_measured` is false when no 1-min reading exists before it, and the send lag alone decides) and the first of 5 seconds in a row with a send lag over 100 ms. `saturated`: for a run that never fell behind, the CPU exceeds `LG_CPU_SHARE` (0.8) of the node or the p99 send lag `LG_SEND_LAG_MS` (100 ms); for one that did, the same signs before that second only. `saturated_anytime` keeps the whole-run verdict. The rule is in `orchestrator/client-check.jq` (tests: `orchestrator/client_check_test.sh`). `orchestrator/lgcheck.sh` applies it again to a stored run or max-search step and writes `loadgen-check.json` beside its `evaluation.json`. The log marks flagged runs `LOAD GENERATOR SATURATED`;
   - A1: `loadgen verify` over the acknowledgements of every step.
5. **Run manifest** (`run.json`): node types and kernels, images and digests, and the system configuration as deployed.

**Workload IDs in stored results:** a batch writes `"workload_naming": 2` into `batch.json` and every `run.json`, and names its directories with the IDs of `../WORKLOAD.md` §1. A batch without `workload_naming` in its `batch.json` (naming 1, as every batch in `../results/`) stores the same workloads under other directory names, and a `NAMING.json` in each such batch maps them (`w1` → `w1a`, `w2` → `w1b`, `w1b` → `w2a`, `w3c` → `w3b`, `w3b` → `w4`, `w4` → `a1`; `w2b` and `w3a` are unchanged). The orchestrator applies the mapping when it reads maxes from such a batch (`MAX_FROM`).

Prometheus keeps 30 days of node, pod and system metrics; the run manifests have the timestamps to query them.
