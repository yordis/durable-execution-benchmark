#!/usr/bin/env bash
# durable-nats lifecycle for the benchmark: NATS JetStream cluster, stream and bucket bootstrap, engine pods, app pods,
# fresh state per run, checks. Works from a workstation (kubectl context of the benchmark cluster) and inside the
# cluster (the orchestrator Job).
#
#   durable-nats.sh install              the NATS cluster (nats.yaml: 3 servers, one per AZ) and nats-box; waits for a
#                                        JetStream meta group of 3
#   durable-nats.sh bootstrap            delete and recreate stream WORKFLOW and KV bucket WORKFLOW_STATE with 3 replicas
#                                        and the settings of DURABLE_NATS.md §2.1 (the engine, which creates them with 1
#                                        replica, must find them)
#   durable-nats.sh serve                (re)start the engine: 3 `connect-serve` pods (connect-serve.yaml), which create
#                                        the 48 request consumers; waits until all 3 print "Server started"
#   durable-nats.sh apps <layout>        deploy fresh app pods: layout `default` (18 parent pods) or `w4` (W2a, W2b, W4:
#                                        6 parent pods + 12 branch pods)
#   durable-nats.sh reset <layout> [w]   a fresh system for one run: apps and engine down, fresh stream and bucket,
#                                        engine up, fresh apps
#   durable-nats.sh render               the configuration in use (for the run manifest)
#   durable-nats.sh idle                 wait until the engine reports no pending promise or task and the request
#                                        consumers have nothing pending (after an overloaded step)
#   durable-nats.sh verify               the "Verify after deploy" checks of DURABLE_NATS.md §1
#   durable-nats.sh uninstall            remove NATS, the engine, the apps and their volumes: before the nodes go, or a
#                                        storage profile switch (a StatefulSet's storage class can't change)
#
# A reset keeps the NATS cluster and replaces everything the engine keeps in it: stream WORKFLOW (with its consumers)
# and the bucket WORKFLOW_STATE are deleted and created again, so "the system starts fresh for each run"
# (SETUP.md §5, retention). Every engine and app pod is new.
#
# Environment (all required except where a default is shown):
#   NATS_IMAGE           nats server image (2.14 or newer: the alpine variant, with wget), pinned by digest
#   NATS_BOX_IMAGE       nats-box image (the NATS CLI), pinned by digest
#   DURABLE_NATS_IMAGE   durable-nats/setup/server image (the engine), pinned by digest
#   APP_IMAGE            durable-nats/ image, pinned by digest
#   STORAGE_CLASS        default local-nvme
#   DATA_VOLUME_SIZE     default 500Gi (the ebs profile: 1000Gi)
#   STACK                durable-nats (default; the app pods run on pool apps-<stack>)
# SC2016: single quotes are intended (envsubst variable lists, JetStream subjects, expressions run by check)
# shellcheck disable=SC2016,SC2034
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STORAGE_CLASS="${STORAGE_CLASS:-local-nvme}"
DATA_VOLUME_SIZE="${DATA_VOLUME_SIZE:-500Gi}"
STACK="${STACK:-durable-nats}"
NS=durable-nats
APP_NS=durable-nats-app
# Frozen before the first measured run (DURABLE_NATS.md §2.1): fixed at the first bootstrap of the stream, and the
# same on every engine pod. The server and the checks use this one value.
readonly PARTITIONS=48

log() { echo "[durable-nats $(date -u +%H:%M:%S)] $*" >&2; }
die() { log "ERROR: $*"; exit 1; }

# nb <command...>: run a command in nats-box (NATS_URL points at the cluster)
nb() { kubectl -n "$NS" exec deploy/nats-box -- "$@"; }
# js_api <subject> [json body]: one JetStream API request, the reply's JSON on stdout
js_api() { nb nats request --raw "$1" "${2:-{\}}" 2>/dev/null | sed -n '/^{/p' | head -n 1; }
# nats_http <path>: the monitoring endpoint of the first NATS server that answers
nats_http() {
  local i
  for i in 0 1 2; do
    kubectl -n "$NS" exec "nats-$i" -c nats -- wget -qO- "http://localhost:8222$1" 2>/dev/null && return 0
  done
  return 1
}

