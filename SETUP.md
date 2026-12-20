# Setup

The setup every system runs on: the topology rules, the run mode, the storage profiles, the nodes, the parity rules that keep the systems comparable, the conventions of the system files and the cost.

Other files:
- **Per system:** deployment and configuration baseline are in `restate/RESTATE.md`, `temporal/TEMPORAL.md`, `dbos/DBOS.md` and `durable-nats/DURABLE_NATS.md`.
- **Workloads:** definitions are in `WORKLOAD.md`; how each system implements them in `restate/WORKLOAD_RESTATE.md`, `temporal/WORKLOAD_TEMPORAL.md`, `dbos/WORKLOAD_DBOS.md` and `durable-nats/WORKLOAD_DURABLE_NATS.md`.
- **Mechanics:** Terraform, cluster add-ons, image builds and the run orchestrator are in `setup/` (`setup/README.md`).

## 1. Overview and topology rules

| | |
|---|---|
| Systems | Restate 1.8.2-rc.1, the release image, operator 3.2. Temporal 1.32.2 on Cassandra 5.0.9, with OpenSearch 2.x for visibility. DBOS Transact TS 5.7.0 on PostgreSQL 18 with Patroni 4.1. durable-nats 0.1.0 (built from source) on NATS 2.14 JetStream |
| App code | TypeScript: the Restate TS SDK 1.19.0 with `@restatedev/restate-sdk-gen`, the Temporal TS SDK 1.25, DBOS Transact TS 5.7.0, `@durable-nats/sdk` 0.1.0 |
| Cloud | AWS, one region, 3 availability zones, one EKS cluster |
| Run | system × storage profile (§3) × mode (§2) × workload or test (`WORKLOAD.md`), for example `restate/local/standard/W1a` or `restate/local/standard/S3-W4` |

**Rules for every system:**
1. **Three nodes per tier, one per AZ.** Each system gets 3 server nodes (its servers, or its database), 3 app nodes and 3 load generator nodes, each tier spread over the same 3 AZs.
2. **Tolerates the loss of one AZ.** Every acknowledged write exists in 2 AZs before it is acknowledged (§5), and the system keeps serving when one AZ's server node is lost (`WORKLOAD.md` §12).
3. **The same resources.** Every system gets the same instance types, the same memory budget per server node and the same app-pod layout (§4).
4. **Isolation.** A system's nodes run only that system's pods, plus the daemonsets (CNI, kube-proxy, CSI node driver, node exporter). Each system is a separate stack with its own server, app and load generator nodes, so stacks can run at the same time. Only the infra nodes are shared.
5. **Zones by ID.** The 3 AZs must offer every instance type in §4. Choose them by AZ ID: AZ names map to different physical zones in each AWS account.
6. **Private network.** Everything runs in one VPC's private subnets, with TLS and auth off for every system (§5). A NAT gateway serves image pulls, and S3 is reached through a gateway endpoint; neither is on the measured path.

**Shared by all stacks:** 2 infra nodes (Prometheus, Grafana, the operators, the run orchestrator) and the EKS control plane. The orchestrator runs in the cluster as a Kubernetes Job and writes every run's results to S3, so a run doesn't depend on a workstation.

## 2. Run mode

### Standard mode

**What it measures:** what a user gets from a setup that follows each system's production guidance, without tuning it for their workload.

**Configuration:** one configuration per system, set before its first measured run, from:
- the production advice in the system's docs and its dependencies' docs;
- the parity rules (§5);
- where the docs are silent or conflict, a choice, stated with its reason in the system file (§6).

Section 2 of each system file lists every setting that differs from its default, with a reason and a source. Both storage profiles use the same configuration; only the storage wiring differs.

**Rules:**
1. **Workload-agnostic.** No setting depends on which workload runs. A value derived from the hardware is used only where the docs give a sizing rule, and it is computed once for the fixed hardware.
2. **The workload definition is not tuning.** A feature a workload needs, a limit it imposes and the pod pool a piece of its code runs on belong to the workload.
3. **Frozen before the first measured run.** Crashes, timeouts and a system that can't keep up are results. The only allowed change is correcting a deviation from the documented setup; it applies to every workload, and that system's runs are repeated.
4. **Timeouts stay at their defaults,** including failover detection.

