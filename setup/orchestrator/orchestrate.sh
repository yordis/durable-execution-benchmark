#!/usr/bin/env bash
# Run orchestrator (SETUP.md §4): runs the standard-mode load points of WORKLOAD.md §3.2 for one stack and
# storage profile, inside the cluster, and writes everything to S3. One invocation = one batch. Batches
# of different stacks can run at the same time: each stack has its own server, apps and loadgen nodes.
#
# Per workload, every run starts from a reset system (`<system>.sh reset`):
#   low   fixed rate, 100/s for every workload (A1: actor updates/s), 60 s warmup + 5 min measured
#   max   first a reference step at REF_RATE (10/s); the search's p99 limit is max(P99_FLOOR_MS (1 s),
#         LIMIT_FACTOR (10) × the reference step's merged p50). Then, on one system state:
#         - ramp: from MAX_START (500/s) in ×1.5 steps of 30 s warmup + 60 s until a step fails;
#         - confirm: the highest passing ramp rate held for MAX_HOLD (600 s) after 30 s warmup; if it fails,
#           ×1/1.5 held steps down until one passes;
#         - bisect: MAX_BISECT (3) held steps between the highest held pass and the lowest failing rate.
#         A step passes if ok ≥ 99% of scheduled, nothing failed, dropped or unfinished, and p99 ≤ the limit
#         (the largest per-instance p99, an upper bound of the merged p99).
#         Max = the highest rate that passed a held step (WORKLOAD.md §3.3: the max holds for 10 min). Then the
#         extension: from the highest rate measured, ×EXT_FACTOR (1.25) steps of 60 s until a step's p99
#         exceeds P99_CEILING_MS (10 s) or it loses more than 1% of its requests. The extension doesn't change
#         the max; max.json records every step's merged latency and length.
#   high  HIGH_FRACTION (75%) of max, 60 s warmup + 5 min measured
#   low and high (and fixed, atmax) are judged with the p99 limit of the workload's search (WORKLOAD.md §3.2),
#   from max.json of this batch or MAX_FROM's; a low point that ran before the search is judged again after it.
#   A point that fails is kept and reported as failed, even when a higher rate passed.
# `smoke` runs every workload once at 100/s for 30 s, with 10,000 A1 entities.
# Load-shape and failover tests (WORKLOAD.md §8–§12), each one run from a reset system at shares of the max
# that batch MAX_FROM found (same stack, profile and mode), with every measured phase evaluated. s2 runs each
# workload of WORKLOADS; s3 and s4 run timed W1b once (S34_WORKLOAD), f1a, f1b, f2a and f2b timed W4 (ASYNC_WORKLOAD):
#   s2    70% of max for 2 h (8 windows of 15 min), at the standard retention (nothing is deleted during the run)
#   s3    30% for 5 min, 150% for 10 min, 30% for 15 min, submitted asynchronously;
#         completions and backlog measured
#   f1a   50%; 5 min, then one app container SIGKILLed every 30 s for 9 min (each pod once), 3 min after
#   f1b   50%; 5 min, then every app container of one app node at once, 5 min after
#   f2a   50%; 5 min, then the stack's server node(s) in one AZ silent for 3 min, 10 min after their return
#   f2b   50%; 5 min, then the same outage for the remaining 20 min
#   fixed one run per rate in FIXED_RATES, each like the high point (fresh system, 60 s warmup + 5 min), e.g. for a
#         latency-against-throughput sweep
#   s4    Restate and Temporal: 50% for 2 min, then 130% for 12 min, submitted asynchronously; 2 min into the overload
#         the 3 standby server nodes (Terraform variable standby) join and the app tier doubles onto the 3 standby
#         app nodes (W1b's layout: the whole pool; W4's, outside standard mode: the branch pool); completions and
#         backlog measured from the join
#
# Environment:
#   SYSTEM, PROFILE         e.g. restate, local
#   STACK                   default SYSTEM; temporal-6n for Temporal's 6-node layout. Names the server namespace
#                           (<stack>), the app namespace (<stack>-app), the node pools (apps-<stack>,
#                           loadgen-<stack>) and the results prefix
#   RESULTS_BUCKET          S3 bucket; results go to <stack>/<profile>/<mode>/<batch>/<workload>/<run>/
#   HARNESS_IMAGE           this image (the load generator pods run it too)
#   WORKLOADS               default "w1a w1b w2a w2b w3a w3b w4 a1" (durable-nats: without a1)
#   ASYNC_WORKLOAD          f1a, f1b, f2a, f2b: the workload whose timed variant they run, w4 (default) or w1b
#   S34_WORKLOAD            s3, s4: the workload whose timed variant they run, w1b (default, the definition); w4
#                           only with MODE other than standard
#   S4_PCT                  S4: the overload's share of max in % (default 130, the definition; other values only
#                           with MODE other than standard)
#   POINTS                  default "low max high"; or "smoke"; or "atmax": one step held MAX_HOLD at MAX_FROM's max rate
#   MODE                    default standard
#   BATCH_ID                default: UTC start time
#   AFTER_JOB               optional: wait until this orchestrator Job (namespace bench) has finished
#   MAX_FROM                atmax and high: the batch whose max rates are used (same stack, profile and mode);
#                           default for high: this batch
#   MAX_START               max: rate of the first step (default 500), one number or per workload
#                           ("w1a=17627 w1b=5697 ..."; workloads not listed start at 500). If the first
#                           step fails, the search steps down by ×1/1.5 until a step passes (not below 10/s)
#   MAX_BISECT              max: bisection steps after the confirmation (default 3). Each one is held for
#                           MAX_HOLD at the midpoint of the highest held pass and the lowest failing rate, on
#                           the same system state, after the app pods' step counter has stood still for 60 s,
#                           the system reports no queued work (<system>.sh idle) and the server tier is quiet
#   MAX_HOLD                max: measured seconds of the confirmation and bisection steps (default 600; the
#                           definition's 10 min, lower only to test the mechanics)
#   PROM_URL                Prometheus (default: the in-cluster kube-prometheus-stack). The quiet check
#                           reads the server tier's CPU from it
#   HIGH_FRACTION           high: share of max (default 0.75)
#   REF_RATE                max: rate of the reference step (default 10)
#   P99_FLOOR_MS, LIMIT_FACTOR  max: p99 limit = max(P99_FLOOR_MS, LIMIT_FACTOR × reference p50) (defaults 1000, 10)
#   P99_CEILING_MS          max: the extension stops after a step whose p99 exceeds this (default 10000)
#   EXT_FACTOR              max: rate factor between extension steps (default 1.25)
#   SF_TIME_SCALE           S and F runs: factor on every length and fault time (default 1; less only to test
#                           the mechanics, never for results)
#   S2_PCT                  S2: share of max in % (default 70, the definition; other values only with MODE other
#                           than standard, e.g. investigation)
#   F2_ZONE_ID              F2 and F1b: the zone of the server node(s) taken down and of the app node (default use1-az1)
#   RESTATE_SCOPE           Restate W1–W4: "request" calls service W in a per-request scope
#                           (loadgen --restate-scope); empty: unscoped
#   plus what the system script needs (<system>/setup/<system>.sh)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
: "${SYSTEM:?}" "${PROFILE:?}" "${RESULTS_BUCKET:?}" "${HARNESS_IMAGE:?}"
export STACK="${STACK:-$SYSTEM}"
case "$SYSTEM/$STACK" in
  restate/restate | dbos/dbos | durable-nats/durable-nats | temporal/temporal | temporal/temporal-6n) ;;
  *) echo "unsupported stack $STACK for system $SYSTEM" >&2; exit 2 ;;
esac
SERVER_NS="$STACK" # the system's server pods
APP_NS="$STACK-app" # its app pods
MODE="${MODE:-standard}"
S2_PCT="${S2_PCT:-70}"
if [ "$MODE" = standard ] && [ "$S2_PCT" != 70 ]; then echo "S2_PCT=$S2_PCT: standard S2 runs at 70% of max (WORKLOAD.md)" >&2; exit 1; fi
S34_WORKLOAD="${S34_WORKLOAD:-w1b}"
case "$S34_WORKLOAD" in w1b | w4) ;; *) echo "S34_WORKLOAD must be w1b or w4" >&2; exit 1 ;; esac
if [ "$MODE" = standard ] && [ "$S34_WORKLOAD" != w1b ]; then echo "S34_WORKLOAD=$S34_WORKLOAD: standard S3 and S4 run timed W1b (WORKLOAD.md)" >&2; exit 1; fi
S4_PCT="${S4_PCT:-130}"
if [ "$MODE" = standard ] && [ "$S4_PCT" != 130 ]; then echo "S4_PCT=$S4_PCT: standard S4 overloads at 130% of max (WORKLOAD.md)" >&2; exit 1; fi
BATCH_ID="${BATCH_ID:-$(date -u +%Y%m%dT%H%M%SZ)}"
# durable-nats has no A1 (WORKLOAD.md §2)
if [ "$SYSTEM" = durable-nats ]; then WORKLOADS="${WORKLOADS:-w1a w1b w2a w2b w3a w3b w4}"; else WORKLOADS="${WORKLOADS:-w1a w1b w2a w2b w3a w3b w4 a1}"; fi
if [ "$SYSTEM" = durable-nats ]; then
  case " $WORKLOADS " in *" a1 "*) echo "durable-nats has no A1 (WORKLOAD.md §2): WORKLOADS must not list a1" >&2; exit 1 ;; esac
fi
POINTS="${POINTS:-low max high}"
export AWS_REGION="${AWS_REGION:-us-east-1}"
SYSTEM_SH="$HERE/../../$SYSTEM/setup/$SYSTEM.sh"
INSTANCES=3
WORK=/tmp/bench
PREFIX="$STACK/$PROFILE/$MODE/$BATCH_ID"

# Quiet check (WORKLOAD.md §3.2): before the first step after an A1 preload, and between max-search
# steps, the server tier's CPU must be back near its level after the reset.
PROM_URL="${PROM_URL:-http://prometheus-operated.monitoring.svc.cluster.local:9090}"
QUIET_SLACK_CORES=1      # quiet: at most the idle level + max(1 core, 25%) ...
QUIET_SLACK_SHARE=0.25
QUIET_READINGS=4         # ... in 4 readings in a row, 15 s apart, each a 1-min average
QUIET_MAX=1800           # give up after 30 min (recorded)
QUIET_FALLBACK=600       # without Prometheus: wait a fixed 10 min (recorded)
IDLE_CORES=""            # the server tier's CPU after the last reset; set by prepare()

# Load points (WORKLOAD.md §3.2, §3.3)
MAX_START="${MAX_START:-500}"
MAX_FACTOR=1.5
MAX_BISECT="${MAX_BISECT:-3}"
MAX_HOLD="${MAX_HOLD:-600}" # the max must hold for 10 min (WORKLOAD.md §3.3): confirmation and bisection steps
RAMP_S=60                   # the ramp's steps and the extension's
MAX_STEPS=25
HIGH_FRACTION="${HIGH_FRACTION:-0.75}"
# p99 limit of a max search (WORKLOAD.md §3.3): max(floor, factor × p50 at REF_RATE)
REF_RATE="${REF_RATE:-10}"
P99_FLOOR_MS="${P99_FLOOR_MS:-1000}"
LIMIT_FACTOR="${LIMIT_FACTOR:-10}"
P99_LIMIT_MS="$P99_FLOOR_MS" # the limit runs are judged with; max_run sets it from the reference step, the other
                             # points from the search's max.json (search_limit). Each run sets it in its own subshell.