# The CPU request of the node's pods: all CPU the node has left after the daemonsets (the pods have no CPU limit),
# half for a NATS server and half for the engine pod.
cpu_requests() {
  local node alloc ds alloc_m half
  node="$(kubectl get nodes -l bench/pool=durable-nats -o jsonpath='{.items[0].metadata.name}')"
  [ -n "$node" ] || die "no durable-nats server nodes"
  alloc="$(kubectl get node "$node" -o jsonpath='{.status.allocatable.cpu}')"
  ds="$(kubectl get pods -A --field-selector "spec.nodeName=$node" -o json |
    jq '[.items[] | select(.metadata.ownerReferences[0].kind == "DaemonSet") | .spec.containers[].resources.requests.cpu // "0"
         | if endswith("m") then (.[:-1] | tonumber) else (tonumber * 1000) end] | add // 0')"
  if [[ "$alloc" == *m ]]; then alloc_m="${alloc%m}"; else alloc_m=$((alloc * 1000)); fi
  half=$(((alloc_m - ds) / 2 / 100 * 100))
  echo "${half}m"
}

# wait_cluster: 3 NATS pods ready and a JetStream meta group of 3 servers with a leader, all current
wait_cluster() {
  log "waiting for 3 NATS servers and a JetStream meta group of 3"
  kubectl -n "$NS" rollout status statefulset/nats --timeout=15m >/dev/null
  kubectl -n "$NS" rollout status deployment/nats-box --timeout=5m >/dev/null
  local i meta=""
  for i in $(seq 1 120); do
    meta="$(nats_http /jsz 2>/dev/null | jq -c '.meta_cluster // empty' 2>/dev/null || true)"
    [ -n "$meta" ] && jq -e '(.leader // "") != "" and .cluster_size == 3 and ([.replicas[]? | select(.current != true)] | length) == 0' <<<"$meta" >/dev/null && break
    sleep 5
  done
  [ "$i" -lt 120 ] || { echo "$meta" >&2; die "no JetStream meta group of 3 with a leader"; }
  log "meta group: leader $(jq -r .leader <<<"$meta"), $(jq -r .cluster_size <<<"$meta") servers"
}

cmd_install() {
  : "${NATS_IMAGE:?}" "${NATS_BOX_IMAGE:?}"
  local half
  half="${CPU_REQUEST:-$(cpu_requests)}"
  NATS_CPU="$half"
  export NATS_IMAGE NATS_BOX_IMAGE STORAGE_CLASS DATA_VOLUME_SIZE NATS_CPU
  envsubst '${NATS_IMAGE} ${NATS_BOX_IMAGE} ${STORAGE_CLASS} ${DATA_VOLUME_SIZE} ${NATS_CPU}' <"$HERE/nats.yaml" | kubectl apply -f - >/dev/null
  wait_cluster
}

apps_down() {
  if kubectl get ns "$APP_NS" >/dev/null 2>&1; then
    kubectl -n "$APP_NS" scale statefulset/durable-nats-app statefulset/durable-nats-branch --replicas=0 >/dev/null 2>&1 || true
    kubectl -n "$APP_NS" wait --for=delete pod -l bench/app=durable-nats --timeout=5m >/dev/null 2>&1 || true
  fi
}

serve_down() {
  kubectl -n "$NS" delete deployment connect-serve --ignore-not-found --wait=true >/dev/null
}

# The stream WORKFLOW as the engine would create it (src/stream.rs `ensure_stream`; self-hosting.md "Resources the
# engine bootstraps"), with 3 replicas. The engine finds it, checks subjects and partition routing, and sets
# allow_msg_schedules and allow_direct (already set here).
stream_config() {
  jq -cn --argjson p "$PARTITIONS" '{
    name: "WORKFLOW",
    subjects: ["workflow.requests.*", "workflow.timeouts.>"],
    subject_transform: {src: "workflow.requests.*", dest: "workflow.requests.{{partition(\($p),1)}}"},
    retention: "limits", storage: "file", num_replicas: 3,
    max_age: 0, max_bytes: -1, max_msgs: -1, max_msg_size: -1, max_consumers: -1, max_msgs_per_subject: -1,
    discard: "old", duplicate_window: 120000000000,
    allow_direct: true, allow_msg_schedules: true, allow_rollup_hdrs: false, deny_delete: false, deny_purge: false}'
}

