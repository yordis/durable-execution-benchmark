#!/usr/bin/env bash
# Starts one orchestrator batch in the cluster and prints the Job name. Batches of different stacks (STACK:
# restate, dbos, durable-nats, temporal, temporal-6n) can run at the same time, each on its own nodes (SETUP.md §4).
# Usage: start.sh <env file> [WORKLOADS=...] [POINTS=...] [BATCH_ID=...] [AFTER_JOB=<job>]
#                 [POINTS=atmax MAX_FROM=<batch>]
#                 [MAX_START=<rate>|"w1a=<rate> w1b=<rate> ..."; default 500] [MAX_BISECT=<n>] [MAX_HOLD=<s>] [REF_RATE=<rate>] [P99_FLOOR_MS=<ms>] [LIMIT_FACTOR=<f>] [P99_CEILING_MS=<ms>] [EXT_FACTOR=<f>] [HIGH_FRACTION=<f>] [POINTS="s2 s3 f1a f1b f2a f2b" MAX_FROM=<batch>] [ASYNC_WORKLOAD=w1b|w4] [SF_TIME_SCALE=<f>] [POINTS=fixed FIXED_RATES="<rate> ..."] [F2_ZONE_ID=<az id>] [RESTATE_SCOPE=request|]
#                 [S2_PCT=<percent>: S2's share of max, default 70; other values only with MODE=investigation]
#                 [S34_WORKLOAD=w1b|w4: S3's and S4's timed workload, default w1b; w4 only with MODE=investigation]
#                 [S4_PCT=<percent>: S4's overload share of max, default 130; other values only with MODE=investigation]
#                 [ASYNC_WORKLOAD=w4|w1b: F1's and F2's timed workload, default w4]
# The env file sets SYSTEM, PROFILE, RESULTS_BUCKET, HARNESS_IMAGE, optionally STACK (default SYSTEM), and the
# system's variables (all: APP_IMAGE, STORAGE_CLASS, DATA_VOLUME_SIZE; Restate: RESTATE_IMAGE, SNAPSHOT_BUCKET;
# Temporal: CASSANDRA_IMAGE, OPENSEARCH_IMAGE, SERVER_TAG, ADMINTOOLS_TAG, OPENSEARCH_STORAGE_CLASS; DBOS:
# POSTGRES_IMAGE; durable-nats: NATS_IMAGE, NATS_BOX_IMAGE, DURABLE_NATS_IMAGE). Extra NAME=value arguments override it.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
set -a
# shellcheck disable=SC1090
. "${1:?usage: start.sh <env file> [NAME=value...]}"
shift
for kv in "$@"; do export "${kv?}"; done
set +a