**Resource variants** are not tuning. A change of resources, such as Temporal on 6 nodes (§4), is reported as a variant of its own.

## 3. Storage profiles

Every run uses one of two storage profiles for the server tier.

| | `local`: local NVMe SSD | `ebs`: EBS gp3 persistent volumes |
|---|---|---|
| Server instance | c8gd.4xlarge | c8g.4xlarge |
| Data disk | 1 × 950 GB NVMe instance store per node, shared by the pods on that node | one gp3 volume per stateful pod: 1,000 GiB, 20,000 IOPS, 600 MiB/s |
| Kubernetes volumes | Local PersistentVolumes on the NVMe, through a node-local provisioner | EBS CSI driver, StorageClass `gp3` with `volumeBindingMode: WaitForFirstConsumer` |
| A pod or process restart | keeps its data | keeps its data |
| Loss of a node | loses that node's data. The replacement starts empty and rebuilds from the other replicas (Restate also from its S3 snapshots) | keeps the data. The volume reattaches to a replacement node in the same AZ |

- **Same compute:** c8g.4xlarge and c8gd.4xlarge are identical except for the local NVMe (§4).
- **gp3 sizing:** 20,000 IOPS and 600 MiB/s is about the instance's baseline EBS performance, so the volume doesn't throttle below what the node can sustain. 1,000 GiB is about the capacity of the local NVMe. gp3 includes 3,000 IOPS and 125 MiB/s and goes up to 80,000 IOPS and 2,000 MiB/s.
- **What goes on the data disk:**
  - Restate: each server pod's data directory (log server, partition store, metadata). Snapshots go to S3 in both profiles.
  - Temporal: Cassandra and OpenSearch. On `ebs`, Cassandra gets the profile's volume and OpenSearch its own gp3 volume at the included baseline (100 GiB, 3,000 IOPS, 125 MiB/s).
  - PostgreSQL: the data directory and WAL, on one volume.
- **Common to both:** root volumes and the infra nodes use default gp3 volumes. The file system and mount options are the same, and are recorded with the run manifests.
- **Durability:** the rule of §5.1 applies unchanged. EBS replicates a volume within its AZ, which doesn't count as a second AZ. On EBS every fsync waits for a network round trip, so a store that must fsync pays more for it than on local NVMe.

## 4. Nodes and resources

| Pool | Nodes per stack | Instance type | vCPU | Memory | Local disk |
|---|---|---|---|---|---|
| Server, `local` | 3, one per AZ | c8gd.4xlarge | 16 | 32 GiB | 950 GB NVMe |
| Server, `ebs` | 3, one per AZ | c8g.4xlarge | 16 | 32 GiB | none; gp3 volumes (§3) |
| Apps | 3, one per AZ | c8g.4xlarge | 16 | 32 GiB | none |
| Load generators | 3, one per AZ | c8g.2xlarge | 8 | 16 GiB | none |
| Standby servers, S4 only | 3, one per AZ | the server type | 16 | 32 GiB | as the server pool |
| Standby apps, S4 only | 3, one per AZ | c8g.4xlarge | 16 | 32 GiB | none |
| Infra, shared | 2 | m8g.2xlarge | 8 | 32 GiB | none |

All are Graviton4 (arm64). c8g.4xlarge and c8gd.4xlarge have 7.5 Gbps network bandwidth (up to 15 Gbps) and an EBS baseline of 20,000 IOPS and 625 MB/s (up to 40,000 IOPS and 1,250 MB/s).