cmd_bootstrap() {
  wait_cluster
  log "recreating stream WORKFLOW and KV bucket WORKFLOW_STATE with 3 replicas, $PARTITIONS partitions"
  nb nats stream rm WORKFLOW --force >/dev/null 2>&1 || true
  nb nats kv del WORKFLOW_STATE --force >/dev/null 2>&1 || true
  local i r
  for i in $(seq 1 60); do
    r="$(js_api '$JS.API.STREAM.CREATE.WORKFLOW' "$(stream_config)")"
    [ -n "$r" ] && ! jq -e 'has("error")' <<<"$r" >/dev/null && break
    sleep 5
  done
  [ "$i" -lt 60 ] || { echo "${r:-no reply}" >&2; die "could not create stream WORKFLOW"; }
  # the settings of the engine's bucket (stream.rs `ensure_kv`, the client's defaults: history 1, file storage), 3 replicas
  for i in $(seq 1 60); do
    nb nats kv add WORKFLOW_STATE --replicas 3 --history 1 --storage file >/dev/null 2>&1 && break
    sleep 5
  done
  [ "$i" -lt 60 ] || die "could not create KV bucket WORKFLOW_STATE"
  log "stream and bucket ready"
}

cmd_serve() {
  : "${DURABLE_NATS_IMAGE:?}"
  local half
  half="${CPU_REQUEST:-$(cpu_requests)}"
  SERVE_CPU="$half"
  export DURABLE_NATS_IMAGE PARTITIONS SERVE_CPU
  serve_down
  envsubst '${DURABLE_NATS_IMAGE} ${PARTITIONS} ${SERVE_CPU}' <"$HERE/connect-serve.yaml" | kubectl apply -f - >/dev/null
  kubectl -n "$NS" rollout status deployment/connect-serve --timeout=10m >/dev/null
  local i n=0 p
  for i in $(seq 1 60); do
    n=0
    for p in $(kubectl -n "$NS" get pods -l app=connect-serve -o jsonpath='{.items[*].metadata.name}'); do
      grep -q 'Server started' < <(kubectl -n "$NS" logs "$p" 2>/dev/null) && n=$((n + 1))
    done
    [ "$n" = 3 ] && break
    sleep 5
  done
  [ "$n" = 3 ] || die "expected 3 engine pods that printed \"Server started\", found $n"
  log "engine: 3 connect-serve pods, $PARTITIONS partitions"
}

cmd_apps() {
  local layout="${1:?layout: default or w4}"
  : "${APP_IMAGE:?}"
  case "$layout" in
    default) APP_REPLICAS=18 BRANCH_REPLICAS=0 ;;
    w4) APP_REPLICAS=6 BRANCH_REPLICAS=12 ;;
    *) die "unknown layout $layout" ;;
  esac
  export APP_IMAGE APP_REPLICAS BRANCH_REPLICAS STACK
  apps_down
  kubectl get ns "$APP_NS" >/dev/null 2>&1 || kubectl create ns "$APP_NS" >/dev/null
  envsubst '${APP_IMAGE} ${APP_REPLICAS} ${BRANCH_REPLICAS} ${STACK} ${STEP_COUNTER_DIR}' <"$HERE/app.yaml" | kubectl apply -f - >/dev/null
  kubectl -n "$APP_NS" rollout status statefulset/durable-nats-app --timeout=10m >/dev/null
  kubectl -n "$APP_NS" rollout status statefulset/durable-nats-branch --timeout=10m >/dev/null
  local i n
  for i in $(seq 1 60); do
    n="$(kubectl -n "$APP_NS" get pods -l bench/app=durable-nats -o json | jq '[.items[] | select(.status.conditions[]? | .type == "Ready" and .status == "True")] | length')"
    [ "$n" = 18 ] && break
    sleep 5
  done
  [ "$n" = 18 ] || die "expected 18 ready app pods, found $n"
  # the second process of a pod may still be launching when the first one makes the pod ready
  sleep 10
  log "apps: $APP_REPLICAS durable-nats-app, $BRANCH_REPLICAS durable-nats-branch"
}

cmd_reset() {
  local layout="${1:?layout}"
  apps_down
  serve_down
  cmd_bootstrap
  cmd_serve
  cmd_apps "$layout"
}

cmd_uninstall() {
  log "deleting namespaces $APP_NS and $NS (their volumes go with them)"
  kubectl delete ns "$APP_NS" "$NS" --ignore-not-found --wait=true --timeout=15m
  # local-path volumes are deleted by the provisioner on their node, EBS volumes by the CSI driver
  local i
  for i in $(seq 1 120); do
    [ "$(kubectl get pv -o json | jq --arg ns "$NS" '[.items[] | select(.spec.claimRef.namespace == $ns)] | length')" = 0 ] && break
    sleep 5
  done
  [ "$i" -lt 120 ] || log "WARNING: volumes of namespace $NS still exist after 10 min: kubectl get pv"
  log "uninstalled"
}

