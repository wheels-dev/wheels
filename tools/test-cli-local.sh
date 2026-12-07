#!/usr/bin/env bash
# Run CLI-layer tests (cli/lucli/tests/specs/**) locally via LuCLI + SQLite.
#
# Companion to tools/test-local.sh. Where that script runs core framework
# tests at /wheels/core/tests, this one runs the CLI module's own spec
# suite at /cli/lucli/tests/runner.cfm.
#
# Prerequisites:
#   - Wheels CLI installed (brew install wheels, choco, or a GitHub release).
#     Wheels is built on the LuCLI runtime and ships it under the `wheels`
#     brand, so a normal install has no separate `lucli` binary. A raw
#     `lucli` (0.3.3+) also works — CI installs one — and is preferred when
#     both are on PATH.
#   - Java 21+
#
# Usage:
#   bash tools/test-cli-local.sh              # run all CLI specs
#   PORT=9090 bash tools/test-cli-local.sh    # custom port
#   LUCLI_BIN=/path/to/lucli bash tools/test-cli-local.sh   # pick the runtime
#   WHEELS_CLI_FALLBACK_SENTINEL=1 PORT=8190 bash tools/test-cli-local.sh
#       # guard the CLI's common fallback ports (8080, 60000, 3000, 8500) with
#       # tools/ci/fallback_port_sentinel.py and fail the run if anything in
#       # it contacts them. Run the suite's own server on a port outside that
#       # list, or the sentinel cannot guard the port the server holds.
#
# The deploy SSH specs (SshClientSpec, SshPoolSpec) start a Docker sshd
# fixture on ports 22022/22023 and leave it running, because every checkout
# on the machine shares it. Stop it with `bash tools/deploy-sshd-down.sh`, or
# set WHEELS_DEPLOY_SSHD_TEARDOWN=1 to stop it after each of those bundles.
#
# CLI home overrides (for sandboxed or isolated callers):
#   LUCLI_HOME=/path   the CLI home: servers, Lucee Express installs and lib/ext.
#   WHEELS_HOME=/path  the same, under the Wheels name; LUCLI_HOME wins if both are set.
#   With either set, the script looks only there: it never falls back to
#   ~/.wheels or ~/.lucli, and passes -Dlucli.home=<home> to the runtime
#   (that outranks the LUCLI_HOME a launcher such as the Homebrew `wheels`
#   wrapper re-exports). It also sets -Duser.home=<home> in JAVA_TOOL_OPTIONS,
#   because LuCLI, Lucee and the specs resolve paths from every JVM's
#   user.home, not $HOME (the test server and the JVMs specs start included;
#   LUCLI_JAVA_ARGS reaches only the launcher); a user.home the caller
#   already set (LUCLI_JAVA_ARGS, JAVA_TOOL_OPTIONS or JDK_JAVA_OPTIONS) is
#   kept. A launcher that writes into the real ~/.wheels (the Homebrew `wheels`
#   wrapper) is refused: set LUCLI_BIN to the runtime it launches. If the
#   server still runs from a Lucee Express outside the override home, the
#   SQLite driver is not installed there and the run stops. Unset, or set to
#   the real ~/.wheels or ~/.lucli (e.g. an exported LUCLI_HOME=$HOME/.wheels),
#   nothing changes from before these variables: ~/.wheels and ~/.lucli are
#   searched as before. The exception: a default-home LUCLI_HOME with
#   WHEELS_HOME set elsewhere uses WHEELS_HOME as the override, with a note
#   on stderr.
#
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PORT="${PORT:-8080}"
# Must match set(reloadPassword=...) in config/settings.cfm — a mismatch never
# reloads and, since #3062, counts against the per-IP reload rate limit.
PASSWORD="wheels-dev"
# Per-checkout results file (same scheme as tools/test-local.sh, #3352): a
# fixed /tmp path let concurrent checkouts overwrite each other's results.
# CI sets WHEELS_CLI_TEST_RESULT_FILE and uploads it as an artifact (#3694).
# shasum is not on every system; fall back rather than die under `set -e`.
CHECKOUT_KEY="$(echo "$PROJECT_ROOT" | { shasum 2>/dev/null || sha1sum 2>/dev/null || cksum; } | cut -c1-12 | tr -d ' ')"
RESULT_FILE="${WHEELS_CLI_TEST_RESULT_FILE:-/tmp/wheels-cli-test-results-${CHECKOUT_KEY}.json}"
# The server this script starts gets a name of its own, per checkout. The
# name the runtime takes from lucee.json ("wheels" here) is shared by every
# checkout and worktree, so a second run was refused while another
# checkout's server ran (#3828, as #3810 was for test-local.sh). The prefix
# differs from test-local.sh's so both suites can run in one checkout.
TEST_SERVER_NAME="wheels-cli-test-${CHECKOUT_KEY}"
SERVER_LOG="/tmp/wheels-cli-test-server-${CHECKOUT_KEY}.log"

