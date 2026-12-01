#!/usr/bin/env bash
# Surface the logs that explain a failed compatibility-matrix leg.
#
# Why this exists (#4714): the readiness loop used to dump `docker logs | tail
# -100`, but Adobe floods the container log with package-deployment INFO lines,
# so the window landed on startup chatter from minutes earlier and the Wheels
# init exception the 500 page points at ("Check the server log (wheels.log)")
# was never shown. The `docker logs $(docker ps -aq ...)` cleanup fallback was
# also dead: when the name filter matched nothing it ran `docker logs` with no
# argument and printed the help text.
#
# This helper prints, bounded and time-filtered:
#   1. the failing response body (when --url is given),
#   2. the container state and start time,
#   3. the Wheels app log (wheels*.log) from the container AND from the host
#      .engine bind mount (CI mounts .engine/<engine> to the host, so the log
#      survives a removed container),
#   4. engine log ERROR/exception lines since the container started,
#   5. `docker compose logs` for the service as a last-resort fallback.
#
# Usage:
#   tools/ci/dump-failure-logs.sh --container wheels-adobe2023-1 \
#       --service adobe2023 --url http://localhost:62023/ \
#       --body-out /tmp/test-results/adobe2023-sqlite-startup.html
set -uo pipefail

CONTAINER=""
SERVICE=""
URL=""
BODY_OUT=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --container) CONTAINER="${2:-}"; shift 2 ;;
    --service)   SERVICE="${2:-}"; shift 2 ;;
    --url)       URL="${2:-}"; shift 2 ;;
    --body-out)  BODY_OUT="${2:-}"; shift 2 ;;
    -h|--help)   sed -n '2,30p' "$0"; exit 0 ;;
    *) echo "dump-failure-logs: unknown argument: $1" >&2; exit 2 ;;
  esac
done

if [ -z "$CONTAINER" ] && [ -z "$SERVICE" ]; then
  echo "dump-failure-logs: pass --container and/or --service" >&2
  exit 2
fi

LABEL="${SERVICE:-$CONTAINER}"
echo "::group::Failure diagnostics: ${LABEL}"

# 1. The failing response body. Keep it in an artifact when asked: the body is
# usually the only place the engine names the failing phase (and the exception
# when showErrorInformation is on).
if [ -n "$URL" ]; then
  echo "=== Failing response body (${URL}) ==="
  BODY=$(curl -sS --max-time 15 "$URL" 2>&1 || echo "(curl failed)")
  printf '%s\n' "$BODY" | head -c 4000
  echo
  echo "=== /end response body ==="
  if [ -n "$BODY_OUT" ]; then
    mkdir -p "$(dirname "$BODY_OUT")"
    printf '%s\n' "$BODY" > "$BODY_OUT" 2>/dev/null || echo "(could not write $BODY_OUT)"
  fi
fi

STARTED_AT=""
if [ -n "$CONTAINER" ] && docker inspect "$CONTAINER" >/dev/null 2>&1; then
  STARTED_AT=$(docker inspect --format '{{.State.StartedAt}}' "$CONTAINER" 2>/dev/null || true)
  echo "=== Container state ==="
  docker inspect --format '{{.Name}} status={{.State.Status}} exit={{.State.ExitCode}} oomkilled={{.State.OOMKilled}} restarts={{.RestartCount}} started={{.State.StartedAt}}' "$CONTAINER" 2>/dev/null || true
fi

# 2. Wheels app log inside the container. WriteLog(file="wheels", type="error")
# lands in wheels.log + wheels-errors.log under the engine's log directory:
# Adobe: <serverHome>/WEB-INF/cfusion/logs; Lucee: lucee-server/context/logs.
# -mmin 240 keeps a stale log from a previous run out of the window.
echo "=== Wheels app log (container: wheels*.log, last 120 lines each) ==="
if [ -n "$CONTAINER" ] && docker inspect "$CONTAINER" >/dev/null 2>&1; then
  docker exec "$CONTAINER" sh -c '
    found=0
    for root in /wheels-test-suite/.engine /wheels-test-suite/logs /usr/local/lib/serverHome /opt/wheels-lib /root/.CommandBox; do
      [ -d "$root" ] || continue
      for f in $(find "$root" -maxdepth 9 -name "wheels*.log" -mmin -240 2>/dev/null); do
        found=1
        echo "--- $f ---"
        tail -n 120 "$f" 2>/dev/null
      done
    done
    [ "$found" -eq 0 ] && echo "(no wheels*.log under the known roots, modified in the last 240 minutes)"
    echo "(roots: /wheels-test-suite/.engine /wheels-test-suite/logs /usr/local/lib/serverHome /opt/wheels-lib /root/.CommandBox)"
  ' 2>&1 || echo "(could not read the container filesystem)"
else
  echo "(container ${CONTAINER:-<none>} is gone; see the host .engine log below and compose logs)"
fi

# 3. The CI bind mount keeps .engine/<engine> on the host, so the app log
# outlives the container. This is the copy that survives a failed leg.
echo "=== Wheels app log (host .engine bind mount, last 120 lines each) ==="
if [ -d .engine ]; then
  FOUND_HOST_LOG=0
  while IFS= read -r f; do
    FOUND_HOST_LOG=1
    echo "--- $f ---"
    tail -n 120 "$f" 2>/dev/null
  done < <(find .engine -maxdepth 9 -name "wheels*.log" -mmin -240 2>/dev/null)
  if [ "$FOUND_HOST_LOG" = 0 ]; then
    echo "(no wheels*.log under .engine modified in the last 240 minutes)"
  fi
else
  echo "(no .engine directory in $PWD)"
fi

# 4. Engine log: only the startup window (since the container started) and only
# lines that can carry a cause. The unfiltered tail was the #4714 trap.
echo "=== Engine log: ERROR/exception lines since container start ==="
if [ -n "$CONTAINER" ] && docker inspect "$CONTAINER" >/dev/null 2>&1; then
  SINCE_ARG=()
  [ -n "$STARTED_AT" ] && SINCE_ARG=(--since "$STARTED_AT")
  docker logs "${SINCE_ARG[@]}" "$CONTAINER" 2>&1 \
    | grep -iE 'exception|error|severe|fatal|caused by|failed to' \
    | tail -n 80 || echo "(no ERROR/exception lines since $STARTED_AT)"
else
  echo "(container ${CONTAINER:-<none>} is gone)"
fi

# 5. Last resort: compose logs by service name. `docker compose logs` resolves
# the service even when the container was recreated or removed, unlike
# `docker logs $(docker ps -aq -f name=...)`, which silently no-ops on no match.
if [ -n "$SERVICE" ]; then
  echo "=== docker compose logs (service ${SERVICE}, last 120 lines) ==="
  docker compose logs --no-color --tail=120 "$SERVICE" 2>&1 \
    || echo "(docker compose logs ${SERVICE} unavailable)"
fi

echo "::endgroup::"