cmd_render() {
  echo "# NATS server configuration (ConfigMap nats-config)"
  kubectl -n "$NS" get configmap nats-config -o jsonpath='{.data.nats\.conf}'
  echo "# NATS server version and JetStream meta group (monitoring endpoint)"
  nats_http /varz | jq -c '{version, jetstream: (.jetstream.config // null)}' || true
  nats_http /jsz | jq -c '.meta_cluster' || true
  echo "# stream WORKFLOW"
  js_api '$JS.API.STREAM.INFO.WORKFLOW' | jq -c '{config, cluster}' || true
  echo "# stream KV_WORKFLOW_STATE (bucket WORKFLOW_STATE)"
  js_api '$JS.API.STREAM.INFO.KV_WORKFLOW_STATE' | jq -c '{config, cluster}' || true
  echo "# request consumer workflow-consumer-0 (one per partition, $PARTITIONS)"
  js_api '$JS.API.CONSUMER.INFO.WORKFLOW.workflow-consumer-0' | jq -c '.config' || true
  echo "# engine arguments"
  kubectl -n "$NS" get deployment connect-serve -o jsonpath='{.spec.template.spec.containers[0].args}' || true
  echo
  echo "# server pods"
  kubectl -n "$NS" get pods -o json | jq -r '.items[] | "\(.metadata.name) \(.spec.nodeName) \([.spec.containers[] | "\(.image) req=\(.resources.requests // {} | tostring) lim=\(.resources.limits // {} | tostring)"] | join(" "))"'
}

# The engine's own count of unfinished work (status --all: promises, tasks, queued messages and timeouts, and the
# request consumers' pending and unacknowledged messages): zero everywhere
engine_status() {
  kubectl -n "$NS" exec deploy/connect-serve -- durable-nats status --nats-url "nats://nats.$NS.svc.cluster.local:4222" --all --json 2>/dev/null
}
engine_backlog() {
  engine_status | jq -r '[.pendingPromises, .pendingTasks, .acquiredTasks, .queuedMessages, .queuedTimeouts, .consumers.pending, .consumers.ackPending] | add' 2>/dev/null || echo unknown
}

cmd_idle() {
  local i n start=$SECONDS
  for i in $(seq 1 180); do
    n="$(engine_backlog)"
    [ "$n" = 0 ] && { log "idle: no pending work after $((SECONDS - start)) s"; return 0; }
    [ $((i % 6)) = 1 ] && log "idle: pending promises, tasks, messages and timeouts $n"
    sleep 10
  done
  log "idle: pending work still $n after 30 min"
}

