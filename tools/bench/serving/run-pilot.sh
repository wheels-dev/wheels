#!/usr/bin/env bash
# Minimal pilot orchestrator: expects the fixtures copied into a scratch app and
# the server running. Usage: URL PID [runs]
set -euo pipefail
url="${1:?url}"; pid="${2:?pid}"; runs="${3:-3}"
for i in $(seq 1 "$runs"); do
  python3 "$(dirname "$0")/loadgen.py" "$url" 50 10 8 "$pid"
done