cd "$PROJECT_ROOT"

# ── Runtime binary ──────────────────────────────────
# Resolve once and use everywhere: $LUCLI_BIN if set, else a raw `lucli` on
# PATH (what CI installs), else the `wheels` binary a normal install ships —
# it IS the LuCLI runtime and takes the same `server run/stop` flags.
if [ -n "${LUCLI_BIN:-}" ]; then
  if [ ! -x "$LUCLI_BIN" ] && ! command -v "$LUCLI_BIN" >/dev/null 2>&1; then
    echo "::error::LUCLI_BIN=${LUCLI_BIN} is not an executable." >&2
    exit 2
  fi
  CLI_BIN="$LUCLI_BIN"
elif command -v lucli >/dev/null 2>&1; then
  CLI_BIN="lucli"
elif command -v wheels >/dev/null 2>&1; then
  CLI_BIN="wheels"
else
  echo "::error::Neither 'lucli' nor 'wheels' is on PATH. Install the Wheels CLI or set LUCLI_BIN." >&2
  exit 2
fi
# Where the runtime may extract Lucee Express — only a fallback: the running
# JVM's -Dcatalina.home (below) is authoritative. The binary's name does not
# tell us the home: the brew `wheels` wrapper sets LUCLI_HOME=~/.wheels and
# execs a raw binary that is also named `wheels`.
# With a home override, a launcher that writes into the real ~/.wheels can't be
# the runtime. The Homebrew `wheels` wrapper syncs its module, docs and SQLite
# driver there and resets LUCLI_HOME before it execs the raw runtime.
refuse_home_writing_launcher() {
  local path
  path="$(command -v "$CLI_BIN" 2>/dev/null || printf '%s' "$CLI_BIN")"
  if [ -f "$path" ] && [ "$(head -c 2 "$path" 2>/dev/null)" = "#!" ] && grep -q 'HOME/\.wheels' "$path" 2>/dev/null; then
    echo "::error::${path} writes into the real ~/.wheels, so it can't run with a CLI home override." >&2
    echo "  Point LUCLI_BIN at the runtime it launches (e.g. \$(brew --prefix wheels)/libexec/wheels) or a raw lucli." >&2
    exit 2
  fi
}
# An override that resolves to a real default home (~/.wheels or ~/.lucli), such
# as an exported LUCLI_HOME=$HOME/.wheels, isn't an isolated home: the run then
# behaves exactly as it did before overrides existed.
is_default_cli_home() {
  local real d
  real="$(cd "$1" 2>/dev/null && pwd -P || printf '%s' "${1%/}")"
  for d in "$HOME/.wheels" "$HOME/.lucli"; do
    [ "$real" = "$(cd "$d" 2>/dev/null && pwd -P || printf '%s' "$d")" ] && return 0
  done
  return 1
}
# CLI_HOMES: every home this run may read or write, in search order.
CLI_HOME_OVERRIDE="${LUCLI_HOME:-${WHEELS_HOME:-}}"
if [ -n "$CLI_HOME_OVERRIDE" ] && is_default_cli_home "$CLI_HOME_OVERRIDE"; then
  CLI_HOME_OVERRIDE=""
  # A default-home LUCLI_HOME (e.g. exported from a shell profile) must not mask
  # an isolated WHEELS_HOME: fall through to WHEELS_HOME, and export it as
  # LUCLI_HOME so processes the run starts don't inherit the real home.
  if [ -n "${LUCLI_HOME:-}" ] && [ -n "${WHEELS_HOME:-}" ] && ! is_default_cli_home "$WHEELS_HOME"; then
    echo "Note: LUCLI_HOME (${LUCLI_HOME}) is a default CLI home; using WHEELS_HOME (${WHEELS_HOME}) instead." >&2
    CLI_HOME_OVERRIDE="$WHEELS_HOME"
    export LUCLI_HOME="$WHEELS_HOME"
  fi