**Server tier:**
- **Memory budget:** 27 GiB per node for every system. EKS leaves 27.89 GiB of a server node allocatable.
- **CPU:** pods have no CPU limits.
- **Kernel:** every server node sets `vm.max_map_count` to 1048575 at boot (`setup/terraform/server-sysctl.sh`). It's only a limit; Cassandra asks for it, while RocksDB and PostgreSQL don't map their data files.
- **Pods per node:**
  - Restate: one server pod, 27 GiB.
  - PostgreSQL: one pod, 27 GiB.
  - durable-nats: one NATS server pod (24 GiB) and one engine pod (3 GiB).
  - Temporal: Cassandra, OpenSearch, history, matching, frontend and the internal worker share each node (`temporal/TEMPORAL.md` §1).
- **Temporal on 6 nodes,** a resource variant (§2): 3 nodes run only Cassandra, and 3 run OpenSearch and the Temporal services, one of each kind per AZ. The budget per node and Temporal's configuration stay the same; only the values sized from the resources change (`temporal/TEMPORAL.md` §1). It runs every workload and test except S4.
- **Standby server nodes** (S4 only): one per AZ, so every AZ ends with 2 server nodes and the 2-AZ replication rule holds (`WORKLOAD.md` §10). They hold no pods of the system until they join. The joining pods are sized as on the other server nodes and use the profile's disk. Leaders aren't pinned. DBOS doesn't run S4: all its writes go to one Postgres primary, and the open-source stack has no way to add write capacity on new nodes (`dbos/DBOS.md` §2.3).

**App tier:**
- 18 pods of 2 vCPU and 4 GiB per system (requests = limits), 6 per app node.
- Each pod runs 2 Node.js processes (`node:cluster`), one event loop each: a single Node.js process uses at most about one core.
- W2a, W2b and W4 split the pods into 6 parent pods and 12 branch pods.
- **S4** (Restate and Temporal): at the join the app tier doubles onto 3 standby app nodes, which hold no pods until the join: W1b's app pool doubles to 36 pods, 6 new ones per node.
- **Why 2 vCPU per pod:** DBOS recommends more than 1 vCPU per pod; Temporal recommends at least 2 workers per task queue, on separate hosts; Restate has no requirement.

**Load generators:** 3 instances, one per load generator node, each sends a third of the load (`WORKLOAD.md` §3.1).

## 5. Parity rules

These make the systems do the same job. They're part of the setup, not tuning.