cmd_verify() {
  local fail=0
  check() { if eval "$2"; then echo "PASS  $1"; else echo "FAIL  $1"; fail=1; fi; }
  kubectl -n "$NS" get pods -o wide
  local zones ver meta si ki ci bad i n
  zones="$(kubectl -n "$NS" get pods -l app=nats -o json | jq '[.items[] | select(.status.phase == "Running") | .metadata.labels["topology.kubernetes.io/zone"] // empty] | unique | length')"
  check "3 NATS pods in 3 zones" '[ "$zones" = 3 ]'
  zones="$(kubectl -n "$NS" get pods -l app=connect-serve -o json | jq '[.items[] | select(.status.phase == "Running") | .metadata.labels["topology.kubernetes.io/zone"] // empty] | unique | length')"
  check "3 engine pods in 3 zones" '[ "$zones" = 3 ]'
  ver="$(nats_http /varz | jq -r .version)"
  echo "NATS server version $ver"
  check "NATS 2.14 or newer" '[ "$(printf "%s\n2.14.0\n" "$ver" | sort -V | head -n 1)" = 2.14.0 ]'
  meta="$(nats_http /jsz | jq -c .meta_cluster)"
  check "JetStream meta group: 3 servers, leader, all current" 'jq -e "(.leader // \"\") != \"\" and .cluster_size == 3 and ([.replicas[]? | select(.current != true)] | length) == 0" <<<"$meta" >/dev/null'
  check "NATS data volumes on storage class $STORAGE_CLASS" \
    '[ "$(kubectl -n "$NS" get pvc -l app=nats -o json | jq --arg c "$STORAGE_CLASS" "[.items[] | select(.spec.storageClassName == \$c)] | length")" = 3 ]'
  si="$(js_api '$JS.API.STREAM.INFO.WORKFLOW')"
  echo "$si" | jq -c '{config, cluster}'
  check "stream WORKFLOW: 3 replicas (leader and 2 current followers), file storage, limits retention" \
    'jq -e ".config.num_replicas == 3 and .config.storage == \"file\" and .config.retention == \"limits\" and (.cluster.leader // \"\") != \"\" and (.cluster.replicas | length) == 2 and ([.cluster.replicas[] | select(.current != true)] | length) == 0" <<<"$si" >/dev/null'
  check "stream WORKFLOW: subjects, partition transform over $PARTITIONS, scheduling and direct reads on, no age or size limit" \
    'jq -e ".config.subject_transform.dest == \"workflow.requests.{{partition($PARTITIONS,1)}}\" and (.config.subjects | sort) == [\"workflow.requests.*\", \"workflow.timeouts.>\"] and .config.allow_msg_schedules == true and .config.allow_direct == true and .config.max_age == 0 and .config.max_bytes == -1" <<<"$si" >/dev/null'
  ki="$(js_api '$JS.API.STREAM.INFO.KV_WORKFLOW_STATE')"
  echo "$ki" | jq -c '{config, cluster}'
  check "bucket WORKFLOW_STATE: 3 replicas, file storage, history 1, discard new, deny delete, direct reads" \
    'jq -e ".config.num_replicas == 3 and .config.storage == \"file\" and .config.max_msgs_per_subject == 1 and .config.discard == \"new\" and .config.deny_delete == true and .config.allow_direct == true and (.cluster.replicas | length) == 2" <<<"$ki" >/dev/null'
  # one request consumer per partition: explicit ack, max_ack_pending 2, unlimited deliveries, 3 replicas
  ci="$(nb sh -c 'i=0; while [ $i -lt '"$PARTITIONS"' ]; do nats request --raw "\$JS.API.CONSUMER.INFO.WORKFLOW.workflow-consumer-$i" "{}" 2>/dev/null | sed -n "/^{/p" | head -n 1; i=$((i+1)); done')"
  n="$(jq -s 'length' <<<"$ci")"
  bad="$(jq -s -r '[.[] | select((.config.ack_policy == "explicit" and .config.max_ack_pending == 2 and .config.max_deliver == -1 and (.cluster.replicas | length) == 2) | not) | .name] | join(" ")' <<<"$ci")"
  check "$PARTITIONS request consumers, explicit ack, max_ack_pending 2, max_deliver -1, 3 replicas${bad:+; wrong: $bad}" '[ "$n" = "$PARTITIONS" ] && [ -z "$bad" ]'
  check "engine pods: --partitions=$PARTITIONS, no --subscribe (every pod handles every partition)" \
    '[ "$(kubectl -n "$NS" get pods -l app=connect-serve -o json | jq --arg p "--partitions=$PARTITIONS" "[.items[] | select((.spec.containers[0].args | index(\$p)) != null and ([.spec.containers[0].args[] | select(startswith(\"--subscribe\"))] | length) == 0)] | length")" = 3 ]'
  # every app process logs its role at launch ("role: parent" or "role: branch", from APP_ROLE): 2 processes per pod
  local p lq badr="" np=0
  for p in $(kubectl -n "$APP_NS" get pods -l bench/app=durable-nats -o jsonpath='{.items[*].metadata.name}' 2>/dev/null); do
    np=$((np + 1))
    lq="$(kubectl -n "$APP_NS" logs "$p" 2>/dev/null | grep -oE 'role: (parent|branch)' | sort | uniq -c | awk '{$1=$1; print}' | paste -sd,)"
    case "$p" in
      durable-nats-app-*) [ "$lq" = "2 role: parent" ] || badr="$badr $p($lq)" ;;
      durable-nats-branch-*) [ "$lq" = "2 role: branch" ] || badr="$badr $p($lq)" ;;
    esac
  done
  check "roles: every app process is a parent, every branch process a branch ($np pods)${badr:+; found:$badr}" '[ "$np" -gt 0 ] && [ -z "$badr" ]'
  if [ "$fail" = 0 ]; then echo "all checks passed"; else echo "some checks FAILED"; return 1; fi
}

case "${1:-}" in
  install) cmd_install ;;
  bootstrap) cmd_bootstrap ;;
  serve) cmd_serve ;;
  apps) shift; cmd_apps "$@" ;;
  reset) shift; cmd_reset "$@" ;;
  render) cmd_render ;;
  preloaded) ;; # A1 is not supported: nothing is preloaded
  idle) cmd_idle ;;
  verify) cmd_verify ;;
  uninstall) cmd_uninstall ;;
  *) sed -n '2,25p' "$0"; exit 2 ;;
esac
