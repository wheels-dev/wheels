#!/usr/bin/env bash
# Pilot orchestrator: expects fixtures copied into a scratch app and the server
# running. Usage: WHEELS_URL PLAIN_URL PID [runs]; warms both once, then
# alternates legs per round so drift is not assigned to one leg.
set -euo pipefail
wurl="${1:?wheels url}"; purl="${2:?plain url}"; pid="${3:?pid}"; runs="${4:-3}"
for u in "$wurl" "$purl"; do curl -s -o /dev/null "$u"; done
for i in $(seq 1 "$runs"); do
  python3 "$(dirname "$0")/loadgen.py" "$wurl" 50 10 8 "$pid"
  python3 "$(dirname "$0")/loadgen.py" "$purl" 50 10 8 "$pid"
done