: "${SYSTEM:?}" "${PROFILE:?}" "${RESULTS_BUCKET:?}" "${HARNESS_IMAGE:?}"
export STACK="${STACK:-$SYSTEM}"
export MODE="${MODE:-standard}" AWS_REGION="${AWS_REGION:-us-east-1}"
# durable-nats has no A1 (WORKLOAD.md §2)
DEFAULT_WORKLOADS="w1a w1b w2a w2b w3a w3b w4 a1"
[ "$SYSTEM" = durable-nats ] && DEFAULT_WORKLOADS="w1a w1b w2a w2b w3a w3b w4"
export WORKLOADS="${WORKLOADS:-$DEFAULT_WORKLOADS}" POINTS="${POINTS:-low max high}"
export BATCH_ID="${BATCH_ID:-$(date -u +%Y%m%dT%H%M%SZ)}"
export JOB_NAME="orch-$(echo "$STACK-$PROFILE-$BATCH_ID" | tr 'A-Z' 'a-z')"
export FIXED_RATES="${FIXED_RATES:-}" SF_TIME_SCALE="${SF_TIME_SCALE:-1}" F2_ZONE_ID="${F2_ZONE_ID:-use1-az1}" AFTER_JOB="${AFTER_JOB:-}" ASYNC_WORKLOAD="${ASYNC_WORKLOAD:-w4}" MAX_FROM="${MAX_FROM:-}" S2_PCT="${S2_PCT:-70}" S34_WORKLOAD="${S34_WORKLOAD:-w1b}" S4_PCT="${S4_PCT:-130}"
# MAX_START: the rate of each max search's first step (WORKLOAD.md §3.3), one rate or one per workload. It should
# pass, so that the search ramps up; the env file or the command line can set it per workload.
# MAX_HOLD: measured seconds of the search's confirmation and bisection steps; the max holds for 10 min (WORKLOAD.md
# §3.3), so lower it only to test the mechanics
export MAX_START="${MAX_START:-500}" MAX_BISECT="${MAX_BISECT:-3}" MAX_HOLD="${MAX_HOLD:-600}" HIGH_FRACTION="${HIGH_FRACTION:-0.75}"
export REF_RATE="${REF_RATE:-10}" P99_FLOOR_MS="${P99_FLOOR_MS:-1000}" LIMIT_FACTOR="${LIMIT_FACTOR:-10}" P99_CEILING_MS="${P99_CEILING_MS:-10000}" EXT_FACTOR="${EXT_FACTOR:-1.25}" RESTATE_SCOPE="${RESTATE_SCOPE-request}"
export RESTATE_IMAGE="${RESTATE_IMAGE:-}" APP_IMAGE="${APP_IMAGE:-}" SNAPSHOT_BUCKET="${SNAPSHOT_BUCKET:-}" STORAGE_CLASS="${STORAGE_CLASS:-}" DATA_VOLUME_SIZE="${DATA_VOLUME_SIZE:-}"
# RESTATE_CONFIG_EXTRA: extra server configuration for investigation runs (restate.sh); empty in standard runs.
# Escaped here for the Job's double-quoted YAML value.
export RESTATE_CONFIG_EXTRA="$(printf '%s' "${RESTATE_CONFIG_EXTRA:-}" | sed 's/\\/\\\\/g; s/"/\\"/g')"
export CASSANDRA_IMAGE="${CASSANDRA_IMAGE:-}" OPENSEARCH_IMAGE="${OPENSEARCH_IMAGE:-}" SERVER_TAG="${SERVER_TAG:-}" ADMINTOOLS_TAG="${ADMINTOOLS_TAG:-}" OPENSEARCH_STORAGE_CLASS="${OPENSEARCH_STORAGE_CLASS:-}" POSTGRES_IMAGE="${POSTGRES_IMAGE:-}" NATS_IMAGE="${NATS_IMAGE:-}" NATS_BOX_IMAGE="${NATS_BOX_IMAGE:-}" DURABLE_NATS_IMAGE="${DURABLE_NATS_IMAGE:-}"

envsubst '${FIXED_RATES} ${S2_PCT} ${S34_WORKLOAD} ${S4_PCT} ${SF_TIME_SCALE} ${ASYNC_WORKLOAD} ${F2_ZONE_ID} ${JOB_NAME} ${HARNESS_IMAGE} ${SYSTEM} ${STACK} ${PROFILE} ${MODE} ${BATCH_ID} ${WORKLOADS} ${POINTS} ${RESULTS_BUCKET} ${AWS_REGION} ${AFTER_JOB} ${MAX_FROM} ${MAX_START} ${MAX_BISECT} ${MAX_HOLD} ${HIGH_FRACTION} ${REF_RATE} ${P99_FLOOR_MS} ${LIMIT_FACTOR} ${P99_CEILING_MS} ${EXT_FACTOR} ${RESTATE_SCOPE} ${RESTATE_IMAGE} ${RESTATE_CONFIG_EXTRA} ${APP_IMAGE} ${SNAPSHOT_BUCKET} ${STORAGE_CLASS} ${DATA_VOLUME_SIZE} ${CASSANDRA_IMAGE} ${OPENSEARCH_IMAGE} ${SERVER_TAG} ${ADMINTOOLS_TAG} ${OPENSEARCH_STORAGE_CLASS} ${POSTGRES_IMAGE} ${NATS_IMAGE} ${NATS_BOX_IMAGE} ${DURABLE_NATS_IMAGE}' \
  <"$HERE/orchestrator-job.yaml" | kubectl apply -f - >&2
echo "$JOB_NAME"