fi
if [ -n "$CLI_HOME_OVERRIDE" ]; then
  # Export the resolved override as LUCLI_HOME, so child processes (a nested
  # wheels call, or a spec shelling out) don't fall back to their own default.
  if [ "${LUCLI_HOME:-}" != "$CLI_HOME_OVERRIDE" ]; then
    export LUCLI_HOME="$CLI_HOME_OVERRIDE"
  fi
  CLI_HOMES=("$CLI_HOME_OVERRIDE")
  if [ -n "${WHEELS_HOME:-}" ] && [ "$WHEELS_HOME" != "$CLI_HOME_OVERRIDE" ] \
    && ! is_default_cli_home "$WHEELS_HOME"; then
    CLI_HOMES+=("$WHEELS_HOME")
  fi
  export LUCLI_JAVA_ARGS="${LUCLI_JAVA_ARGS:-} -Dlucli.home=$CLI_HOME_OVERRIDE"
  # user.home goes through JAVA_TOOL_OPTIONS, which every JVM reads, so it reaches
  # the test server's own JVM and any JVM a spec starts; LUCLI_JAVA_ARGS reaches
  # only the launcher. A caller that already chose a user.home (LUCLI_JAVA_ARGS,
  # JAVA_TOOL_OPTIONS or JDK_JAVA_OPTIONS) keeps it.
  case "$LUCLI_JAVA_ARGS ${JAVA_TOOL_OPTIONS:-} ${JDK_JAVA_OPTIONS:-}" in
    *-Duser.home=*) ;;
    *) export JAVA_TOOL_OPTIONS="${JAVA_TOOL_OPTIONS:-} -Duser.home=$CLI_HOME_OVERRIDE" ;;
  esac
  refuse_home_writing_launcher
  echo "CLI home override: ${CLI_HOMES[*]} (not searching ~/.wheels or ~/.lucli)"
else
  CLI_HOMES=(${LUCLI_HOME:+"$LUCLI_HOME"} "$HOME/.wheels" "$HOME/.lucli")
fi
EXPRESS_HOMES=()
for cli_home in "${CLI_HOMES[@]}"; do
  EXPRESS_HOMES+=("$cli_home/express")
done
echo "Using runtime: ${CLI_BIN} ($(command -v "$CLI_BIN" 2>/dev/null || echo "$CLI_BIN"))"

# Ensure JAVA_HOME is set (`server run` needs it explicitly on some macOS setups).
if [ -z "${JAVA_HOME:-}" ]; then
  if command -v /usr/libexec/java_home >/dev/null 2>&1; then
    export JAVA_HOME="$(/usr/libexec/java_home -v 21 2>/dev/null || /usr/libexec/java_home 2>/dev/null || true)"
  fi
fi