# Extension after the search (WORKLOAD.md §3.3)
P99_CEILING_MS="${P99_CEILING_MS:-10000}"
EXT_FACTOR="${EXT_FACTOR:-1.25}"
EXT_MAX_STEPS=10
P99_LIMITS_REPORTED="1000 2000 5000 10000" # max.json: the max under each of these p99 limits, from the recorded steps
MIN_OK_SHARE=0.99
# The max-search pass criteria (WORKLOAD.md §3.3), for jq: every step, low and high point is judged with it
PASS_JQ='def passes($p99; $share): .ok >= $share * .scheduled and .failed == 0 and .dropped == 0 and .unfinished == 0 and (.p99_ms_max // 1e18) <= $p99;'
JOB_TIMEOUT="${JOB_TIMEOUT:-3600}" # a load generator Job that runs longer than this is deleted and its run fails

case "$SYSTEM" in
  restate) TARGET_ARGS="--restate-ingress http://restate.restate.svc.cluster.local:8080"
    [ -n "${RESTATE_SCOPE:-}" ] && TARGET_ARGS="$TARGET_ARGS --restate-scope $RESTATE_SCOPE" ;;
  temporal) TARGET_ARGS="--temporal-address dns:///temporal-frontend-headless.$SERVER_NS.svc.cluster.local:7233 --temporal-namespace default" ;;
  dbos) TARGET_ARGS="--dbos-url http://dbos-app.$APP_NS.svc.cluster.local:3000 --dbos-appdb postgresql://postgres:dbos@postgres.$SERVER_NS.svc.cluster.local:5432/bench" ;;
  durable-nats) TARGET_ARGS="--durable-nats-url http://durable-nats-app.$APP_NS.svc.cluster.local:3000" ;;
  *) echo "unsupported system $SYSTEM" >&2; exit 2 ;;
esac

log() { echo "[orchestrator $STACK $(date -u +%H:%M:%S)] $*" >&2; }
mkdir -p "$WORK"

steps_per_request() { case "$1" in w1a | w2a) echo 3 ;; w1b | w2b) echo 10 ;; w3a) echo 8 ;; w3b | w4) echo 24 ;; *) echo 0 ;; esac; }
# W2a and W2b run on W4's layout: parent pods and branch pods (WORKLOAD.md §5).
layout_of() { case "$1" in w4 | w2a | w2b) echo w4 ;; *) echo default ;; esac; }
low_rate() { echo 100; } # every workload, A1 included (WORKLOAD.md §3.2)
per_instance() { awk -v r="$1" -v n="$INSTANCES" 'BEGIN { printf "%.3f", r / n }'; }

# --- jobs ------------------------------------------------------------------------------------

# lg_job <name> <instances> <s3 dest under the batch> <loadgen args> [pre-command]. The Job is named
# <name with the stack after its first word> (lg-<stack>-..., pre-<stack>-...), so stacks don't collide.
lg_job() {
  local name="${1%%-*}-$STACK-${1#*-}" n="$2" dest="$3" args="$4" pre="${5:-true}"
  JOB_NAME="$name" INSTANCES="$n" DEST="$PREFIX/$dest" LG_ARGS="$args" PRE_CMD="$pre" BATCH_ID="$BATCH_ID" \
    HARNESS_IMAGE="$HARNESS_IMAGE" RESULTS_BUCKET="$RESULTS_BUCKET" AWS_REGION="$AWS_REGION" STACK="$STACK" \
    envsubst '${JOB_NAME} ${INSTANCES} ${DEST} ${LG_ARGS} ${PRE_CMD} ${BATCH_ID} ${HARNESS_IMAGE} ${RESULTS_BUCKET} ${AWS_REGION} ${STACK}' \
    <"$HERE/loadgen-job.yaml" >"$WORK/$name.yaml"
  kubectl -n bench delete job "$name" --ignore-not-found --wait=true >/dev/null
  kubectl apply -f "$WORK/$name.yaml" >/dev/null
  log "job $name started ($n × loadgen $(echo "$args" | cut -c1-160))"
  local st deadline=$((SECONDS + JOB_TIMEOUT))
  while true; do
    st="$(kubectl -n bench get job "$name" -o json 2>/dev/null | jq -r '[.status.conditions[]? | select(.status == "True") | .type] | join(",")' 2>/dev/null || true)"
    case ",$st," in
      *,Complete,*) log "job $name complete"; return 0 ;;
      *,Failed,*) log "job $name FAILED"; kubectl -n bench logs -l job="$name" --tail=20 --prefix >&2 || true; return 1 ;;
    esac
    if [ "$SECONDS" -gt "$deadline" ]; then
      log "job $name TIMED OUT after ${JOB_TIMEOUT}s; deleting it"
      kubectl -n bench logs -l job="$name" --tail=20 --prefix >&2 || true
      kubectl -n bench delete job "$name" --wait=false >/dev/null 2>&1 || true
      return 1
    fi
    sleep 10
  done
}

fetch() { # fetch <dest>: download a step's results to $WORK/<dest>
  mkdir -p "$WORK/$1"
  aws s3 cp --recursive --only-show-errors "s3://$RESULTS_BUCKET/$PREFIX/$1/" "$WORK/$1/"
}

put_json() { # put_json <s3 key under the batch> < json
  aws s3 cp --only-show-errors --content-type application/json - "s3://$RESULTS_BUCKET/$PREFIX/$1"
}

