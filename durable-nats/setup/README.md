# durable-nats setup

Deploys the durable-nats side of the benchmark (`../DURABLE_NATS.md`, `../../SETUP.md` §4) on the `durable-nats` node pool, with the app pods on `apps-durable-nats` (stack `durable-nats`, `../../setup/README.md`).

| File | Contents |
|---|---|
| `server/` | Image: the `durable-nats` binary, built from source at the pinned commit (the project has no release artifact). Needs the build context `src` |
| `nats.yaml` | 3 NATS servers with JetStream, one per AZ, 24 GiB each, file storage on the profile's volume; `nats-box` for the CLI |
| `connect-serve.yaml` | The engine: 3 `connect-serve` pods, one per AZ, 3 GiB each, 48 partitions, every pod on every partition |
| `app.yaml` | App StatefulSets: 18 pods × 2 processes (`durable-nats-app`), or 6 parents + 12 branch pods in W2a, W2b and W4 (`durable-nats-branch`) |
| `durable-nats.sh` | Install, bootstrap, reset per run, render, idle, verify, uninstall |

```sh
bash durable-nats.sh install           # NATS cluster; waits for a JetStream meta group of 3
bash durable-nats.sh reset default     # what the orchestrator does before every run
bash durable-nats.sh verify            # ../DURABLE_NATS.md §1 "Verify after deploy"
bash durable-nats.sh uninstall         # NATS, the engine, the apps and their volumes: before the nodes go or the storage profile changes
```

**A reset** stops the app pods and the engine, deletes and recreates stream `WORKFLOW` and bucket `WORKFLOW_STATE` with 3 replicas (the engine would create them with 1), starts the engine, waits until all 3 pods print `Server started`, and starts fresh app pods. The NATS cluster keeps running.

**The partition count** (48) is set in `durable-nats.sh` and frozen for all runs: it can't change after the first bootstrap.

**A1** is not supported; `preloaded` does nothing.

**Environment:** `NATS_IMAGE` (2.14 or newer, alpine variant), `NATS_BOX_IMAGE`, `DURABLE_NATS_IMAGE` (built from `server/`), `APP_IMAGE` (`../`, built with the build context `sdk`), all pinned by digest; `STORAGE_CLASS` and `DATA_VOLUME_SIZE` (`local-nvme` and 500Gi; on `ebs`, `gp3-data` and 1000Gi).

**Not tested against a live cluster:** the bootstrap, verify and idle commands use the NATS CLI and monitoring endpoints as documented, and were checked only for syntax. Run `verify` after the first install.