| Topic | Rule | Restate | Temporal | DBOS | durable-nats |
|---|---|---|---|---|---|
| Replication | Every acknowledged write exists in 2 AZs | `default-replication = "{zone: 2}"` | Cassandra RF 3 with LOCAL_QUORUM (Temporal's default) | Patroni quorum sync, `ANY 1` of 2 standbys, with `synchronous_mode_strict: true`. Patroni says strict mode is needed "to guarantee that each write is stored durably on at least two nodes" | `num_replicas: 3` on the stream and the KV bucket, 3 servers in 3 AZs: a quorum of 2 acknowledges |
| Durability | Replication makes a write durable. Where replication covers it, a write isn't fsynced before its ack (§5.1) | `log-server.rocksdb-disable-wal-fsync = true` | Cassandra's periodic commit log (its default) acks before fsync; OpenSearch translog `async` | `synchronous_commit = remote_write`: one standby has written the WAL to its OS. The primary still flushes, because Postgres has no safe way to skip that | JetStream file store, default `sync_interval` (no per-write fsync); replication makes the write durable |
| Retention | Completed executions are kept 24 h in every run, the S2 soak included (`WORKLOAD.md` §8). State is reset between runs | idempotency and journal retention 1 d (defaults) | namespace retention 1 d (the minimum) | Automatic retention needs Conductor; the open-source core deletes only on request (`DBOS.deleteWorkflows`). Runs are shorter than 24 h, and each starts with a fresh system database | no age or size limit on the stream or bucket; each run starts with a fresh stream and bucket |
| Admission limiters | Limiters that only protect a shared cluster are lifted | none by default | lifted (`temporal/TEMPORAL.md` §2) | none by default | none by default |
| Licences | Only components free to self-host; no paid add-ons | | | no Conductor |  |
| Storage | All durable state is on the profile's data disks (§3) | | | |  |
| Security | TLS and auth off on the private network, the same for all | | | |  |
| Observability | Metrics on, tracing off, the same for all. No per-request log lines in the app pods | SDK `RESTATE_LOGGING=WARN` | SDK defaults | SDK defaults | SDK defaults |

### 5.1 Durability: what an acknowledgement means

**The rule:** a write is durable once it's in a second AZ. A store fsyncs before acknowledging only where it needs that to stay consistent after a crash; per-write fsync defaults are meant for single-node setups.

| | Acknowledged after | Copies at ack | fsync before the ack | An acknowledged write is lost only if |
|---|---|---|---|---|
| Restate | 2 log servers in 2 AZs stored the record. The sequencer sends each record to all 3 log servers of the log's node set, one per AZ, so the third usually receives it too | 2–3 | none | every log server holding it crashes at OS level (power, kernel) before the data reaches disk |
| Temporal (Cassandra) | 2 of 3 replicas wrote the commit log (LOCAL_QUORUM); the third receives it too | 2–3 | none; the commit log syncs every 10 s | every replica holding it crashes at OS level within that window |
| DBOS (Postgres) | the primary flushed its WAL, and 1 of 2 standbys wrote it to its file system | 2 | on the primary | "both the primary and the standby crash and the database of the primary gets corrupted at the same time" (PostgreSQL docs) |
| durable-nats (JetStream) | 2 of the 3 replicas of the stream accepted the message (R3 across 3 AZs); the third receives it too | 2–3 | none; the file store syncs on a timer (unchecked against the NATS docs) | every replica holding it crashes at OS level before the sync |

The details and sources are in each system file: `restate/RESTATE.md` §2.2, `temporal/TEMPORAL.md` §2.2, `dbos/DBOS.md` §2.2 and `durable-nats/DURABLE_NATS.md` §2.2.

## 6. Conventions in the system files

- **Section 2** of each system file opens with **Changed from defaults**: every setting whose value differs from what the software ships with. Anything not listed runs at its default.
- **Each change** gives the default, our value, a source and one of these reasons:
  - **Docs:** the system's or the dependency's docs require or recommend it for production.
  - **Parity:** one of the rules in §5.
  - **Sizing:** computed once for the fixed resources in §4.
  - **Workload:** part of a workload's definition (§2, rule 2).
  - **Guidance:** the vendor's guidance that isn't on a docs page yet; the system file says what it is.
  - **Choice:** where the docs are silent or conflict; the row gives the reason.
- **Dependencies follow their own docs:** PostgreSQL, Patroni, Cassandra and OpenSearch settings come from their own docs.
- **Defaults are checked against the source code** at the pinned versions: Restate v1.8.2-rc.1 (also checked in the release image's configuration dump), the Restate TS SDK v1.19.0, Temporal v1.32.2, the Temporal TS SDK v1.25.0, DBOS Transact TS v5.7.0 (tag `v5.7`, commit `7e6cf32fd`), PostgreSQL REL_18_STABLE.
- **Verification:** each system file has a "Verify after deploy" list. Run it before the first measured run on each profile.

## 7. Cost

On-demand prices in us-east-1, per hour: c8gd.4xlarge $0.7838, c8g.4xlarge $0.6381, c8g.2xlarge $0.3190, m8g.2xlarge $0.3590. A gp3 data volume of §3 costs about $0.25 per hour.

| Per hour, with the infra nodes | `local` | `ebs` |
|---|---|---|
| One stack (3 server, 3 app, 3 load generator nodes) | $5.94 | $6.26 (Temporal $6.29) |
| Temporal on 6 nodes | $8.29 | $8.21 |
| S4's 6 standby nodes (3 server, 3 app), added | $4.27 | $3.83, plus $0.76 for the server nodes' volumes |
| `restate`, `dbos` and `temporal` together | $16.39 | $17.39 |
| All four stacks (41 nodes, 544 vCPU) | $23.96 | $24.88 |

Also billed: the EKS control plane ($0.10 per hour), traffic between AZs ($0.01 per GB each way; during replication-heavy runs it can cost as much as the instances), root volumes and S3.