# client_load <job> <start epoch> <end epoch> <merged report.json>: did the load generator keep up (WORKLOAD.md §3.1)?
# A run whose load generator ran short of CPU measures the load generator, not the system. But once a system falls
# behind, a synchronous load generator holds every unanswered request open and retries each on a new connection, so it
# can saturate as a consequence. So only the time before the system fell behind counts. Sources:
#   CPU          the highest 1-min CPU of any of the Job's pods (Prometheus), against its node's cores: over the whole
#                run, and up to the second the system fell behind
#   send lag     how late requests' first attempts started after their scheduled time: p99 and max per phase (merged
#                report.json), and the largest per second (merged intervals.csv)
#   behind_at    the first of LG_BEHIND_RUN_S seconds in a row in which the system completed fewer than
#                LG_BEHIND_SHARE of the offered rate, after the run's first LG_SKIP_S seconds (merged intervals.csv)
# The rule is client-check.jq's verdict. saturated: if the system
# never fell behind, CPU above LG_CPU_SHARE of the node or a p99 send lag above LG_SEND_LAG_MS over the whole run; if
# it did, CPU above LG_CPU_SHARE up to that second, or a send lag above LG_SEND_LAG_MS in each of LG_BEHIND_RUN_S
# seconds in a row starting at or before it. saturated_anytime keeps the whole-run rule. Flagged in evaluation.json
# and logged; the run's pass/fail is left as measured. null where a source is missing.
LG_CPU_SHARE="${LG_CPU_SHARE:-0.8}"
LG_SEND_LAG_MS="${LG_SEND_LAG_MS:-100}"
LG_BEHIND_SHARE="${LG_BEHIND_SHARE:-0.8}"
LG_BEHIND_RUN_S="${LG_BEHIND_RUN_S:-5}"
LG_SKIP_S="${LG_SKIP_S:-10}"
lg_cpu_max() { # lg_cpu_max <pod prefix> <from epoch> <to epoch>: the highest 1-min CPU (cores) of any of its pods
  curl -fsS --max-time 20 "$PROM_URL/api/v1/query" --data-urlencode "time=$3" --data-urlencode \
    "query=max(max_over_time(sum by (pod) (rate(container_cpu_usage_seconds_total{namespace=\"bench\",pod=~\"$1-.*\",container!=\"\",container!=\"POD\"}[1m]))[$(($3 - $2 + 60))s:15s]))" 2>/dev/null |
    jq -r '.data.result[0].value[1] // empty' 2>/dev/null || true
}
client_load() {
  local job="${1%%-*}-$STACK-${1#*-}" t0="$2" t1="$3" report="$4" intervals onsets behind=null lag=null cpu cpub="" cores
  intervals="$(dirname "$report")/intervals.csv"
  if [ -s "$intervals" ]; then
    onsets="$(jq -rn -L "$HERE" --rawfile csv "$intervals" --slurpfile r "$report" \
      --argjson share "$LG_BEHIND_SHARE" --argjson n "$LG_BEHIND_RUN_S" --argjson skip "$LG_SKIP_S" --argjson lag "$LG_SEND_LAG_MS" '
      include "client-check";
      ($csv | split("\n") | map(select(length > 0) | split(","))) as $t
      | {header: $t[0], rows: $t[1:], phases: $r[0].phases} | series
      | "\(behind_at($share; $n; $skip) // "null") \(lag_onset($lag; $n) // "null")"' 2>/dev/null || echo "null null")"
    read -r behind lag <<<"$onsets"
  fi
  cpu="$(lg_cpu_max "$job" "$t0" "$t1")"
  [ "$behind" != null ] && cpub="$(lg_cpu_max "$job" "$t0" "$behind")"
  cores="$(kubectl get nodes -l "bench/pool=loadgen-$STACK" -o jsonpath='{.items[0].status.capacity.cpu}' 2>/dev/null || true)"
  jq -n -L "$HERE" --arg cpu "$cpu" --arg cpub "$cpub" --arg cores "$cores" --argjson behind "$behind" --argjson lagon "$lag" \
    --argjson share "$LG_CPU_SHARE" --argjson lag "$LG_SEND_LAG_MS" --slurpfile r "$report" '
    include "client-check";
    {cpu_all: $cpu, cpu_before: $cpub, cores: $cores, send_lag: [$r[0].phases[]?.send_lag // empty],
     behind_at: $behind, lag_onset: $lagon} | verdict($share; $lag)'
}

# Totals of the measured phases over all instances, plus pass/fail of the max-search criteria.
evaluate() { # evaluate <dest>
  jq -s --argjson p99 "$P99_LIMIT_MS" --argjson share "$MIN_OK_SHARE" "$PASS_JQ"'
    [.[].phases[] | select(.measured)] as $m
    | {
        instances: length,
        offered_rate: ([$m[].offered_rate] | add),
        scheduled: ([$m[].scheduled] | add), ok: ([$m[].ok] | add), failed: ([$m[].failed] | add),
        dropped: ([$m[].dropped] | add), retries: ([$m[].retries] | add),
        throughput: ([$m[].throughput] | add),
        unfinished: ([.[].unfinished] | add),
        ok_all_phases: ([.[].phases[].ok] | add),
        p50_ms_max: ([$m[].latency.p50_ms] | max), p99_ms_max: ([$m[].latency.p99_ms] | max),
        failures: ([$m[].failures_by_cause | to_entries[]] | group_by(.key) | map({(.[0].key): (map(.value) | add)}) | add // {})
      }
    | .p99_limit_ms = $p99 | .pass = passes($p99; $share)
  ' "$WORK/$1"/i*/summary.json
}

# Sum of bench_step_executions_total over the stack's app pods (scraped directly: exact, no extrapolation).
step_total() {
  kubectl -n "$APP_NS" get pods -l "bench/app=$SYSTEM" -o json |
    jq -r '.items[] | select(.status.phase == "Running") | .status.podIP' |
    while read -r ip; do curl -fsS --max-time 10 "http://$ip:9464/metrics" | awk '/^bench_step_executions_total/ {s += $NF} END {print s + 0}'; done |
    awk '{s += $1} END {printf "%d\n", s}'
}

run_manifest() { # run_manifest <workload> <run> <extra json>
  jq -n --arg system "$SYSTEM" --arg stack "$STACK" --arg profile "$PROFILE" --arg mode "$MODE" --arg batch "$BATCH_ID" \
    --arg workload "$1" --arg run "$2" --arg harness "$HARNESS_IMAGE" \
    --arg system_config "$(bash "$SYSTEM_SH" render 2>/dev/null || true)" \
    --arg target_args "$TARGET_ARGS" --argjson naming "$WORKLOAD_NAMING" \
    --argjson extra "$3" \
    --argjson nodes "$(kubectl get nodes -o json | jq --arg stack "$STACK" '[.items[]
        | select(.metadata.labels["bench/stack"] == $stack or .metadata.labels["bench/pool"] == "infra")
        | {name: .metadata.name, pool: .metadata.labels["bench/pool"],
        zone: .metadata.labels["topology.kubernetes.io/zone"], instance_type: .metadata.labels["node.kubernetes.io/instance-type"],
        kubelet: .status.nodeInfo.kubeletVersion, os: .status.nodeInfo.osImage, kernel: .status.nodeInfo.kernelVersion}]')" \
    --argjson images "$(kubectl get pods -A -o json | jq --arg s "$SERVER_NS" --arg a "$APP_NS" --arg sys "$SYSTEM" '[.items[]
        | select(.metadata.namespace == $s or .metadata.namespace == $a or ($sys == "restate" and .metadata.namespace == "restate-operator"))
        | (.spec.containers[] | .image)] | unique')" \
    --argjson app_env "$(kubectl -n "$APP_NS" get pods -o json | jq '[.items[] | .spec.containers[].env[]? | select(.value != null) | "\(.name)=\(.value)"] | unique')" \
    '{system: $system, stack: $stack, profile: $profile, mode: $mode, batch: $batch, workload: $workload, run: $run,
      harness_image: $harness, images: $images, app_env: $app_env, nodes: $nodes, system_config: $system_config,
      target_args: $target_args, workload_naming: $naming} + $extra'
}

# --- one run ---------------------------------------------------------------------------------

# server_cores: CPU cores used by the server tier's containers (namespace $SERVER_NS), averaged over the
# last minute; empty if Prometheus can't be read
server_cores() {
  curl -fsS --max-time 10 "$PROM_URL/api/v1/query" \
    --data-urlencode "query=sum(rate(container_cpu_usage_seconds_total{namespace=\"$SERVER_NS\",container!=\"\",container!=\"POD\"}[1m]))" 2>/dev/null |
    jq -r '.data.result[0].value[1] // empty | tonumber | . * 100 | round / 100' 2>/dev/null || true
}

measure_idle() { # measure_idle: the server tier's CPU 2 min after a reset, the reference of quiet()
  sleep 120
  IDLE_CORES="$(server_cores)"
  log "server tier idle: ${IDLE_CORES:-unknown} cores"
}

# quiet <label>: wait until the server tier's CPU is back near IDLE_CORES (QUIET_* above). Background
# work that queue checks can't see shows up here: compaction after the preload, Temporal's sticky
# queues and visibility tasks. Prints a JSON record of the wait.
quiet() {
  local label="$1" start=$SECONDS limit c n=0 reached=false
  if [ -z "$IDLE_CORES" ] || [ -z "$(server_cores)" ]; then
    log "quiet ($label): no CPU reading from Prometheus; waiting a fixed $((QUIET_FALLBACK / 60)) min"
    sleep "$QUIET_FALLBACK"
    jq -n --arg l "$label" --argjson w "$QUIET_FALLBACK" '{check: $l, method: "fixed wait", waited_s: $w}'
    return
  fi
  limit="$(awk -v i="$IDLE_CORES" -v a="$QUIET_SLACK_CORES" -v s="$QUIET_SLACK_SHARE" 'BEGIN { x = i * s; if (x < a) x = a; printf "%.2f", i + x }')"
  while [ $((SECONDS - start)) -lt "$QUIET_MAX" ]; do
    c="$(server_cores)"
    if [ -n "$c" ] && awk -v c="$c" -v l="$limit" 'BEGIN { exit !(c <= l) }'; then n=$((n + 1)); else n=0; fi
    if [ "$n" -ge "$QUIET_READINGS" ]; then reached=true; break; fi
    [ $(((SECONDS - start) % 120)) -lt 15 ] && log "quiet ($label): server tier at ${c:-unknown} cores, waiting for <= $limit"
    sleep 15
  done
  if [ "$reached" = true ]; then
    log "quiet ($label): server tier at $c cores (idle $IDLE_CORES) after $((SECONDS - start)) s"
  else
    log "quiet ($label): server tier still at ${c:-unknown} cores after $((QUIET_MAX / 60)) min (limit $limit); continuing"
  fi
  jq -n --arg l "$label" --argjson idle "$IDLE_CORES" --argjson limit "$limit" --arg last "${c:-}" \
    --argjson w "$((SECONDS - start))" --argjson ok "$reached" \
    '{check: $l, method: "server CPU", idle_cores: $idle, limit_cores: $limit, last_cores: ($last | tonumber? // null), waited_s: $w, reached: $ok}'
}

prepare() { # prepare <workload> <run> <a1 entities>: reset the system, then preload / set up
  local w="$1" run="$2" entities="$3"
  log "== $w/$run: reset ($(layout_of "$w") layout)"
  standby_taint on # S4's standby nodes (if any) hold none of the system's pods outside an S4 join
  bash "$SYSTEM_SH" reset "$(layout_of "$w")" "$w" >&2
  rm -f "$WORK/settle.json"
  # the quiet check's reference, for runs that use it (A1 preload, max-search settles)
  if [ "$w" = a1 ] || [ "$run" = max ]; then measure_idle; fi
  if [ "$w" = a1 ]; then
    lg_job "pre-$w-$run" "$INSTANCES" "$w/$run/preload" \
      "preload --system $SYSTEM $TARGET_ARGS --entities $entities --part \$JOB_COMPLETION_INDEX/$INSTANCES --run-id $BATCH_ID-$w-$run-pre"
    # The system has processed the preload (Temporal: the entity workflows' first tasks), not just
    # accepted it, and the work it left behind is done: the same quiet check for every system.
    local t=$SECONDS
    bash "$SYSTEM_SH" preloaded >&2
    quiet preload | jq --argjson p "$((SECONDS - t))" '{preload_settle: (. + {after_preload_job_s: $p})}' >"$WORK/settle.json"
  fi
}

# step <workload> <run> <step name> <total rate> <warmup> <duration> <drain> <entities> [extra loadgen args]
step() {
  local w="$1" run="$2" name="$3" rate="$4" warmup="$5" duration="$6" drain="$7" entities="$8" extra="${9:-}"
  local dest="$w/$run/$name" before after
  before="$(step_total)"
  local t0 e0
  t0="$(date -u +%FT%TZ)"
  e0="$(date +%s)"
  lg_job "lg-$w-$run-$name" "$INSTANCES" "$dest" \
    "run --system $SYSTEM --workload $w $TARGET_ARGS --run-id $BATCH_ID-$w-$run-$name --seed 1 --rate $(per_instance "$rate") --warmup $warmup --duration $duration --drain $drain --entities $entities $extra" || true
  after="$(step_total)"
  fetch "$dest"
  local ev merged='{}'
  ev="$(evaluate "$dest")"
  # Merged latency over all instances (exact: loadgen report merges the full histograms)
  if loadgen report --out "$WORK/$dest/merged" "$WORK/$dest"/i* >/dev/null 2>&1; then
    aws s3 cp --recursive --only-show-errors "$WORK/$dest/merged/" "s3://$RESULTS_BUCKET/$PREFIX/$dest/merged/"
    merged="$(jq -c '[.phases[] | select(.measured)][0] // {} | {latency: ((.latency // null) | if . then del(.hdr) else . end),
        latency_by_class: ((.latency_by_class // null) | if . then map_values(del(.hdr)) else . end)}' "$WORK/$dest/merged/report.json")"
  else
    log "$dest: loadgen report failed; no merged latency"
  fi
  ev="$(echo "$ev" | jq --argjson m "$merged" '. + $m')"
  ev="$(echo "$ev" | jq --argjson c "$(client_load "lg-$w-$run-$name" "$e0" "$(date +%s)" "$WORK/$dest/merged/report.json" 2>/dev/null || echo null)" '. + {loadgen: $c}')"
  [ "$(echo "$ev" | jq '.loadgen.saturated')" = true ] && log "$dest: LOAD GENERATOR SATURATED $(echo "$ev" | jq -c .loadgen)"
  local n expected
  n="$(steps_per_request "$w")"
  expected="$(echo "$ev" | jq --argjson n "$n" '.ok_all_phases * $n')"
  ev="$(echo "$ev" | jq --arg t0 "$t0" --arg t1 "$(date -u +%FT%TZ)" --argjson exec "$((after - before))" --argjson expected "$expected" \
    '. + {started: $t0, ended: $t1, step_executions: $exec, step_executions_expected: $expected,
          steps_match: ($exec == $expected)}')"
  echo "$ev" | put_json "$dest/evaluation.json"
  log "$dest: $(echo "$ev" | jq -c '{offered_rate, throughput, ok, failed, dropped, unfinished, p50_ms_max, p99_ms_max, p99_ms: .latency.p99_ms, steps_match, pass}')"
  echo "$ev"
}

a1_verify() { # a1_verify <run>: check the counters against the acks of every step of this run
  local run="$1"
  # after an overloaded step the system may still be recovering; read the counters once it has no queued work
  bash "$SYSTEM_SH" idle >&2 || true
  lg_job "verify-a1-$run" 1 "a1/$run/verify" "verify --system $SYSTEM $TARGET_ARGS --acks \$ACKS" \
    "aws s3 cp --recursive --only-show-errors --exclude '*' --include '*a1-acks.csv' s3://$RESULTS_BUCKET/$PREFIX/a1/$run/ /in/ && ACKS=\$(find /in -name a1-acks.csv | paste -sd, -)" ||
    log "A1 verify FAILED for $run"
}

# Workload IDs (WORKLOAD.md §1). This batch writes "workload_naming": 2 into batch.json and every run.json. A batch
# with naming 1 stores the same workloads under other directory names; it has a NAMING.json that maps them, and its
# batch.json has no workload_naming (../README.md, "Workload IDs in stored results").
WORKLOAD_NAMING=2
batch_naming() { # batch_naming <batch prefix>: 2 if the batch uses the current workload IDs, 1 if the earlier ones
  local j
  [ "$1" = "$PREFIX" ] && { echo "$WORKLOAD_NAMING"; return; }
  if j="$(aws s3 cp --only-show-errors "s3://$RESULTS_BUCKET/$1/batch.json" - 2>/dev/null)" && [ -n "$j" ]; then
    echo "$j" | jq -r '.workload_naming // 1'
  elif aws s3 ls "s3://$RESULTS_BUCKET/$1/NAMING.json" >/dev/null 2>&1; then echo 1; else echo "$WORKLOAD_NAMING"; fi
}
batch_dir() { # batch_dir <batch prefix> <workload>: the workload's directory in that batch
  if [ "$(batch_naming "$1")" -ge 2 ]; then echo "$2"; return; fi
  case "$2" in w1a) echo w1 ;; w1b) echo w2 ;; w2a) echo w1b ;; w3b) echo w3c ;; w4) echo w3b ;; a1) echo w4 ;; *) echo "$2" ;; esac
}

# search_limit <workload>: the p99 limit of the workload's max search, from max.json of batch MAX_FROM or of this
# batch; the floor if no search has run yet (a low point before its search: rejudge corrects it afterwards)
search_limit() {
  local src="$PREFIX" l
  [ -n "${MAX_FROM:-}" ] && src="$STACK/$PROFILE/$MODE/$MAX_FROM"
  l="$(aws s3 cp --only-show-errors "s3://$RESULTS_BUCKET/$src/$(batch_dir "$src" "$1")/max/max.json" - 2>/dev/null | jq -r '.p99_limit_ms // empty' 2>/dev/null || true)"
  echo "${l:-$P99_FLOOR_MS}"
}

# rejudge <dest>: judge a run of this batch again with P99_LIMIT_MS (WORKLOAD.md §3.2); nothing if the run doesn't exist
rejudge() {
  local ev
  ev="$(aws s3 cp --only-show-errors "s3://$RESULTS_BUCKET/$PREFIX/$1/evaluation.json" - 2>/dev/null)" || return 0
  [ -n "$ev" ] || return 0
  ev="$(echo "$ev" | jq --argjson p99 "$P99_LIMIT_MS" --argjson share "$MIN_OK_SHARE" "$PASS_JQ"'
    .p99_limit_ms = $p99 | .pass = passes($p99; $share)')"
  echo "$ev" | put_json "$1/evaluation.json"
  log "$1: judged again with the search's p99 limit of $P99_LIMIT_MS ms: pass $(echo "$ev" | jq .pass)"
}

