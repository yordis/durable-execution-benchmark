# Fault injection (F1, F2)

The faults of the failover tests (`../../WORKLOAD.md` §11–§12), injected by the orchestrator through a fault agent on each node.

| File | What it does |
|---|---|
| `fault-agent.yaml` | DaemonSet `bench-fault-<stack>` in namespace `bench`: one idle, privileged pod with the host's PID and network namespaces on every node of one stack (label `bench/stack=<stack>`: its server, apps and loadgen pools). It tolerates every `bench/pool` taint and requests 10m CPU and 32 MiB. The orchestrator renders it with `envsubst '${HARNESS_IMAGE} ${STACK}'` for a stack's F runs and deletes it afterwards |
| `kill-container.sh` | F1: SIGKILLs every process of one container at once |
| `node-outage.sh` | F2: cuts one node off the network, stops its kubelet and kills the system's containers on it; restores it later |

The scripts are baked into the harness image at `/bench/setup/fault/` (`../build-harness.sh`, build context `fault`), so the agent runs the same version as the orchestrator. They act on the host through `nsenter -t 1`; the harness image carries `nsenter` (util-linux).

## F1: container kill

```sh
kubectl -n bench exec <agent pod on the app pod's node> -- /bench/setup/fault/kill-container.sh <containerID from the pod status>
```

- Finds the container's cgroup in the host's cgroup tree and writes `cgroup.kill`, which SIGKILLs every process in it in one step. There is no graceful stop, so both Node.js processes of the pod die together. Without `cgroup.kill` (kernel < 5.14) it SIGKILLs each process in `cgroup.procs`.
- Kubernetes restarts the container in the same pod, so the pod keeps its name (DBOS needs it for its executor ID, and durable-nats keeps its pod name for the same reason as a StatefulSet).
- Prints one JSON line: node, container, cgroup, the PIDs killed, the method, the time of the kill (UTC), and the processes left after 5 s (0 when it worked; the exit code is then 0).

## F2: node outage

```sh
kubectl -n bench exec <agent pod on the node> -- /bench/setup/fault/node-outage.sh check <namespace>
kubectl -n bench exec <agent pod on the node> -- env AT=<epoch seconds> /bench/setup/fault/node-outage.sh cut <restore-after-seconds> <namespace>...
kubectl -n bench exec <agent pod on the node> -- /bench/setup/fault/node-outage.sh status
```

A target is a namespace, whose running containers on the node are killed (this needs `crictl` on the node), or a container ID (`containerd://<id>` or the bare ID), which needs nothing more.

**`cut` returns at once.** It copies itself to the host (`/run/bench-fault/`), checks that the node has what the cut needs, and starts the cut as a transient systemd service on the host, `bench-fault-cut`. Once the node is cut, the API server can't reach it, and `kubectl exec` and `logs` go silent with it. The service, in order:
1. waits until `AT` (default: now), so the orchestrator can fix the fault time ahead, for example at the start of the measured phase plus 5 min;
2. schedules the restore first, as systemd timers on the host: `bench-fault-restore` after `restore-after` seconds, and `bench-fault-restore2` 120 s later in case the first one fails. A trap restores at once if any later step fails;
3. drops all traffic to and from the node except loopback, IPv4 and IPv6, in the raw table: before conntrack and kube-proxy, for the node's own and its pods' traffic. Peers see silence, not resets;
4. stops the kubelet, so Kubernetes marks the node NotReady after its usual grace period;
5. SIGKILLs the targets' containers through `cgroup.kill`. Their pod sandboxes stay, so a restarted container keeps its pod and IP.

**The restore** deletes the rules and starts the kubelet, which restarts the killed containers in the same pods, on the same data, as after a reboot. It is idempotent; `restore` runs it by hand on a node that is reachable.

- **F2a:** `restore-after` = 300 (the node returns at t0 + 5 min).
- **F2b:** `restore-after` longer than the rest of the run, so the node comes back only after it. The orchestrator waits for the node to be Ready again before the next reset.
- **Temporal on 6 nodes:** both nodes in the AZ (Cassandra and services), each with its own agent and the same `AT`.

Every step is logged as a JSON line in `/var/log/bench-fault.log` on the node: `scheduled`, `cut` (with `t_cut`, the time the rules went in, and the number of containers killed), `restored` (with the reason: `timer`, `backup-timer`, `manual` or `cut-failed`), and `failed`. `status` prints the rules in place, the kubelet's state, the timers and the end of the log; read it after the node is back to get the exact times for the run manifest.

**Exit codes:** 2 for usage errors, 3 when the preflight fails. Either way nothing has changed on the node.

**Tested** in a privileged container (its own network and cgroup namespaces, with stand-ins for systemd and crictl): the cut at `AT`, both IPv4 and IPv6 rules, the kill of every process in the target cgroup, the restore and its idempotence, and the trap's restore when a step fails. Not yet tested on an EKS node: a smoke test there must show the node going NotReady, no resets reaching its peers, and the kubelet restarting the containers with their data.
