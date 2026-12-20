# Durable execution benchmark: Restate, Temporal, DBOS, durable-nats

A benchmark of four self-hosted durable execution systems: Restate, Temporal on Cassandra, DBOS on PostgreSQL with Patroni, and durable-nats on NATS JetStream.
- **Placement:** each system runs on the same hardware in AWS, spread over 3 availability zones, with every acknowledged write replicated to a second zone.
- **Measurements:** max throughput and latency at low, high and max load. Behaviour under overload, scale-out and the failure of an app container or a whole zone.

This repository has everything needed to run the benchmark in your own AWS account:
- the principles;
- the workloads and the rules for running and evaluating them;
- the infrastructure;
- the system setups;
- the implementations of the workloads;
- the latest results.

## Results at a glance

**Full results, with charts and every test in detail: [durable-execution-benchmarks.com](https://durable-execution-benchmarks.com).** The tables are in `RESULTS.md`. Results as of 10 December 2026, `ebs` storage profile.

### Max throughput per workload

Measured in workflows/s (A1: actor updates/s). The highest rate a system held for 10 minutes with its p99 within the limit and no failed request.

| Workload | Restate | DBOS | Temporal, 6 nodes | Temporal, 3 nodes |
|---|---:|---:|---:|---:|
| W1a, 3 sequential steps | 20,198 | 2,849 | 977 | 522 |
| W1b, 10 sequential steps | 11,751 | 1,419 | 407 | 207 |
| W2a, 3 sequential activities | 8,082 | 780 | 771 | 414 |
| W2b, 10 sequential activities | 2,612 | 413 | 312 | 158 |
| W3a, 8 parallel steps | 13,409 | 1,645 | 653 | 348 |
| W3b, 8 parallel sequences of 3 steps | 5,922 | 288 | 309 | 148 |
| W4, 8 sub-workflows of 3 steps | 2,775 | 234 | 90 | 48 |
| A1, actor writes with a hot subset | 25,540 | 2,663 | 599 | 384 |

### Latency per workload

Showing p50 / p99 at 100 workflows/s (A1: 100 actor updates/s) for every system.

| Workload | Restate | DBOS | Temporal, 6 nodes | Temporal, 3 nodes |
|---|---:|---:|---:|---:|
| W1a | 11 / 13 ms | 18 / 23 ms | 131 / 221 ms | 140 / 220 ms |
| W1b | 22 / 27 ms | 48 / 61 ms | 329 ms / 1.38 s | 405 ms / 1.57 s |
| W2a | 24 / 29 ms | 337 / 347 ms | 153 / 333 ms | 169 / 354 ms |
| W2b | 68 / 91 ms | 1.12 / 1.15 s | 422 ms / 1.92 s | 527 ms / 2.22 s |
| W3a | 7.4 / 9.6 ms | 27 / 35 ms | 124 / 211 ms | 144 / 240 ms |
| W3b | 13 / 16 ms | 78 / 107 ms | 254 / 458 ms | 312 / 566 ms |
| W4 | 22 / 27 ms | 168 / 206 ms | 566 ms / 1.57 s | couldn't sustain the load |
| A1 | 5.8 / 7.7 ms | 18 / 27 ms | 26 / 34 ms | 33 / 107 ms |

### Overload and failures

Failed requests (not accepted within 60 s, or never finished) and the completion p99, which includes time spent waiting, and, in parentheses, the rate the test ran at, in workflows/s. S2 runs W4 at 70% of each system's own max, S3 runs W1b at 30%, then 150%, then 30% of the system's W1b max, and the F tests run W4 at 50%.

| Test | Restate | DBOS | Temporal, 6 nodes | Temporal, 3 nodes |
|---|---:|---:|---:|---:|
| S2, steady load for 2 hours | 0 failures *(1,943 workflows/s)* | 0 failures *(164 workflows/s)* | 0 failures *(63 workflows/s)* | 0 failures *(34 workflows/s)* |
| S3, overload to 150% for 10 min | 0 failures, p99 351 s *(3,525 → 17,627 → 3,525 workflows/s)* | 2,156 failures (0.12%), p99 422 s *(426 → 2,129 → 426 workflows/s)* | 0 failures, p99 310 s *(122 → 611 → 122 workflows/s)* | 0 failures, p99 255 s *(62 → 311 → 62 workflows/s)* |
| F1a, app containers killed one by one | 0 failures, p99 41 ms *(1,388 workflows/s)* | 0 failures, p99 283 ms *(117 workflows/s)* | 0 failures, p99 617 ms *(45 workflows/s)* | 0 failures, p99 574 ms *(24 workflows/s)* |
| F1b, all app containers on one node killed | 0 failures, p99 40 ms *(1,388 workflows/s)* | 0 failures, p99 296 ms *(117 workflows/s)* | 0 failures, p99 535 ms *(45 workflows/s)* | 0 failures, p99 571 ms *(24 workflows/s)* |
| F2a, one zone's servers down for 3 min | 0 failures, p99 203 ms *(1,388 workflows/s)* | 7,875 failures (6.25%), p99 487 s *(117 workflows/s)* | 496 failures (1.02%), p99 124 s *(45 workflows/s)* | 118 failures (0.45%), p99 101 s *(24 workflows/s)* |
| F2b, one zone's servers down for good | 0 failures, p99 615 ms *(1,388 workflows/s)* | 105,658 failures (60.28%), p99 520 s *(117 workflows/s)* | 494 failures (0.74%), p99 113 s *(45 workflows/s)* | 139 failures (0.39%), p99 113 s *(24 workflows/s)* |

## Principles

1. **Open components only.** Every component is open source or source-available and free to self-host:
   - Restate;
   - Temporal, with Cassandra and OpenSearch;
   - DBOS Transact, with PostgreSQL and Patroni;
   - durable-nats, with NATS JetStream;
   - the Kubernetes add-ons.

   No managed cloud offering or paid add-on is used (for example, no DBOS Conductor; `SETUP.md` §5).
2. **Untuned, default setups.** Each system runs one configuration, taken from its documentation's production guidance and frozen before the first measured run.
   - Nothing is tuned for a workload.
   - Crashes, timeouts and a system that can't keep up are results, not problems to tune away (`SETUP.md` §2, standard mode).
3. **The setup an AI agent derives from the docs.** Each system's deployment and configuration are what an AI coding agent arrives at after reading that system's public documentation and its dependencies' documentation, the way a user following the docs would.
   - The agents meant are Claude, Codex, Gemini, Grok and their like.
   - Every setting that differs from its default is listed with its reason and source: a doc page, a source line, a parity rule or a stated choice (section 2 of `restate/RESTATE.md`, `temporal/TEMPORAL.md` and `dbos/DBOS.md`).
   - Anyone can check a setup by asking another agent to read the same docs.
4. **Parity, not sameness.** The systems differ in architecture, so they aren't configured alike. They are made to do the same job (`SETUP.md` §5):
   - every acknowledged write exists in 2 zones;
   - the same retention;
   - the same app-tier resources;
   - no per-request logging;
   - TLS and auth off on the private network for all three.
5. **Reproducible.** Everything needed to reproduce the numbers in `RESULTS.md` is in this repository.
   - Account-specific values (account ID, buckets, registries) are inputs.
   - Images are pinned by digest.
   - Each run records its manifest: node types, kernels, images and the deployed configuration.

## The benchmark

| | |
|---|---|
| Workflow tests, W (`WORKLOAD.md` §4–§6) | W1, inline steps: W1a and W1b, 3 and 10 sequential steps. W2, activities: W2a and W2b, the same with each step a durable call to another service. W3, parallel steps: W3a, 8 steps in parallel, and W3b, 8 parallel sequences of 3 steps, in one execution. W4, sub-workflows: 8 sub-workflows of 3 steps each on other pods, joined |
| Stateful actor tests, A (`WORKLOAD.md` §7) | A1: writes to 1M durable actors, with a hot subset of 100 actors |
| Load points (`WORKLOAD.md` §3.2, §3.3) | Per workload: a max-throughput search, then latency at a low rate common to all systems and at 75% of each system's max |
| Load-shape tests (`WORKLOAD.md` §8–§10) | S2 2-hour soak, S3 overload (150% for 10 min), S4 scale-out from 3 to 6 server nodes, with the app tier doubled, under 130% load. S2 on W4, S3 and S4 on W1b |
| Failover tests (`WORKLOAD.md` §11–§12) | F1 app containers killed (rolling and burst), F2 one zone's server node cut off for 3 min (F2a) or for good (F2b). All on W4 |
| Load generation (`loadgen/`) | Open-loop load with Poisson arrivals from 3 generator nodes, one per zone: requests go out at their scheduled times whatever the latency, so a slow system doesn't slow the offered load. S3, S4, F1 and F2 submit asynchronously and collect every result, so each request's outcome is known |
| Evaluation (`WORKLOAD.md` §3.3, §3.5) | Max: the highest rate at which p99 stays within max(1 s, 10 × the p50 at 10/s) and no request fails. S/F tests: requests not accepted within 60 s, not completed within 30 min, completed in more than 5 and 10 min, and the times to work off the backlog. Every run also checks exactly-once step execution and that the load generator wasn't the bottleneck |
| Storage profiles (`SETUP.md` §3) | `local`: instance-store NVMe. `ebs`: gp3 volumes with 20,000 IOPS and 600 MiB/s |

## Systems and versions

| System | Server | App code |
|---|---|---|
| Restate | Restate 1.8.2-rc.1 (release image), 3 nodes, operator 3.2 | TypeScript, `@restatedev/restate-sdk` 1.19.0 |
| Temporal | Temporal 1.32.2 on Cassandra 5.0.9, OpenSearch 2.19 for visibility. 3 nodes, and 6 nodes as a resource variant | TypeScript, Temporal TS SDK 1.25 |
| DBOS | DBOS Transact TS 5.7 on PostgreSQL 18 with Patroni 4.1, 3 nodes | TypeScript, DBOS Transact TS 5.7 |
| durable-nats | durable-nats 0.1.0 (built from source) on NATS 2.14 JetStream, 3 nodes. No A1 or S4 | TypeScript, `@durable-nats/sdk` 0.1.0 |

Hardware (`SETUP.md` §1, §4), in 3 AZs, every system on its own nodes in one EKS cluster:
- **Servers:** 3 nodes per system, one per AZ, 16 vCPU and 32 GiB each: c8gd.4xlarge with local NVMe on `local`, c8g.4xlarge with gp3 volumes on `ebs`.
- **App pods:** 18 pods of 2 vCPU and 4 GiB on 3 c8g.4xlarge nodes.
- **Load generators:** 3 c8g.2xlarge nodes (8 vCPU, 16 GiB).
- **Fault tolerance:** every acknowledged write is in 2 AZs, and each system must survive the loss of one AZ.

## Repository layout

**Top level, the benchmark for every system:**

| Path | Contents |
|---|---|
| `WORKLOAD.md` | The benchmark definition: workloads, load-shape and failover tests, what a system must support to take part, how runs are measured and evaluated. The template for adding a system |
| `SETUP.md` | Topology rules, nodes, storage profiles, run mode, parity rules, conventions of the system files, cost |
| `RESULTS.md` | The latest results |

**One directory per system,** `restate/`, `temporal/`, `dbos/` and `durable-nats/`, each with the same layout:

| Path | Contents |
|---|---|
| `WORKLOAD_<SYSTEM>.md` | How each workload and test maps onto the system |
| `<SYSTEM>.md` | Deployment and configuration baseline (every changed setting, with reason and source) |
| `README.md`, `src/`, `package.json`, `Dockerfile` | The workload implementation: one TypeScript app, created from the system's own project template |
| `setup/` | Deployment scripts and manifests (`<system>.sh`); for Restate also the server build from source |
| `env/` | Example env files for the run orchestrator, one per stack and storage profile |

`src/bench.ts` is identical in the four apps: the step (in-process, 128 bytes, counted in `bench_step_executions_total`) and the metrics endpoint.

**Shared code:**

| Path | Contents |
|---|---|
| `loadgen/` | The load generator, in Go. It drives every workload open loop against each system (`target_restate.go`, `target_temporal.go`, `target_dbos.go`, `target_durable_nats.go`), runs the A1 preload and check, and merges the results |
| `setup/` | Terraform for the AWS infrastructure, cluster add-ons, image builds, the run orchestrator, the fault agent and the harness image |

## Running it

`setup/README.md` has the steps. In short:
1. Create the infrastructure with Terraform, using your own `.tfvars` and backend file (see the examples in `setup/terraform/`).
2. Install the cluster add-ons (`setup/cluster.sh`).
3. Build the app, load generator and harness images (`setup/build-image.sh`, `setup/build-harness.sh`). The system servers run from their public images.
4. Write one env file per stack and profile, from `<system>/env/*.env.example`.
5. Start orchestrator batches (`setup/orchestrator/start.sh`).

The orchestrator runs inside the cluster and writes every run's results to your S3 bucket.

`SETUP.md` §7 has the hourly cost.