latency_run() { # latency_run <workload> <run> <total rate>
  local w="$1" run="$2" rate="$3" entities=1000000
  P99_LIMIT_MS="$(search_limit "$w")" # judged with the workload's search limit (this run's subshell only)
  prepare "$w" "$run" "$entities"
  run_manifest "$w" "$run" "$(jq -n --argjson r "$rate" --argjson l "$P99_LIMIT_MS" '{rate: $r, warmup: "60s", duration: "300s", p99_limit_ms: $l}' | settle_info)" | put_json "$w/$run/run.json"
  step "$w" "$run" main "$rate" 60s 300s 5m "$entities" >/dev/null
  [ "$w" = a1 ] && a1_verify "$run"
  return 0
}

settle_info() { # stdin: a run's extra manifest JSON; adds the preload's quiet check, if one ran
  if [ -s "$WORK/settle.json" ]; then jq --slurpfile s "$WORK/settle.json" '. + $s[0]'; else cat; fi
}

settle() { # settle: wait until the app pods' step counter has not moved for 60 s (backlog of an overloaded step done), at most 15 min
  local a b i=0 still=0
  b="$(step_total)"
  while [ "$i" -lt 60 ]; do
    sleep 15
    a="$b"
    b="$(step_total)"
    if [ "$a" = "$b" ]; then still=$((still + 1)); else still=0; fi
    [ "$still" -ge 4 ] && break
    i=$((i + 1))
  done
  [ "$still" -ge 4 ] || log "settle: step counter still moving after 15 min"
  # A1 executes no steps, and queued work may not show in the counter: also wait for the system's own idle signal
  bash "$SYSTEM_SH" idle >&2 || true
  # ... and for work that neither shows: Temporal's sticky queues, compaction (the same check for every system)
  quiet settle >>"$WORK/settles.ndjson"
}

# search_step <workload> <run> <phase> <name> <rate> <entities> [measured s]: one max-search step, 30 s warmup and
# RAMP_S (or the given seconds) measured, appended to steps.ndjson with its phase (up, down, confirm, bisect, extend)
# and length; prints that line
search_step() {
  local ev d="${7:-$RAMP_S}"
  ev="$(step "$1" "$2" "$4" "$5" 30s "${d}s" 60s "$6")"
  echo "$ev" | jq -c --arg phase "$3" --arg name "$4" --argjson rate "$5" --argjson d "$d" '{phase: $phase, name: $name, rate: $rate, measured_s: $d} + .' |
    tee -a "$WORK/steps.ndjson"
}

# within_ceiling <step json>: the extension goes on after this step: p99 ≤ P99_CEILING_MS and at most 1% of
# the scheduled requests lost (failed, dropped or unfinished)
within_ceiling() {
  echo "$1" | jq -e --argjson c "$P99_CEILING_MS" --argjson s "$MIN_OK_SHARE" \
    '.scheduled > 0 and .ok >= $s * .scheduled and (.p99_ms_max // 1e18) <= $c' >/dev/null
}

max_start() { # max_start <workload>: the first step's rate from MAX_START
  case "$MAX_START" in
    *=*) local kv
      for kv in $MAX_START; do [ "${kv%%=*}" = "$1" ] && { echo "${kv#*=}"; return; }; done
      echo 500 ;;
    *) echo "$MAX_START" ;;
  esac
}

max_run() { # max_run <workload>; prints the max rate (0 if no held step passes)
  local w="$1" run=max entities=1000000 rate last=0 k=0 c=0 ev mid lo=0 hi
  local passed=() failed=() held_passed=() held_failed=()
  rate="$(max_start "$w")"
  prepare "$w" "$run" "$entities"
  : >"$WORK/settles.ndjson"
  : >"$WORK/steps.ndjson"
  run_manifest "$w" "$run" "$(jq -n --argjson s "$rate" --argjson f "$MAX_FACTOR" --argjson b "$MAX_BISECT" \
    --argjson rr "$REF_RATE" --argjson fl "$P99_FLOOR_MS" --argjson lf "$LIMIT_FACTOR" --argjson c "$P99_CEILING_MS" --argjson e "$EXT_FACTOR" \
    --argjson h "$MAX_HOLD" --argjson rs "$RAMP_S" \
    '{search: {start: $s, factor: $f, bisect: $b, ramp: {warmup: "30s", duration: "\($rs)s"},
               confirm_and_bisect: {warmup: "30s", duration: "\($h)s"},
               p99_limit_rule: {reference_rate: $rr, floor_ms: $fl, factor_of_reference_p50: $lf}},
      extension: {factor: $e, p99_ceiling_ms: $c, warmup: "30s", duration: "\($rs)s"}}' | settle_info)" | put_json "$w/$run/run.json"
  # Reference step: the p50 at REF_RATE, with no load to speak of, sets this search's p99 limit
  local ref ref_p50
  ref="$(step "$w" "$run" "ref-$REF_RATE" "$REF_RATE" 30s 60s 60s "$entities")"
  echo "$ref" | jq -c --argjson rate "$REF_RATE" '{phase: "reference", name: "ref-\($rate)", rate: $rate} + .' >"$WORK/ref.json"
  ref_p50="$(echo "$ref" | jq '.latency.p50_ms // .p50_ms_max // 0')"
  P99_LIMIT_MS="$(awk -v p="$ref_p50" -v f="$LIMIT_FACTOR" -v fl="$P99_FLOOR_MS" 'BEGIN { l = p * f; if (l < fl) l = fl; printf "%d", l + 0.5 }')"
  log "$w: reference p50 at $REF_RATE/s = $ref_p50 ms (pass: $(echo "$ref" | jq .pass)); p99 limit = $P99_LIMIT_MS ms"
  while [ "$k" -lt "$MAX_STEPS" ]; do
    ev="$(search_step "$w" "$run" up "$(printf 's%02d-%d' "$k" "$rate")" "$rate" "$entities")"
    if [ "$(echo "$ev" | jq -r .pass)" != true ]; then failed+=("$rate"); break; fi
    passed+=("$rate")
    last="$rate"
    rate="$(awk -v r="$rate" -v f="$MAX_FACTOR" 'BEGIN { printf "%d", r * f + 0.5 }')"
    k=$((k + 1))
  done
  hi="$rate"
  if [ "$last" = 0 ] && [ "$MAX_BISECT" -gt 0 ]; then # the first step failed: step down until one passes
    while [ "$k" -lt "$MAX_STEPS" ]; do
      rate="$(awk -v r="$rate" -v f="$MAX_FACTOR" 'BEGIN { printf "%d", r / f + 0.5 }')"
      [ "$rate" -lt 10 ] && break
      k=$((k + 1))
      settle
      ev="$(search_step "$w" "$run" down "$(printf 's%02d-%d' "$k" "$rate")" "$rate" "$entities")"
      if [ "$(echo "$ev" | jq -r .pass)" = true ]; then passed+=("$rate"); last="$rate"; break; fi
      failed+=("$rate")
      hi="$rate"
    done
  fi
  local stepup_max="$last"
  # Confirm (WORKLOAD.md §3.3: the max holds for 10 min): hold the highest passing ramp rate for MAX_HOLD. If it
  # fails, step down ×1/MAX_FACTOR with held steps until one holds. A held step that fails below a rate that passed
  # 60 s stays a failed step; only held steps make the max.
  if [ "$last" -gt 0 ]; then
    rate="$last"
    while [ "$k" -lt "$MAX_STEPS" ]; do
      settle
      ev="$(search_step "$w" "$run" confirm "$(printf 'c%d-%d' "$c" "$rate")" "$rate" "$entities" "$MAX_HOLD")"
      k=$((k + 1))
      c=$((c + 1))
      if [ "$(echo "$ev" | jq -r .pass)" = true ]; then lo="$rate"; passed+=("$rate"); held_passed+=("$rate"); break; fi
      failed+=("$rate")
      held_failed+=("$rate")
      hi="$rate"
      rate="$(awk -v r="$rate" -v f="$MAX_FACTOR" 'BEGIN { printf "%d", r / f + 0.5 }')"
      [ "$rate" -lt 10 ] && break
    done
  fi
  # Bisection between the highest held pass and the lowest failing rate, in held steps
  if [ "$lo" -gt 0 ]; then
    for ((i = 1; i <= MAX_BISECT; i++)); do
      mid=$(((lo + hi + 1) / 2))
      { [ "$mid" -le "$lo" ] || [ "$mid" -ge "$hi" ]; } && break
      settle
      ev="$(search_step "$w" "$run" bisect "$(printf 'b%d-%d' "$i" "$mid")" "$mid" "$entities" "$MAX_HOLD")"
      if [ "$(echo "$ev" | jq -r .pass)" = true ]; then
        lo="$mid"; passed+=("$mid"); held_passed+=("$mid")
      else
        hi="$mid"; failed+=("$mid"); held_failed+=("$mid")
      fi
    done
  fi
  last="$lo"
  # Extension (WORKLOAD.md §3.3): the max is settled; keep stepping up from the highest rate measured so
  # far, so the recorded steps also cover latency spikes above the max, up to a p99 of P99_CEILING_MS.
  local top j=0 next stop="ceiling or more than 1% lost"
  top="$(jq -s -c 'max_by(.rate)' "$WORK/steps.ndjson")"
  while within_ceiling "$top"; do
    if [ "$j" -ge "$EXT_MAX_STEPS" ]; then stop="step limit ($EXT_MAX_STEPS)"; break; fi
    next="$(awk -v r="$(echo "$top" | jq .rate)" -v f="$EXT_FACTOR" 'BEGIN { printf "%d", r * f + 0.5 }')"
    j=$((j + 1))
    settle
    top="$(search_step "$w" "$run" extend "$(printf 'e%d-%d' "$j" "$next")" "$next" "$entities")"
  done
  log "$w: extension: $j steps, up to $(echo "$top" | jq .rate)/s (p99 $(echo "$top" | jq '.p99_ms_max') ms; stopped: $stop)"
  [ "$w" = a1 ] && a1_verify "$run"
  jq -n --argjson max "$last" --argjson first_fail "$hi" --argjson stepup "$stepup_max" --argjson hold "$MAX_HOLD" \
    --argjson passed "$(printf '%s\n' "${passed[@]}" | jq -s .)" --argjson failed "$(printf '%s\n' "${failed[@]}" | jq -s .)" \
    --argjson hpassed "$(printf '%s\n' "${held_passed[@]}" | jq -s .)" --argjson hfailed "$(printf '%s\n' "${held_failed[@]}" | jq -s .)" \
    --slurpfile settles "$WORK/settles.ndjson" --slurpfile steps "$WORK/steps.ndjson" \
    --argjson limit "$P99_LIMIT_MS" --argjson ceiling "$P99_CEILING_MS" --argjson ef "$EXT_FACTOR" --argjson ext "$j" --arg stop "$stop" \
    --argjson limits "$(echo "$P99_LIMITS_REPORTED $P99_LIMIT_MS" | jq -R 'split(" ") | map(tonumber) | unique')" --argjson share "$MIN_OK_SHARE" \
    --slurpfile ref "$WORK/ref.json" --argjson rr "$REF_RATE" --argjson fl "$P99_FLOOR_MS" --argjson lf "$LIMIT_FACTOR" "$PASS_JQ"'
    # the max under $l, from the held steps only (the max holds for 10 min): the highest held rate that passes under
    # $l below the lowest held rate that fails under it; coarser than the search, and at most the highest held rate
    [$steps[] | select(.measured_s == $hold)] as $held
    | def max_at($l): ([$held[] | select(passes($l; $share) | not) | .rate] | min) as $ff
      | [$held[] | select(passes($l; $share) and ($ff == null or .rate < $ff)) | .rate] | max // 0;
    {max_rate: $max, p99_limit_ms: $limit, hold_s: $hold, held_passed_rates: $hpassed, held_failed_rates: $hfailed,
     p99_limit_rule: {reference_rate: $rr, floor_ms: $fl, factor_of_reference_p50: $lf},
     reference: ($ref[0] | {rate, offered_rate, throughput, scheduled, ok, failed, dropped, unfinished, p50_ms_max, p99_ms_max, latency, latency_by_class, pass}),
     first_failing_rate: $first_fail, step_up_max_rate: $stepup,
     passed_rates: $passed, failed_rates: $failed,
     extension: {factor: $ef, p99_ceiling_ms: $ceiling, steps: $ext, stopped: $stop},
     max_rate_by_p99_limit_ms: ($limits | map({(tostring): max_at(.)}) | add),
     steps: [$steps[] | {phase, name, rate, measured_s, offered_rate, throughput, scheduled, ok, failed, dropped, unfinished, failures,
                         p50_ms_max, p99_ms_max, latency, latency_by_class, pass, steps_match, started, ended}],
     settles: $settles}' | put_json "$w/$run/max.json"
  log "$w: max = $last/s held ${MAX_HOLD}s at p99 <= $P99_LIMIT_MS ms (lowest failing rate: $hi/s; ramp max $stepup_max/s)"
  # A low point of this batch ran before the search, with the floor as its limit: judge it again with this limit
  rejudge "$w/low/main"
  echo "$last"
}

