#!/usr/bin/env bash
# Builds the harness image (run orchestrator + load generator pods) from the loadgen image and the
# setup scripts, pushes it, and prints the reference pinned by digest.
# Usage: build-harness.sh <harness ecr repository url> <loadgen image pinned by digest>
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"   # the repository root
exec bash "$HERE/build-image.sh" "${1:?harness repository}" "$HERE/harness" \
  --build-context "loadgen=docker-image://${2:?loadgen image}" \
  --build-context "orchestrator=$HERE/orchestrator" \
  --build-context "restate=$ROOT/restate/setup" \
  --build-context "temporal=$ROOT/temporal/setup" \
  --build-context "dbos=$ROOT/dbos/setup" \
  --build-context "durable-nats=$ROOT/durable-nats/setup" \
  --build-context "fault=$HERE/fault"