# ── Server ownership helpers ────────────────────────
#
# The CLI records which project a server belongs to in
# <CLI home>/servers/<name>/.project-path, and its JVM as "<pid>:<port>" in
# server.pid. Both are authoritative; probing the port is not, because any
# HTTP responder there will answer — including a completely different app.
project_server_dir() {
  local d real cli_home
  for cli_home in "${CLI_HOMES[@]}"; do
    for d in "$cli_home"/servers/*/; do
      [ -f "${d}.project-path" ] || continue
      real="$(cd "$(cat "${d}.project-path")" 2>/dev/null && pwd -P)" || continue
      if [ "$real" = "$(cd "$PROJECT_ROOT" && pwd -P)" ]; then
        printf '%s\n' "${d%/}"
        return 0
      fi
    done
  done
  return 1
}

listener_pid() {
  lsof -ti :"$1" -sTCP:LISTEN 2>/dev/null | head -1
}

# This run's own registration, under whichever home the runtime uses (the
# brew `wheels` wrapper sets LUCLI_HOME=~/.wheels; a raw `lucli` uses ~/.lucli;
# an override is passed as -Dlucli.home).
test_server_dirs() {
  local home
  for home in "${CLI_HOMES[@]}"; do
    printf '%s\n' "$home/servers/$TEST_SERVER_NAME"
  done
}

# ── Lifecycle ───────────────────────────────────────
cleanup() {
  if [ -n "${SENTINEL_PID:-}" ]; then
    kill "$SENTINEL_PID" 2>/dev/null || true
    wait "$SENTINEL_PID" 2>/dev/null || true
    SENTINEL_PID=""
  fi
  # Put lucee.json back first, on EVERY exit path — success, a red suite, or
  # Ctrl-C — so an overridden PORT never leaves the repo dirty. Guarded: the
  # restore helper is defined further down, and an early exit (e.g. the
  # ownership refusal above it) reaches this trap before it exists.
  if declare -F restore_lucee_json >/dev/null 2>&1; then
    restore_lucee_json
  fi
  if [ "${STARTED_SERVER:-false}" = "true" ]; then
    echo "Stopping test server..."
    ( cd "$PROJECT_ROOT" && "$CLI_BIN" server stop --name="$TEST_SERVER_NAME" >/dev/null 2>&1 ) || true
    # `kill $SERVER_PID` only kills the launcher: the JVM survives it and keeps
    # holding the port, so whichever project wants that port next silently gets
    # THIS app's responses. Kill the JVM the registry recorded, then wait for
    # the port to actually come free.
    local jvm
    jvm="$(cut -d: -f1 "$PROJECT_ROOT/.wheels-test-server.pid" 2>/dev/null || true)"
    if [ -n "$jvm" ]; then
      kill "$jvm" 2>/dev/null || true
      for _ in $(seq 1 20); do
        kill -0 "$jvm" 2>/dev/null || break
        sleep 0.5
      done
      kill -9 "$jvm" 2>/dev/null || true
    fi
    rm -f "$PROJECT_ROOT/.wheels-test-server.pid"
    # The registration is this run's alone (its name is per checkout), so
    # remove it rather than leave a server directory behind per worktree.
    case "$TEST_SERVER_NAME" in
      wheels-cli-test-?*)
        local dir
        while IFS= read -r dir; do rm -rf "$dir"; done < <(test_server_dirs)
        ;;
    esac
  fi
}
trap cleanup EXIT

# ── Start server if not already running ─────────────
STARTED_SERVER=false
EXISTING_PID="$(listener_pid "$PORT" || true)"
if [ -n "$EXISTING_PID" ]; then
  OWN_DIR="$(project_server_dir || true)"
  OWN_PID=""
  if [ -n "$OWN_DIR" ] && [ -f "$OWN_DIR/server.pid" ]; then
    OWN_PID="$(cut -d: -f1 "$OWN_DIR/server.pid" 2>/dev/null || true)"
  fi
  if [ -z "$OWN_PID" ] || [ "$OWN_PID" != "$EXISTING_PID" ]; then
    echo "::error::Port ${PORT} is held by PID ${EXISTING_PID}, which is not this project's server." >&2
    echo "  Refusing to run — testing a foreign server reports results for the wrong app." >&2
    if [ -n "$OWN_DIR" ]; then
      echo "  This project's registered server: $(basename "$OWN_DIR")" >&2
    else
      echo "  This project has no registered server." >&2
    fi
    echo "  Fix: stop PID ${EXISTING_PID}, or re-run with PORT=<free port>." >&2
    exit 1
  fi
  echo "Using existing server on port ${PORT} (PID ${EXISTING_PID}, this project)"
else
  echo "Starting ${CLI_BIN} server on port ${PORT}..."

  # lucee.json pins BOTH ports (8080 + shutdown 8081). `--port` moves only the
  # HTTP port, so `PORT=8180` still tried to bind shutdown 8081 and died with
  # LuCLI's "port conflicts detected:" (empty list) whenever any other Wheels
  # app — e.g. a live blogdemo — held it. Mirror what `wheels start` does:
  # pick a free shutdown port next to the HTTP port and pin both for this run,
  # then put the file back exactly as it was so the repo is never left dirty.
  LUCEE_JSON="$PROJECT_ROOT/lucee.json"
  LUCEE_JSON_BACKUP=""
  next_free_port() {
    local p="$1"
    while lsof -nP -iTCP:"$p" -sTCP:LISTEN >/dev/null 2>&1; do p=$((p + 1)); done
    echo "$p"
  }
  restore_lucee_json() {
    if [ -n "$LUCEE_JSON_BACKUP" ] && [ -f "$LUCEE_JSON_BACKUP" ]; then
      mv "$LUCEE_JSON_BACKUP" "$LUCEE_JSON"
      LUCEE_JSON_BACKUP=""
    fi
  }
  if [ "$PORT" != "8080" ] && [ -f "$LUCEE_JSON" ]; then
    SHUTDOWN_PORT="$(next_free_port $((PORT + 1)))"
    LUCEE_JSON_BACKUP="$(mktemp /tmp/lucee.json.XXXXXX)"
    cp "$LUCEE_JSON" "$LUCEE_JSON_BACKUP"
    sed -i.tmp -E \
      -e "s/(\"port\"[[:space:]]*:[[:space:]]*)[0-9]+/\1${PORT}/" \
      -e "s/(\"shutdownPort\"[[:space:]]*:[[:space:]]*)[0-9]+/\1${SHUTDOWN_PORT}/" \
      "$LUCEE_JSON" && rm -f "${LUCEE_JSON}.tmp"
    echo "Pinned lucee.json to port ${PORT}, shutdown ${SHUTDOWN_PORT} for this run"
  fi

  start_lucli() {
    nohup "$CLI_BIN" server run --port="$PORT" --name="$TEST_SERVER_NAME" --force > "$SERVER_LOG" 2>&1 &
    SERVER_PID=$!
    STARTED_SERVER=true
  }

  wait_for_server() {
    for i in $(seq 1 120); do
      if curl -s -o /dev/null --connect-timeout 2 --max-time 3 "http://localhost:${PORT}/" 2>/dev/null; then
        echo "Server ready (attempt $i)"
        return 0
      fi
      if ! kill -0 "$SERVER_PID" 2>/dev/null; then
        echo "Server process died. Check ${SERVER_LOG}"
        tail -20 "$SERVER_LOG" 2>/dev/null
        exit 1
      fi
      sleep 2
    done
    echo "Server failed to become ready within 240s"
    tail -20 "$SERVER_LOG" 2>/dev/null
    exit 1
  }

  start_lucli
  echo "Waiting for server..."
  wait_for_server

  # Ensure SQLite JDBC is installed in the runtime's lib/ext/ — the CLI test
  # suite includes specs (e.g. TestRunnerSpec) that bring up ephemeral
  # Lucee servers against SQLite and need the driver in lib/ext/.
  #
  # lib/ext/ only exists after the runtime fully extracts Lucee, which is
  # complete by the time the server is ready above. The JVM holding the port
  # names the exact Lucee Express it runs from (-Dcatalina.home); fall back to
  # the first lib/ext under the candidate homes when lsof/ps can't tell us.
  # If the JAR is missing, install it AND restart so the classloader sees it.
  SERVER_JVM="$(listener_pid "$PORT" || true)"
  LUCEE_LIB=""
  if [ -n "$SERVER_JVM" ]; then
    CATALINA_HOME_DIR="$(ps -ww -p "$SERVER_JVM" -o command= 2>/dev/null | tr ' ' '\n' \
      | sed -n 's/^-Dcatalina\.home=//p' | head -1 || true)"
    if [ -n "$CATALINA_HOME_DIR" ] && [ -d "$CATALINA_HOME_DIR/lib/ext" ]; then
      LUCEE_LIB="$CATALINA_HOME_DIR/lib/ext"
    fi
  fi
  # With an override, never install into a Lucee Express outside the override
  # homes: that would write into the real ~/.wheels or ~/.lucli.
  if [ -n "$CLI_HOME_OVERRIDE" ] && [ -n "$LUCEE_LIB" ]; then
    lib_real="$(cd "$LUCEE_LIB" && pwd -P)"
    inside=false
    for cli_home in "${CLI_HOMES[@]}"; do
      home_real="$(cd "$cli_home" 2>/dev/null && pwd -P)" || continue
      case "$lib_real/" in "$home_real"/*) inside=true ;; esac
    done
    if [ "$inside" != "true" ]; then
      echo "::error::The server runs from ${LUCEE_LIB}, outside the CLI home override (${CLI_HOMES[*]})." >&2
      echo "  Not installing the SQLite driver there. Use a runtime that honours -Dlucli.home (LUCLI_BIN)." >&2
      exit 1
    fi
  fi
  if [ -z "$LUCEE_LIB" ]; then
    for express_home in "${EXPRESS_HOMES[@]}"; do
      [ -d "$express_home" ] || continue
      LUCEE_LIB="$(find "$express_home" -path "*/lib/ext" -type d 2>/dev/null | head -1 || true)"
      [ -n "$LUCEE_LIB" ] && break
    done
  fi
  if [ -n "$LUCEE_LIB" ]; then
    echo "Verifying/staging SQLite JDBC driver from the vendored tree to $LUCEE_LIB..."
    # The CLI stages 3.49.1.0 (`wheels start`); pinned by SHA-256 like the release
    # packages. Always re-run the fetcher: an existing file is not proof it is
    # the right jar (issue #4730 review).
    bash "$PROJECT_ROOT/tools/ci/fetch-sqlite-jdbc.sh" "$LUCEE_LIB/sqlite-jdbc-3.49.1.0.jar" \
      3.49.1.0 5c8609d2ca341deb8c6f71778974b5ba4995c7d32d7c7c89d9392a3e72c39291 \
      || { echo "::error::Could not verify/stage the SQLite JDBC driver in $LUCEE_LIB" >&2; exit 1; }
    echo "Restarting ${CLI_BIN} server to pick up new JAR..."
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
    "$CLI_BIN" server stop --name="$TEST_SERVER_NAME" 2>/dev/null || true
    # The JVM can outlive both the launcher and `server stop`; while it still
    # answers, wait_for_server below would "succeed" against the old process
    # and the new one would be left running unrecorded after cleanup.
    if [ -n "$SERVER_JVM" ]; then
      kill "$SERVER_JVM" 2>/dev/null || true
    fi
    # Floor the wait at the old fixed delay: without lsof, listener_pid is
    # always empty and the poll below would not wait at all.
    sleep 3
    for _ in $(seq 1 30); do
      [ -z "$(listener_pid "$PORT" || true)" ] && break
      sleep 1
    done
    start_lucli
    echo "Waiting for server after JDBC install..."
    wait_for_server
  fi

  # Record the JVM (not the launcher) so cleanup can stop what actually holds
  # the port. Prefer the live listener — the port was free when we started, so
  # it is ours — over the registry's "<pid>:<port>", which can still name the
  # pre-restart JVM right after a restart.
  SERVER_JVM="$(listener_pid "$PORT" || true)"
  if [ -n "$SERVER_JVM" ]; then
    printf '%s:%s\n' "$SERVER_JVM" "$PORT" > "$PROJECT_ROOT/.wheels-test-server.pid"
  else
    while IFS= read -r OWN_DIR; do
      if [ -f "$OWN_DIR/server.pid" ]; then
        cp "$OWN_DIR/server.pid" "$PROJECT_ROOT/.wheels-test-server.pid"
        break
      fi
    done < <(test_server_dirs)
  fi
fi

# ── Warm up Wheels ──────────────────────────────────
echo "Warming up..."
curl -s -o /dev/null --max-time 120 "http://localhost:${PORT}/?reload=true&password=${PASSWORD}" || true
sleep 2

# ── Fallback-port sentinel (opt-in; CI turns it on) ─
#
# No spec may reach a server it did not start, and no command that changes
# state, runs code or carries the reload password may fall back to a common
# port. The sentinel listens on those ports for the whole run and records
# every contact; the run fails below if there were any.
SENTINEL_PID=""
SENTINEL_LOG=""
if [ "${WHEELS_CLI_FALLBACK_SENTINEL:-0}" = "1" ]; then
  SENTINEL_PORTS=""
  for p in 8080 60000 3000 8500; do
    if [ "$p" = "$PORT" ]; then
      echo "::warning::The test server holds fallback port ${PORT}; the sentinel cannot guard it. Use PORT=8190." >&2
      continue
    fi
    SENTINEL_PORTS="${SENTINEL_PORTS:+${SENTINEL_PORTS},}${p}"
  done
  SENTINEL_LOG="${RESULT_FILE%.json}.sentinel.log"
  SENTINEL_READY="${RESULT_FILE%.json}.sentinel.ready"
  rm -f "$SENTINEL_LOG" "$SENTINEL_READY"
  python3 "$PROJECT_ROOT/tools/ci/fallback_port_sentinel.py" serve \
    --log "$SENTINEL_LOG" --ports "$SENTINEL_PORTS" --ready-file "$SENTINEL_READY" &
  SENTINEL_PID=$!
  for _ in $(seq 1 50); do
    [ -f "$SENTINEL_READY" ] && break
    kill -0 "$SENTINEL_PID" 2>/dev/null || break
    sleep 0.2
  done
  if [ ! -f "$SENTINEL_READY" ]; then
    echo "::error::The fallback-port sentinel did not start (see the message above)." >&2
    exit 1
  fi
fi

# ── Run tests ───────────────────────────────────────
TEST_URL="http://localhost:${PORT}/wheels/cli/tests?format=json"
echo "Running CLI tests: ${TEST_URL}"

# tools/ci/cli-suite-request.sh runs the suite request with a per-bundle
# watchdog (WHEELS_CLI_BUNDLE_TIMEOUT, default 120 s): a stalled bundle is named,
# a thread dump of the server JVM is shown, and the run fails fast (#4232).
SUITE_REQUEST_RC=0
HTTP_CODE="$(bash "$PROJECT_ROOT/tools/ci/cli-suite-request.sh" "$TEST_URL" "$RESULT_FILE" "$SERVER_LOG" "$PORT" 600)" || SUITE_REQUEST_RC=$?
if [ "$SUITE_REQUEST_RC" = "3" ]; then
  exit 1
fi

# ── Parse and display results ───────────────────────
#
# tools/ci/testbox_results.py walks the WHOLE TestBox tree (nested suiteStats,
# bundle-level globalException) and refuses a result whose counts don't match
# totalFail/totalError (#3694: the old inline walker read one suite level, so
# a nested failure or a bundle that threw could exit 0 even with STRICT=1).
#
# Gating policy: failures in cli.lucli.tests.specs.deploy.* always gate;
# WHEELS_CLI_TEST_STRICT=1 makes every failure gate. Counts that don't
# reconcile, and unrecognised statuses, always fail.
echo "Raw result: ${RESULT_FILE}"
if [ "$HTTP_CODE" = "200" ] || [ "$HTTP_CODE" = "417" ]; then
  STRICT_FLAG=""
  if [ "${WHEELS_CLI_TEST_STRICT:-0}" = "1" ]; then
    STRICT_FLAG="--strict"
  fi
  SUITE_RC=0
  python3 "$PROJECT_ROOT/tools/ci/testbox_results.py" "$RESULT_FILE" $STRICT_FLAG || SUITE_RC=$?
  if [ -n "$SENTINEL_PID" ]; then
    kill "$SENTINEL_PID" 2>/dev/null || true
    wait "$SENTINEL_PID" 2>/dev/null || true
    SENTINEL_PID=""
    SENTINEL_RC=0
    # This run = this script (and everything it spawned) plus the test
    # server JVM, which may be re-parented. A contact attributed to any
    # other process is listed as "not this run" and does not fail it.
    RUN_PIDS=(--run-pid "$$")
    SERVER_JVM_PID="$(listener_pid "$PORT" || true)"
    if [ -n "$SERVER_JVM_PID" ]; then
      RUN_PIDS+=(--run-pid "$SERVER_JVM_PID")
    fi
    python3 "$PROJECT_ROOT/tools/ci/fallback_port_sentinel.py" check --log "$SENTINEL_LOG" "${RUN_PIDS[@]}" || SENTINEL_RC=$?
    if [ "$SENTINEL_RC" != "0" ] && [ "$SUITE_RC" = "0" ]; then
      SUITE_RC=$SENTINEL_RC
    fi
  fi
  exit $SUITE_RC
else
  echo "Test runner returned HTTP ${HTTP_CODE}"
  cat "$RESULT_FILE" | head -30
  exit 1
fi