atmax_run() { # atmax_run <workload>: one step held at the max rate that batch $MAX_FROM found, without a search
  local w="$1" run=atmax entities=1000000 max
  P99_LIMIT_MS="$(search_limit "$w")"
  max="$(aws s3 cp --only-show-errors "s3://$RESULTS_BUCKET/$STACK/$PROFILE/$MODE/${MAX_FROM:?MAX_FROM}/$(batch_dir "$STACK/$PROFILE/$MODE/$MAX_FROM" "$w")/max/max.json" - 2>/dev/null | jq -r '.max_rate // 0' || echo 0)"
  if [ "${max:-0}" -le 0 ]; then log "$w: no max rate in batch $MAX_FROM"; return 1; fi
  prepare "$w" "$run" "$entities"
  run_manifest "$w" "$run" "$(jq -n --argjson r "$max" --arg from "$MAX_FROM" --argjson h "$MAX_HOLD" --argjson l "$P99_LIMIT_MS" '{rate: $r, max_from_batch: $from, warmup: "30s", duration: "\($h)s", p99_limit_ms: $l}' | settle_info)" | put_json "$w/$run/run.json"
  step "$w" "$run" "max-$max" "$max" 30s "${MAX_HOLD}s" 60s "$entities" >/dev/null
  [ "$w" = a1 ] && a1_verify "$run"
  return 0
}

smoke() { # smoke <workload>
  local w="$1" entities=10000
  prepare "$w" smoke "$entities"
  step "$w" smoke main 100 10s 30s 2m "$entities" >/dev/null
  [ "$w" = a1 ] && a1_verify smoke
  return 0
}

# --- load-shape and failover tests (WORKLOAD.md §8–§12) ------------------------------------------
# POINTS s2 s3 f1a f1b f2a f2b. Each is one run of one workload from a reset system, at shares of the max that
# batch MAX_FROM found for the same stack, profile and mode, in one load generator Job with several measured
# phases (loadgen --rate <list> --durations <list>), 60 s warmup at the first rate, a drain (5 min; asynchronous
# runs: the submission deadline plus 1 min) and the per-request log. Faults are timed from the first measured phase's start, which the load generators print
# (PHASE lines). evaluation.json lists every measured phase, merged over the instances, with the max-search
# pass criteria under the max search's own p99 limit. SF_TIME_SCALE (default 1) shortens every length and
# fault time by that factor, to test the mechanics; such runs aren't results.
SF_TIME_SCALE="${SF_TIME_SCALE:-1}"
SF_MAX_INFLIGHT=200000 # S3: raised so that it doesn't bind (WORKLOAD.md §3.4); at most about 6.5 GiB per instance
SF_DRAIN_S=300         # the load generator's drain; async_mode raises it
SF_COLLECT_S=0         # async: how long collection may go on after the last scheduled request (async_mode)
F2_ZONE_ID="${F2_ZONE_ID:-use1-az1}" # F2 and F1b: the zone of the server node(s) taken down and of the app node killed
FAULT_YAML="$HERE/../fault/fault-agent.yaml"
AGENT_FAULT_DIR=/bench/setup/fault # the fault scripts inside the agent pods (the harness image)
SF_BASELINE_S=0                    # the current run's baseline (its first measured phase), in seconds

