#!/usr/bin/env bash
# Brings up NATS, the durable-nats server, the parent app and the branch app, then hits every route once.
# Needs docker with buildx, curl and jq. DURABLE_NATS_SRC: path to the durable-nats source (Rust server; sdks/ts inside).
# KEEP=1 leaves the stack running; LOADGEN=1 also runs the Go load generator (system dbos, same HTTP contract) for 20 s.
set -euo pipefail
cd "$(dirname "$0")"
: "${DURABLE_NATS_SRC:?set DURABLE_NATS_SRC to the durable-nats source directory}"
export APP_PORT=${APP_PORT:-13000} METRICS_PORT=${METRICS_PORT:-19464}
APP=http://127.0.0.1:$APP_PORT
pass=0; fail=0
ok()  { echo "PASS $1"; pass=$((pass+1)); }
bad() { echo "FAIL $1: $2"; fail=$((fail+1)); }
check() { # name, jq-expression-that-prints-true, json
  if [ "$(jq -r "$2" <<<"$3" 2>/dev/null)" = true ]; then ok "$1"; else bad "$1" "$3"; fi
}
cleanup() { [ "${KEEP:-0}" = 1 ] || docker compose down -v --remove-orphans >/dev/null 2>&1; }
trap cleanup EXIT

docker buildx build --load --build-context "src=$DURABLE_NATS_SRC" --build-context "rsworkspace=$DURABLE_NATS_SRC/../../rsworkspace" -f server.Dockerfile -t bench-durable-nats-server:local . >/tmp/smoke-build-server.log 2>&1 || { tail -30 /tmp/smoke-build-server.log; exit 1; }
docker buildx build --load --build-context "sdk=$DURABLE_NATS_SRC/sdks/ts" -t bench-durable-nats-app:local .. >/tmp/smoke-build-app.log 2>&1 || { tail -30 /tmp/smoke-build-app.log; exit 1; }
docker compose up -d --wait nats >/dev/null
docker compose up -d server parent branch >/dev/null

echo "waiting for the app..."
for i in $(seq 1 60); do
  [ "$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "idempotency-key: warmup-$i" $APP/w/seq/1)" = 200 ] && break
  sleep 2
  [ "$i" = 60 ] && { docker compose logs --tail 40; echo "app never became ready"; exit 1; }
done

S='"step-0:"' # a step is 128 bytes: step-<i>:xxxx
is128='type=="string" and length==128'
isArr8="type==\"array\" and length==8 and all(.[]; type==\"string\" and length==128)"
RUN=$(date +%s)
id() { echo "smoke-$RUN-$1"; }
post() { curl -s -X POST -H "idempotency-key: $(id "$1")" "${@:3}" "$APP$2"; }

check "W1a seq/3"          "$is128" "$(post w1a /w/seq/3)"
check "W1b seq/10"         "$is128" "$(post w1b /w/seq/10)"
check "W2 seqRemote/3"     "$is128" "$(post w2 /w/seqRemote/3)"
check "W3a fanout"         "$isArr8" "$(post w3a /w/fanout)"
check "W3b fanoutLocal"    "$isArr8" "$(post w3b /w/fanoutLocal)"
check "W4 fanoutRemote"    "$isArr8" "$(post w4 /w/fanoutRemote)"
code=$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "idempotency-key: $(id a1)" -H 'content-type: application/json' -d '{"idx":0,"delta":1}' $APP/counter/e1/add)
[ "$code" = 501 ] && ok "A1 answers 501" || bad "A1 answers 501" "got $code"

# Duplicate ID: the second submit attaches to the first execution. Step executions must not double.
steps() { curl -s http://127.0.0.1:$METRICS_PORT/metrics | awk '/^bench_step_executions_total/ {s+=$2} END {print s+0}'; }
s0=$(steps)
a=$(post dup /w/seq/3); b=$(post dup /w/seq/3)
[ "$a" = "$b" ] && ok "duplicate ID returns the same result" || bad "duplicate ID" "$a vs $b"
s1=$(steps)
# parent processes' counters are scraped through the primary; 3 steps for the first submit, 0 for the repeat
[ $((s1-s0)) = 3 ] && ok "duplicate ID did not start a second execution (3 steps, not 6)" || bad "duplicate ID step count" "delta $((s1-s0))"
code=$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "idempotency-key: $(id dup)" $APP/w/seq/3)
[ "$code" = 200 ] && ok "third duplicate submit 200" || bad "third duplicate" "$code"

# Async: start answers 202 (idempotent on ID), result with timeout 0 then waiting, 404 for an unknown ID.
timed() { # name, start path, jq check
  local c; c=$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "idempotency-key: $(id "$1")" "$APP$2")
  [ "$c" = 202 ] && ok "$1 start 202" || bad "$1 start" "$c"
  c=$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "idempotency-key: $(id "$1")" "$APP$2")
  [ "$c" = 202 ] && ok "$1 repeated start 202" || bad "$1 repeated start" "$c"
  local r; r=$(curl -s -w '\n%{http_code}' "$APP/w/result/$(id "$1")?timeoutMs=30000")
  [ "$(tail -1 <<<"$r")" = 200 ] && ok "$1 result 200" || bad "$1 result" "$r"
  check "$1 result shape" "$3" "$(sed '$d' <<<"$r")"
}
timed seqTimed /w/seqTimed/3/start '.start>0 and .end>=.start and (.result|type=="string" and length==128)'
timed fanoutRemoteTimed /w/fanoutRemoteTimed/start '.start>0 and .end>=.start and (.result|length==8 and all(.[]; length==128))'
c=$(curl -s -o /dev/null -w '%{http_code}' "$APP/w/result/$(id nope)?timeoutMs=0")
[ "$c" = 404 ] && ok "unknown ID result 404" || bad "unknown ID result" "$c"
# 204: a long workflow still running when looked at once without waiting
post slow /w/fanoutRemoteTimed/start -o /dev/null
c=$(curl -s -o /dev/null -w '%{http_code}' "$APP/w/result/$(id slow)?timeoutMs=0"); echo "info: immediate result of a just-started workflow: $c (204 or 200)"

echo "step executions (all parent processes): $(steps)"
echo "branch pod step executions:"; docker compose logs branch --no-log-prefix 2>/dev/null | tail -2

if [ "${LOADGEN:-0}" = 1 ]; then
  (cd ../../loadgen && go build -o /tmp/loadgen-smoke . && /tmp/loadgen-smoke --help 2>&1 | head -40)
fi
echo "passed=$pass failed=$fail"
[ "$fail" = 0 ]