max_json() { # max_json <w>: max.json of batch MAX_FROM for workload w ({} if there is none)
  local src="$STACK/$PROFILE/$MODE/${MAX_FROM:?MAX_FROM: the batch whose maxes the S and F runs use}"
  aws s3 cp --only-show-errors "s3://$RESULTS_BUCKET/$src/$(batch_dir "$src" "$1")/max/max.json" - 2>/dev/null || echo '{}'
}
pct_of() { awk -v m="$1" -v p="$2" 'BEGIN { printf "%d", m * p / 100 + 0.5 }'; }
scaled() { awk -v s="$1" -v f="$SF_TIME_SCALE" 'BEGIN { x = s * f; if (x < 10) x = 10; printf "%d", x + 0.5 }'; } # scaled <seconds>
per_instance_list() { local r out=""; for r in ${1//,/ }; do out="$out${out:+,}$(per_instance "$r")"; done; echo "$out"; }
job_of() { echo "${1%%-*}-$STACK-${1#*-}"; } # the Job name lg_job gives <name>
sleep_until() { sleep "$(awk -v t="$1" -v n="$(date +%s.%N)" 'BEGIN { d = t - n; if (d < 0) d = 0; printf "%.3f", d }')"; }
plus() { awk -v a="$1" -v b="$2" 'BEGIN { printf "%.3f", a + b }'; }
node_zone() { kubectl get node "$1" -o jsonpath='{.metadata.labels.topology\.k8s\.aws/zone-id}'; }

# measured_start <job> <not before, epoch s>: when the Job's first measured phase started (epoch s, the earliest
# instance), from the load generators' PHASE lines; waits up to 15 min for them
measured_start() {
  local job="$1" after="$2" i t
  for ((i = 0; i < 180; i++)); do
    t="$(kubectl -n bench logs -l "job=$job" --tail=-1 --max-log-requests=10 2>/dev/null |
      awk '$1 == "PHASE" && $3 == "measured" { for (k = 4; k <= NF; k++) if ($k ~ /^t=/) print substr($k, 3) }' |
      while read -r ts; do date -u -d "$ts" +%s.%N; done | awk -v a="$after" '$1 > a' | sort -n | head -1)"
    if [ -n "$t" ]; then echo "$t"; return 0; fi
    sleep 5
  done
  return 1
}

# Step executions from the app pods' crash-proof counters (STEP_COUNTER_DIR, one file per process): F1 kills
# processes, whose Prometheus counters die with them.
step_files_total() {
  local p
  for p in $(kubectl -n "$APP_NS" get pods -l "bench/app=$SYSTEM" -o jsonpath='{.items[*].metadata.name}'); do
    kubectl -n "$APP_NS" exec "$p" -c app -- sh -c 'for f in /counters/*; do [ -f "$f" ] && { cat "$f"; echo; }; done; true'
  done | awk '{s += $1} END {printf "%d\n", s}'
}
count_steps() { if [ -n "${STEP_COUNTER_DIR:-}" ]; then step_files_total; else step_total; fi; }

# shape_step <workload> <run> <total rates, comma-separated> <durations in s, comma-separated> [extra loadgen args]
shape_step() {
  local w="$1" run="$2" rates="$3" durs="$4" extra="${5:-}" dest="$1/$2/main" before after t0 ev total=0 d warm
  for d in ${durs//,/ }; do total=$((total + d)); done
  warm="$(scaled 60)"
  before="$(count_steps)"
  t0="$(date -u +%FT%TZ)"
  local e0
  e0="$(date +%s)"
  JOB_TIMEOUT=$((total + warm + SF_DRAIN_S + SF_COLLECT_S + 1800)) lg_job "lg-$w-$run-main" "$INSTANCES" "$dest" \
    "run --system $SYSTEM --workload $w $TARGET_ARGS --run-id $BATCH_ID-$w-$run --seed 1 --rate $(per_instance_list "$rates") --durations $(echo "$durs" | sed 's/\([0-9][0-9]*\)/\1s/g') --warmup ${warm}s --drain ${SF_DRAIN_S}s --entities 1000000 --request-log $extra" || true
  after="$(count_steps)"
  fetch "$dest"
  mkdir -p "$WORK/$dest/merged"
  if loadgen report --out "$WORK/$dest/merged" "$WORK/$dest"/i* >/dev/null 2>&1; then
    aws s3 cp --recursive --only-show-errors "$WORK/$dest/merged/" "s3://$RESULTS_BUCKET/$PREFIX/$dest/merged/"
  else
    log "$dest: loadgen report failed"
    echo '{"phases": [], "unfinished": null}' >"$WORK/$dest/merged/report.json"
  fi
  ev="$(jq --argjson p99 "$P99_LIMIT_MS" --argjson share "$MIN_OK_SHARE" --argjson n "$(steps_per_request "$w")" \
      --argjson exec "$((after - before))" --arg t0 "$t0" --arg t1 "$(date -u +%FT%TZ)" '
    {unfinished,
     phases: [.phases[] | select(.measured) | ([(.instance_p99_ms // {})[]] | max) as $ip99
       | {name, offered_rate, start, end, scheduled, ok, failed, dropped, retries, reattaches, throughput,
          failures: .failures_by_cause, attempt_errors: .attempt_errors_by_cause,
          latency: ((.latency // null) | if . then del(.hdr) else . end),
          latency_by_class: ((.latency_by_class // null) | if . then map_values(del(.hdr)) else . end),
          p99_ms_max: $ip99,
          pass: (.ok >= $share * .scheduled and .failed == 0 and .dropped == 0 and ($ip99 // 1e18) <= $p99)}],
     ok_all_phases: ([.phases[].ok] | add // 0)}
    | . + {p99_limit_ms: $p99, started: $t0, ended: $t1, step_executions: $exec, step_executions_expected: (.ok_all_phases * $n)}
    | .steps_match = (.step_executions == .step_executions_expected)' "$WORK/$dest/merged/report.json")"
  ev="$(echo "$ev" | jq --argjson c "$(client_load "lg-$w-$run-main" "$e0" "$(date +%s)" "$WORK/$dest/merged/report.json" 2>/dev/null || echo null)" '. + {loadgen: $c}')"
  [ "$(echo "$ev" | jq '.loadgen.saturated')" = true ] && log "$dest: LOAD GENERATOR SATURATED $(echo "$ev" | jq -c .loadgen)"
  echo "$ev" | put_json "$dest/evaluation.json"
  log "$dest: $(echo "$ev" | jq -c '{unfinished, steps_match, loadgen_saturated: .loadgen.saturated, phases: [.phases[] | {name, offered_rate, throughput, ok, failed, dropped, p99_ms: .latency.p99_ms, pass}]}')"
  echo "$ev"
}

# sf_run <workload> <run> <shares of max in %, comma-separated> <durations in s> <extra loadgen args> <manifest json> [hook]
# The hook, if given, runs in the background during the load as `hook <workload> <run> <job> <start epoch>`;
# each line it prints is a JSON record of a fault, collected in faults.json. SF_BEFORE and SF_AFTER, if set,
# name commands run after the reset and after the load.
sf_run() {
  local w="$1" run="$2" pcts="$3" durs="" extra="$5" info="$6" hook="${7:-}" mj m rates="" p d hp=""
  mj="$(max_json "$w")"
  m="$(echo "$mj" | jq -r '.max_rate // 0')"
  if [ "${m:-0}" -le 0 ]; then log "$w/$run: no max in batch $MAX_FROM; not run"; return 1; fi
  P99_LIMIT_MS="$(echo "$mj" | jq -r '.p99_limit_ms // 1000')"
  for p in ${pcts//,/ }; do rates="$rates${rates:+,}$(pct_of "$m" "$p")"; done
  for d in ${4//,/ }; do durs="$durs${durs:+,}$(scaled "$d")"; done
  SF_BASELINE_S="${durs%%,*}"
  prepare "$w" "$run" 1000000
  [ -n "${SF_BEFORE:-}" ] && $SF_BEFORE "$w" "$run"
  run_manifest "$w" "$run" "$(jq -n --argjson m "$m" --arg from "$MAX_FROM" --argjson lim "$P99_LIMIT_MS" --arg pcts "$pcts" \
      --arg rates "$rates" --arg durs "$durs" --arg extra "$extra" --argjson scale "$SF_TIME_SCALE" --argjson info "$info" --arg drain "${SF_DRAIN_S}s" \
      '{max_rate: $m, max_from_batch: $from, p99_limit_ms: $lim, shares_of_max_pct: ($pcts | split(",") | map(tonumber)),
        rates: ($rates | split(",") | map(tonumber)), durations_s: ($durs | split(",") | map(tonumber)), warmup: "60s",
        drain: $drain, extra_loadgen_args: $extra, time_scale: $scale} + $info' | settle_info)" | put_json "$w/$run/run.json"
  : >"$WORK/faults.ndjson"
  if [ -n "$hook" ]; then
    "$hook" "$w" "$run" "$(job_of "lg-$w-$run-main")" "$(date +%s)" >>"$WORK/faults.ndjson" 2>"$WORK/hook.log" &
    hp=$!
  fi
  shape_step "$w" "$run" "$rates" "$durs" "$extra" >/dev/null
  if [ -n "$hp" ]; then wait "$hp" || log "$w/$run: fault hook failed: $(tail -5 "$WORK/hook.log" | tr '\n' ' ')"; fi
  if [ -s "$WORK/faults.ndjson" ]; then jq -s . "$WORK/faults.ndjson" | put_json "$w/$run/faults.json"; fi
  [ -n "${SF_AFTER:-}" ] && $SF_AFTER "$w" "$run"
  [ "$w" = a1 ] && a1_verify "$run"
  return 0
}

# S2 (WORKLOAD.md §8): 70% of max (S2_PCT; other shares only outside standard mode) for 2 h in 8 windows of 15 min, at the
# standard retention of 1 d, so no system deletes completed executions during the run
s2_run() {
  local p="$S2_PCT"
  sf_run "$1" s2 "$p,$p,$p,$p,$p,$p,$p,$p" 900,900,900,900,900,900,900,900 "" '{"test": "S2", "retention": "standard"}'
}

# S3 (WORKLOAD.md §9): timed S34_WORKLOAD (W1b) at 30% of max for 5 min, 150% for 10 min, 30% for 15 min, submitted
# asynchronously; then the outcomes and the completion analysis from the end of the overload (the recovery always runs
# its 15 min; completions instead of latency)
s3_run() {
  async_mode
  SF_AFTER=s3_after sf_run "$1" s3 30,150,30 300,600,900 "$ASYNC_ARGS" "$(async_info S3 "$1")"
}

# --- asynchronous runs: S3, S4, F1, F2 ---------------------------------------------------------------
# S3, S4, F1 and F2 submit their requests asynchronously (loadgen --async: Restate's send path, Temporal's start
# without waiting, DBOS's start endpoint) and measure whether the system accepts the work and keeps up with it
# (WORKLOAD.md §3.5). They run a timed variant, a separate workflow in each app that returns
# its start and end times with its result (start recorded in the first step, so no extra durable write; W1b and W4
# themselves are unchanged): S3 and S4 timed W1b (S34_WORKLOAD), F1 and F2 timed W4 (ASYNC_WORKLOAD), whatever
# WORKLOADS lists (async_point). Two kinds of failure:
#   - not accepted: a submission is cut and sent again, with the same ID, after 10, 20 and 30 s without an answer
#     (±10%), failed attempts are retried after a backoff of up to 1 s, and a request not accepted 60 s after its
#     scheduled time has failed (SUBMIT_*; not scaled by SF_TIME_SCALE);
#   - not completed: accepted, but no result 30 min after its scheduled time (OUTCOME_WINDOW_S).
# A fixed pool of collectors in each load generator fetches the result of every submitted request, accepted or not
# (Restate: attach, by invocation ID or by idempotency key; Temporal: wait for the workflow result; DBOS:
# DBOS.getResult through the app). A collector stays with one request until it has its result or its window has
# passed, then looks once more; completion time runs from the scheduled time to the workflow's end, so collecting late
# doesn't change it. The load generator Job ends once every request is collected, at the latest about the window
# after the last scheduled request. Next to the run's results:
#   merged/requests.csv.gz  one row per request: submission result and latency, the workflow's start and end, and
#                           what the collectors found (ok, bad_result, workflow_error, not_completed)
#   outcomes.json        what became of each request (loadgen outcomes), per phase and over the measured phases:
#                        failed, split into not accepted (by cause, and what the collectors found for those: ok =
#                        run anyway) and not completed within the window, completed in more than 5 min, in more
#                        than 10 min, and percentiles of completion time, start delay and execution time
#   outcomes.csv         the same per scheduled second, with p50, p99 and max completion time
#   completion.csv       per second: accepted submissions, completions of accepted requests (by the workflow's end),
#                        and the backlog (accepted so far minus completed so far)
#   completion.json      relative to the event (S3: the end of the overload; S4: the join; F1, F2: the fault):
#                        t_clear, until the system has completed as many requests as it had accepted by the event;
#                        t_drain, until the backlog is back to its largest baseline level; t_keepup, until
#                        completions keep up with submissions for 60 s; t_accept, until the first 30 s with no
#                        failed submission attempt
# The per-second series every one of these runs reports (WORKLOAD.md §3.5): offered and not accepted (outcomes.csv
# `scheduled`, `not_accepted`, by the second a request was scheduled in), accepted and completed (completion.csv, by
# the second the system accepted or completed the request), and the backlog (completion.csv). All of it is measured
# at the client; nothing system-internal (partition leaders, shards, replicas, primaries) is collected.
ASYNC_WORKLOAD="${ASYNC_WORKLOAD:-w4}" # the workload whose timed variant F1 and F2 run: w4 (default) or w1b
SUBMIT_DEADLINE_S=60      # async: a request not accepted this long after its scheduled time has failed
SUBMIT_CUT_S=10           # async: an unanswered submission is cut and sent again after 10 s, then 20 s, then 30 s
SUBMIT_CUT_MAX_S=30
OUTCOME_WINDOW_S=1800     # async: a request not completed this long after its scheduled time has failed (scaled)
COLLECTORS=16             # async: collectors per load generator
ASYNC_ARGS=""

# async_mode: the submission rule, a drain that outlasts it, and collection up to the window (each run is its own
# subshell, so nothing carries over)
async_mode() {
  ASYNC_ARGS="--async --max-inflight $SF_MAX_INFLIGHT --request-deadline ${SUBMIT_DEADLINE_S}s --reattach-after ${SUBMIT_CUT_S}s --reattach-max ${SUBMIT_CUT_MAX_S}s --collectors $COLLECTORS --window $(scaled "$OUTCOME_WINDOW_S")s"
  SF_DRAIN_S=$((SUBMIT_DEADLINE_S + 60))
  SF_COLLECT_S=$(($(scaled "$OUTCOME_WINDOW_S") + 300))
}
async_info() { # async_info <test> [<workload>]: the manifest fields of an asynchronous run (workload: default ASYNC_WORKLOAD)
  jq -cn --arg t "$1" --argjson inflight "$SF_MAX_INFLIGHT" --argjson dl "$SUBMIT_DEADLINE_S" --argjson cut "$SUBMIT_CUT_S" \
    --argjson cutmax "$SUBMIT_CUT_MAX_S" --argjson win "$(scaled "$OUTCOME_WINDOW_S")" --argjson col "$COLLECTORS" --arg w "${2:-$ASYNC_WORKLOAD}" \
    '{test: $t, workload: ("timed " + $w), submission: "async", max_inflight_per_instance: $inflight,
      submission_deadline_s: $dl, submission_cuts_s: [$cut, ([2 * $cut, $cutmax] | min), $cutmax], outcome_window_s: $win,
      collectors_per_instance: $col, collected: "every submitted request, accepted or not",
      completion: "from the scheduled time to the workflow end time in its result (the app or worker clock; Temporal: workflow time)"}'
}

# completion_analysis <dest> <event epoch s> <event name>: completion.csv and completion.json (see above)
completion_analysis() {
  local d="$WORK/$1" ev="$2" evname="$3" bs be
  read -r bs be <<<"$(jq -r '.phases[] | select(.measured) | "\(.start) \(.end)"' "$d/merged/report.json" | head -1 |
    awk '{print $1; print $2}' | sed 's/\.[0-9]*Z$/Z/' | while read -r t; do date -u -d "$t" +%s; done | xargs)"
  # merged requests: instance,scheduled_unix_ms,latency_ms,attempts,reattaches,result,seq,start_unix_ms,end_unix_ms,collected
  gunzip -c "$d/merged/requests.csv.gz" | awk -F, 'NR > 1 && $6 == "ok" {print "a", int(($2 + $3) / 1000)} NR > 1 && $6 == "ok" && $10 == "ok" {print "c", int($9 / 1000)}' >"$d/events.txt"
  awk -F, 'NR > 1 {print "f", $1, $4}' "$d/merged/attempts.csv" 2>/dev/null >>"$d/events.txt" || true
  awk -v ev="$ev" -v bs="$bs" -v be="$be" -v evname="$evname" -v csv="$d/completion.csv" '
    $1 == "a" {a[$2]++; lo = (lo == "" || $2 < lo) ? $2 : lo; hi = ($2 > hi) ? $2 : hi}
    $1 == "c" {c[$2]++; lo = (lo == "" || $2 < lo) ? $2 : lo; hi = ($2 > hi) ? $2 : hi}
    $1 == "f" {f[$2] += $3}
    END {
      print "unix_s,accepted,completed,backlog" >csv
      ca = 0; cc = 0; bmax = 0; mb = 0; accEv = -1
      for (s = lo; s <= hi; s++) {
        ca += a[s]; cc += c[s]; B[s] = ca - cc; CA[s] = ca; CC[s] = cc
        printf "%d,%d,%d,%d\n", s, a[s] + 0, c[s] + 0, ca - cc >csv
        if (s >= bs && s < be && B[s] > bmax) bmax = B[s]
        if (B[s] > mb) {mb = B[s]; mbs = s}
        if (s == ev - 1) accEv = ca
      }
      if (accEv < 0) accEv = CA[ev - 1] + 0
      tclear = "null"; tdrain = "null"; tkeep = "null"; tacc = "null"
      for (s = ev; s <= hi; s++) {
        if (tclear == "null" && CC[s] >= accEv) tclear = s - ev
        if (tdrain == "null" && B[s] <= bmax) tdrain = s - ev
        if (tkeep == "null" && s + 59 <= hi) {
          sa = 0; sc = 0; for (k = s; k < s + 60; k++) {sa += a[k]; sc += c[k]}
          if (sc >= sa) tkeep = s - ev
        }
        if (tacc == "null" && s + 29 <= hi) {
          sf = 0; for (k = s; k < s + 30; k++) sf += f[k]
          if (sf == 0) tacc = s - ev
        }
      }
      printf "{\"event\": \"%s\", \"event_unix_s\": %d, \"accepted_by_event\": %d, \"accepted\": %d, \"completed\": %d, \"baseline_backlog_max\": %d, \"backlog_max\": %d, \"backlog_max_at_s\": %d, \"t_clear_s\": %s, \"t_drain_s\": %s, \"t_keepup_s\": %s, \"t_accept_s\": %s, \"observed_until_s\": %d}\n", evname, ev, accEv, ca, cc, bmax, mb, mbs - ev, tclear, tdrain, tkeep, tacc, hi - ev
    }' "$d/events.txt" >"$d/completion.json"
  aws s3 cp --only-show-errors "$d/completion.csv" "s3://$RESULTS_BUCKET/$PREFIX/$1/completion.csv"
  put_json "$1/completion.json" <"$d/completion.json"
  log "$1: $(cat "$d/completion.json")"
}

# async_steps <dest>: the step executions after the load generator has collected every result, against the requests
# completed (collected ok, accepted or not: a request that wasn't accepted may have run anyway); F1: the difference is
# re-executed steps
async_steps() {
  local n
  n="$(steps_per_request "${1%%/*}")"
  jq -n --argjson e "$(count_steps)" --argjson a "$(jq '[.phases[].ok] | add // 0' "$WORK/$1/merged/report.json")" \
    --argjson c "$(gunzip -c "$WORK/$1/merged/requests.csv.gz" | awk -F, 'NR > 1 && $10 == "ok"' | wc -l)" --argjson n "$n" \
    '{step_executions: $e, accepted: $a, completed: $c, step_executions_expected: ($c * $n), steps_match: ($e == $c * $n)}' | put_json "$1/steps-after-backlog.json"
}

# outcomes_analysis <dest>: what became of every request (loadgen outcomes; WORKLOAD.md §3.5): outcomes.json, outcomes.csv
outcomes_analysis() {
  local d="$WORK/$1"
  if loadgen outcomes --window "$(scaled "$OUTCOME_WINDOW_S")s" --slow 5m,10m --out "$d/outcomes" "$d"/i* >"$d/outcomes.log" 2>&1; then
    aws s3 cp --only-show-errors "$d/outcomes/outcomes.json" "s3://$RESULTS_BUCKET/$PREFIX/$1/outcomes.json"
    aws s3 cp --only-show-errors "$d/outcomes/outcomes.csv" "s3://$RESULTS_BUCKET/$PREFIX/$1/outcomes.csv"
    log "$1: outcomes $(jq -c '.measured | {scheduled, completed, failed, failed_by_reason, completed_slower_than, share, completion_ms}' "$d/outcomes/outcomes.json")"
  else
    log "$1: loadgen outcomes failed: $(tail -3 "$d/outcomes.log" | tr '\n' ' ')"
  fi
}
epoch_of() { sed 's/\.[0-9]*Z$/Z/' <<<"$1" | xargs -I{} date -u -d {} +%s; }
s3_after() { # S3: the outcomes and the completions from the end of the overload (phase step2)
  local dest="$1/$2/main"
  async_steps "$dest"
  outcomes_analysis "$dest"
  completion_analysis "$dest" "$(epoch_of "$(jq -r '.phases[] | select(.name == "step2") | .end' "$WORK/$dest/merged/report.json")")" overload_end
}
s4_after() { # S4: the same, from the join
  local dest="$1/$2/main" tj
  async_steps "$dest"
  outcomes_analysis "$dest"
  tj="$(jq -r 'select(.event == "join") | .t' "$WORK/faults.ndjson" | head -1)"
  if [ -n "$tj" ]; then completion_analysis "$dest" "$(epoch_of "$tj")" join; else log "$dest: no join recorded; no completion analysis"; fi
}
f_after() { # F1, F2: the same, from the fault at the end of the baseline (phase step1)
  local dest="$1/$2/main"
  async_steps "$dest"
  outcomes_analysis "$dest"
  completion_analysis "$dest" "$(epoch_of "$(jq -r '.phases[] | select(.name == "step1") | .end' "$WORK/$dest/merged/report.json")")" fault
}

# --- faults
fault_agent_up() {
  HARNESS_IMAGE="$HARNESS_IMAGE" STACK="$STACK" envsubst '${HARNESS_IMAGE} ${STACK}' <"$FAULT_YAML" | kubectl apply -f - >/dev/null
  kubectl -n bench rollout status "daemonset/bench-fault-$STACK" --timeout=10m >/dev/null
}
fault_agent_down() { kubectl -n bench delete daemonset "bench-fault-$STACK" --ignore-not-found --wait=false >/dev/null; }
fault_agent_on() { kubectl -n bench get pods -l "app=bench-fault,bench/stack=$STACK" --field-selector "spec.nodeName=$1" -o jsonpath='{.items[0].metadata.name}'; }

# kill_target <pod>: "<pod> <node> <zone> <app container id> <agent pod>", resolved ahead of the kill
kill_target() {
  local pod="$1" node
  node="$(kubectl -n "$APP_NS" get pod "$pod" -o jsonpath='{.spec.nodeName}')"
  echo "$pod $node $(node_zone "$node") $(kubectl -n "$APP_NS" get pod "$pod" -o jsonpath='{.status.containerStatuses[?(@.name=="app")].containerID}') $(fault_agent_on "$node")"
}
# kill_now <pod> <node> <zone> <container> <agent>: SIGKILL the container through the agent; prints the record
kill_now() {
  local out
  out="$(kubectl -n bench exec "$5" -- bash "$AGENT_FAULT_DIR/kill-container.sh" "$4" 2>&1 | tail -1)"
  jq -cn --arg pod "$1" --arg node "$2" --arg zone "$3" --arg cid "$4" --arg out "$out" \
    '{fault: "container-kill", pod: $pod, node: $node, zone: $zone, container: $cid} + (($out | fromjson?) // {error: $out})'
}

# F1a: one app container every 30 s for 9 min from the end of the baseline; each of the 18 pods once, in a
# random order from a fixed seed
f1a_hook() {
  local ms t0 k=0 pod targets=()
  ms="$(measured_start "$3" "$4")" || { echo "no measured start" >&2; return 1; }
  t0="$(plus "$ms" "$SF_BASELINE_S")"
  sleep_until "$(plus "$t0" -20)"
  for pod in $(kubectl -n "$APP_NS" get pods -l "bench/app=$SYSTEM" -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' |
    sort | shuf --random-source=<(yes 1)); do targets+=("$(kill_target "$pod")"); done
  for pod in "${targets[@]}"; do
    sleep_until "$(plus "$t0" "$(awk -v k="$k" -v f="$SF_TIME_SCALE" 'BEGIN { printf "%.3f", 30 * k * f }')")"
    # shellcheck disable=SC2086
    kill_now $pod
    k=$((k + 1))
  done
}
# F1b: every app container on the app node in F2_ZONE_ID at once, at the end of the baseline
f1b_hook() {
  local ms t0 node pod targets=()
  ms="$(measured_start "$3" "$4")" || { echo "no measured start" >&2; return 1; }
  t0="$(plus "$ms" "$SF_BASELINE_S")"
  sleep_until "$(plus "$t0" -20)"
  # not S4's standby app node in that zone (same pool label, no app pods outside a join)
  node="$(kubectl get nodes -l "bench/pool=apps-$STACK,!bench/standby,topology.k8s.aws/zone-id=$F2_ZONE_ID" -o jsonpath='{.items[0].metadata.name}')"
  for pod in $(kubectl -n "$APP_NS" get pods -l "bench/app=$SYSTEM" --field-selector "spec.nodeName=$node" -o jsonpath='{.items[*].metadata.name}'); do
    targets+=("$(kill_target "$pod")")
  done
  sleep_until "$t0"
  # shellcheck disable=SC2086
  for pod in "${targets[@]}"; do kill_now $pod & done
  wait
}
app_pods_json() { # app_pods_json <w> <run>: restarts and readiness of the app pods, after F1
  kubectl -n "$APP_NS" get pods -l "bench/app=$SYSTEM" -o json | jq '[.items[] | {pod: .metadata.name, node: .spec.nodeName,
      containers: [.status.containerStatuses[] | {name, restartCount, ready, started: .state.running.startedAt,
        last_terminated: .lastState.terminated}], conditions: .status.conditions}]' | put_json "$1/$2/app-pods.json"
}

# F1 (WORKLOAD.md §11): timed ASYNC_WORKLOAD at 50% of max, with app containers killed; F1a: 5 min baseline, 9 min of kills, 3 min after;
# F1b: 5 min baseline, then one app node's containers at once, 5 min after. Submitted asynchronously, with the
# outcomes and the completion analysis from the fault. Step executions come from
# crash-proof counters, so re-executed steps = step_executions - step_executions_expected (steps-after-backlog.json).
f1_run() {
  export STEP_COUNTER_DIR=/counters
  async_mode
  fault_agent_up
  if [ "$2" = a ]; then
    SF_AFTER=f_after sf_run "$1" f1a 50,50,50 300,540,180 "$ASYNC_ARGS" "$(async_info F1a | jq -c '. + {faults: "one app container every 30 s for 9 min from the end of the baseline, each pod once, random order (seed 1)"}')" f1a_hook
  else
    SF_AFTER=f_after sf_run "$1" f1b 50,50 300,300 "$ASYNC_ARGS" "$(async_info F1b | jq -c --arg z "$F2_ZONE_ID" '. + {faults: "every app container on the app node in \($z), at the end of the baseline"}')" f1b_hook
  fi
  app_pods_json "$1" "f1$2"
  fault_agent_down
}

# F2's target: the server node(s) of the stack in F2_ZONE_ID; DBOS: the node of the Postgres primary; durable-nats: the server node (NATS server and engine pod)
f2_nodes() {
  case "$STACK" in
    dbos) kubectl -n "$SERVER_NS" get pod "$(kubectl -n "$SERVER_NS" get endpoints postgres -o jsonpath='{.metadata.annotations.leader}' 2>/dev/null)" -o jsonpath='{.spec.nodeName}' ;;
    *) kubectl get nodes -l "bench/stack=$STACK,bench/storage,!bench/standby,topology.k8s.aws/zone-id=$F2_ZONE_ID" -o jsonpath='{.items[*].metadata.name}' ;;
  esac
}

# F2: at the end of the baseline, every server node of the stack in one AZ goes silent (node-outage.sh: traffic
# dropped, kubelet stopped, the system's containers killed). The cut is handed to the nodes ahead of time (AT),
# so it doesn't depend on reaching them. F2a: back after 3 min; F2b: back after the run.
f2_hook() {
  local run="$2" ms t0 restore node ids agent pods
  ms="$(measured_start "$3" "$4")" || { echo "no measured start" >&2; return 1; }
  t0="$(plus "$ms" "$SF_BASELINE_S")"
  # F2b: back once the last request's outcome window has closed (the 20 min outage phase plus the window), plus 2 min
  if [ "$run" = f2a ]; then restore="$(scaled 180)"; else restore=$(($(scaled 1200) + $(scaled "$OUTCOME_WINDOW_S") + 120)); fi
  for node in $(f2_nodes); do
    pods="$(kubectl -n "$SERVER_NS" get pods --field-selector "spec.nodeName=$node" -o jsonpath='{.items[*].metadata.name}')"
    ids="$(kubectl -n "$SERVER_NS" get pods --field-selector "spec.nodeName=$node" -o json | jq -r '[.items[].status.containerStatuses[]?.containerID | select(. != null and . != "")] | join(" ")')"
    agent="$(fault_agent_on "$node")"
    # shellcheck disable=SC2086
    kubectl -n bench exec "$agent" -- env AT="$t0" bash "$AGENT_FAULT_DIR/node-outage.sh" cut "$restore" $ids >&2
    jq -cn --arg node "$node" --arg zone "$(node_zone "$node")" --argjson at "$t0" --argjson r "$restore" --arg pods "$pods" --arg ids "$ids" \
      '{fault: "node-outage", node: $node, zone: $zone, cut_at_epoch: $at, restore_after_s: $r, pods: ($pods | split(" ")), containers: ($ids | split(" "))}'
  done
}

# f2_after <w> <run>: what happened to the server pods (F2b: replaced or pending), then wait for the node(s) and
# record the outage log of each node
f2_after() {
  kubectl -n "$SERVER_NS" get pods -o json | jq '[.items[] | {pod: .metadata.name, node: .spec.nodeName, phase: .status.phase,
      deleting: (.metadata.deletionTimestamp != null), ready: ([.status.conditions[]? | select(.type == "Ready") | .status] | first)}]' |
    put_json "$1/$2/server-pods-after-run.json"
  local n node
  for node in $(jq -r 'select(.fault == "node-outage") | .node' "$WORK/faults.ndjson" 2>/dev/null); do
    kubectl wait --for=condition=Ready "node/$node" --timeout=45m >/dev/null || log "F2: node $node not Ready after 45 min"
    n="$(fault_agent_on "$node")"
    kubectl -n bench wait --for=condition=Ready "pod/$n" --timeout=10m >/dev/null 2>&1 || true
    kubectl -n bench exec "$n" -- bash "$AGENT_FAULT_DIR/node-outage.sh" status 2>&1 |
      aws s3 cp --only-show-errors - "s3://$RESULTS_BUCKET/$PREFIX/$1/$2/outage-$node.log"
  done
}

# F2 (WORKLOAD.md §12): timed ASYNC_WORKLOAD at 50% of max; F2a: 5 min baseline, 3 min outage, 10 min after the return; F2b: 5 min baseline,
# 20 min outage. Submitted asynchronously, with the outcomes and the completion analysis from the cut. The submission rule is that of every asynchronous run (async_mode: cut after 10, 20, 30 s, failed at
# 60 s); for Restate and Temporal, connections are also pinged after 10 s without a frame and closed if the ping isn't
# answered within 2 s (Restate's HTTP/2, Temporal's gRPC; DBOS's client connections go to the app pods, which the
# fault doesn't touch).
f2_run() {
  local extra=""
  async_mode
  case "$SYSTEM" in
    restate) extra="--restate-keepalive 10s --restate-keepalive-timeout 2s" ;;
    temporal) extra="--temporal-keepalive 10s --temporal-keepalive-timeout 2s" ;;
  esac
  fault_agent_up
  if [ "$2" = a ]; then
    SF_AFTER=f_after sf_run "$1" f2a 50,50,50 300,180,600 "$ASYNC_ARGS $extra" "$(async_info F2a | jq -c --arg z "$F2_ZONE_ID" '. + {outage_zone: $z, outage_s: 180}')" f2_hook
  else
    SF_AFTER=f_after sf_run "$1" f2b 50,50 300,1200 "$ASYNC_ARGS $extra" "$(async_info F2b | jq -c --arg z "$F2_ZONE_ID" '. + {outage_zone: $z, outage: "to the end of the outcome windows"}')" f2_hook
  fi
  f2_after "$1" "f2$2"
  fault_agent_down
}

# S4 (WORKLOAD.md §10): Restate and Temporal only. Timed S34_WORKLOAD (W1b) at 50% of max for 2 min, then S4_PCT, 130%;
# 2 min into the overload the 3 standby server nodes join (the
# system's own scale-out: <system>.sh join) and the app tier doubles onto the 3 standby app nodes, and the overload goes
# on for 10 min. W1b's layout doubles its whole pool, 18 → 36 pods; W4's layout, outside standard
# mode, its branch pool, 12 → 24 pods. Leaders
# aren't pinned (SETUP.md §4). The hook records only the join; the run is measured from the client side, like every
# S and F run (WORKLOAD.md §3.5; no system-internal state). After the run, s4-check.txt has the replication check
# (WORKLOAD.md §10). The next reset puts the cluster back on 3 nodes and the app pools back at their sizes.
standby_nodes() { kubectl get nodes -l "bench/stack=$STACK,bench/standby=true" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null; }
standby_app_nodes() { kubectl get nodes -l "bench/stack=$STACK,bench/standby=true,bench/pool=apps-$STACK" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null; }
standby_taint() { # standby_taint on|off
  local n
  for n in $(standby_nodes); do
    if [ "$1" = on ]; then kubectl taint nodes "$n" bench/standby=true:NoSchedule --overwrite >/dev/null
    else kubectl taint nodes "$n" bench/standby=true:NoSchedule- >/dev/null 2>&1 || true; fi
  done
}
s4_hook() {
  local ms tj
  ms="$(measured_start "$3" "$4")" || { echo "no measured start" >&2; return 1; }
  tj="$(plus "$ms" "$((SF_BASELINE_S + $(scaled 120)))")"
  sleep_until "$tj"
  standby_taint off
  bash "$SYSTEM_SH" join >&2
  jq -cn --arg t "$(date -u +%FT%T.%3NZ)" --arg nodes "$(standby_nodes)" '{event: "join", t: $t, nodes: ($nodes | split(" "))}'
}
s4_run() {
  case "$STACK" in restate | temporal) ;; *) log "$1/s4: $STACK doesn't run S4 (WORKLOAD.md §10)"; return 0 ;; esac
  if [ "$(standby_nodes | wc -w)" != 6 ] || [ "$(standby_app_nodes | wc -w)" != 3 ]; then
    log "$1/s4: no 3 standby server nodes and 3 standby app nodes for $STACK (Terraform variable standby); not run"; return 1
  fi
  async_mode
  local apps='{join: "2 min into the overload, the 3 standby server nodes, and the branch pool doubles onto the 3 standby app nodes", branch_scale: 2}'
  [ "$1" = w1b ] &&
    apps='{join: "2 min into the overload, the 3 standby server nodes, and the app pool doubles onto the 3 standby app nodes", app_scale: 2}'
  SF_AFTER=s4_after sf_run "$1" s4 "50,$S4_PCT,$S4_PCT" 120,120,600 "$ASYNC_ARGS" "$(async_info S4 "$1" | jq -c --argjson pct "$S4_PCT" ". + $apps + {overload_pct: \$pct}")" s4_hook
  bash "$SYSTEM_SH" s4check 2>&1 | aws s3 cp --only-show-errors - "s3://$RESULTS_BUCKET/$PREFIX/$1/s4/s4-check.txt"
  standby_taint on
}

# --- batch -----------------------------------------------------------------------------------

# isolated <command...>: runs one run in a subshell with errexit. A failed run is logged and
# recorded in failed-runs.txt, and the batch continues with the next run (it runs unattended).
isolated() {
  local rc
  set +e
  (set -e; "$@")
  rc=$?
  set -e
  if [ "$rc" != 0 ]; then
    log "RUN FAILED (exit $rc): $*; continuing with the next run"
    echo "$*" >>"$WORK/failed-runs.txt"
  fi
  return 0
}

high_run() { # high_run <workload>: HIGH_FRACTION of the max found by this batch's max run (or batch $MAX_FROM's)
  local w="$1" max src="$PREFIX"
  [ -n "${MAX_FROM:-}" ] && src="$STACK/$PROFILE/$MODE/$MAX_FROM"
  max="$(aws s3 cp --only-show-errors "s3://$RESULTS_BUCKET/$src/$(batch_dir "$src" "$w")/max/max.json" - 2>/dev/null | jq -r '.max_rate // 0' || echo 0)"
  if [ "${max:-0}" -gt 0 ]; then
    latency_run "$w" high "$(awk -v m="$max" -v f="$HIGH_FRACTION" 'BEGIN { printf "%d", m * f + 0.5 }')"
  else
    log "$w: no max rate, skipping the high point"
  fi
}

if [ -n "${AFTER_JOB:-}" ]; then
  log "waiting for job $AFTER_JOB to finish"
  until kubectl -n bench get job "$AFTER_JOB" -o json 2>/dev/null |
      jq -e '[.status.conditions[]? | select(.status == "True") | .type] | any(. == "Complete" or . == "Failed")' >/dev/null ||
      ! kubectl -n bench get job "$AFTER_JOB" >/dev/null 2>&1; do
    sleep 60
  done
  log "job $AFTER_JOB finished"
fi
# Every pool of the stack (server, apps-<stack>, loadgen-<stack>) has one Ready node in each of the 3 zones
# (SETUP.md §4). The apps and loadgen node groups span the zones, so this checks their spread.
pools_ok() {
  kubectl get nodes -l "bench/stack=$STACK" -o json | jq -e '
    [.items[] | select(any(.status.conditions[]; .type == "Ready" and .status == "True"))
     | {pool: (.metadata.labels["bench/pool"] + (if .metadata.labels["bench/standby"] then "-standby" else "" end)),
        zone: .metadata.labels["topology.kubernetes.io/zone"]}]
    | group_by(.pool) | length >= 3 and all(length == 3 and ([.[].zone] | unique | length) == 3)' >/dev/null
}
if ! pools_ok; then
  log "the stack's pools don't each have one Ready node per zone; not starting"
  kubectl get nodes -l "bench/stack=$STACK" -L bench/pool,topology.kubernetes.io/zone >&2 || true
  exit 1
fi
case "$ASYNC_WORKLOAD" in w1b | w4) ;; *) echo "ASYNC_WORKLOAD must be w1b or w4" >&2; exit 1 ;; esac
# async_point <point> <function> <args>: the asynchronous points run their timed workload once per batch,
# whatever WORKLOADS lists; the other points run every workload of WORKLOADS
declare -A ASYNC_DONE=()
async_point() {
  local p="$1"
  shift
  [ -n "${ASYNC_DONE[$p]:-}" ] && return 0
  ASYNC_DONE[$p]=1
  isolated "$@"
}
log "batch $PREFIX: workloads [$WORKLOADS], points [$POINTS] (asynchronous points: S3 and S4 timed $S34_WORKLOAD, S4 at $S4_PCT%; F1 and F2 timed $ASYNC_WORKLOAD)"
jq -n --arg w "$WORKLOADS" --arg p "$POINTS" --arg h "$HARNESS_IMAGE" --arg s "$SYSTEM" --arg st "$STACK" --arg pr "$PROFILE" \
  --arg aw "$ASYNC_WORKLOAD" --arg sw "$S34_WORKLOAD" --argjson s4p "$S4_PCT" --argjson n "$WORKLOAD_NAMING" \
  '{system: $s, stack: $st, profile: $pr, workloads: $w, points: $p, async_workload: $aw, s3_s4_workload: $sw, s4_overload_pct: $s4p, harness_image: $h, workload_naming: $n}' | put_json batch.json
: >"$WORK/failed-runs.txt"
for w in $WORKLOADS; do
  if [ "$POINTS" = smoke ]; then isolated smoke "$w"; continue; fi
  for p in $POINTS; do
    case "$p" in
      low) isolated latency_run "$w" low "$(low_rate "$w")" ;;
      max) isolated max_run "$w" ;;
      high) isolated high_run "$w" ;;
      atmax) isolated atmax_run "$w" ;;
      s2) isolated s2_run "$w" ;;
      s3) async_point s3 s3_run "$S34_WORKLOAD" ;;
      f1a) async_point f1a f1_run "$ASYNC_WORKLOAD" a ;;
      f1b) async_point f1b f1_run "$ASYNC_WORKLOAD" b ;;
      f2a) async_point f2a f2_run "$ASYNC_WORKLOAD" a ;;
      f2b) async_point f2b f2_run "$ASYNC_WORKLOAD" b ;;
      s4) async_point s4 s4_run "$S34_WORKLOAD" ;;
      fixed) for r in ${FIXED_RATES:?FIXED_RATES: the rates of the fixed points}; do isolated latency_run "$w" "fixed-$r" "$r"; done ;;
    esac
  done
done
aws s3 cp --only-show-errors "$WORK/failed-runs.txt" "s3://$RESULTS_BUCKET/$PREFIX/failed-runs.txt"
log "batch $PREFIX done; failed runs: $(wc -l <"$WORK/failed-runs.txt")"
