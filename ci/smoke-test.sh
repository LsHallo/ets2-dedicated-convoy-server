#!/usr/bin/env bash
# Smoke test: verify the built image actually starts the dedicated server.
#
# Starts a container from the given image (with a TTY, like the shipped
# docker-compose.yml) and streams its log output live into the CI log.
# The test passes once the server has logged "[MP] Server created."
# (fallback: "[MP] Session running.") — checked both in docker logs and in
# the game's own server.log.txt inside the container, because parts of the
# startup output do not always reach docker stdout. Fails if the container
# exits early or no marker appears within the timeout.
#
# The marker patterns and the game log path can be overridden via
# SMOKE_READY_PATTERN / SMOKE_READY_PATTERN_FALLBACK / SMOKE_SERVER_LOG.
#
# A fresh steamcmd can fail its very first app_update with
# "Failed to install app ... (Missing configuration)" until it has fetched
# the app info once; a second run succeeds. steamcmd state and the game
# files are therefore kept in a cache directory across attempts (and
# cached between CI runs via actions/cache), and steamcmd is pre-warmed
# with an anonymous sign-in before the first attempt.
#
# Usage: ci/smoke-test.sh <image>
set -euo pipefail

IMAGE="${1:?usage: ci/smoke-test.sh <image>}"
CONTAINER_NAME="ets2-smoke-test"
TIMEOUT_SECONDS="${SMOKE_TIMEOUT_SECONDS:-1500}"
POLL_INTERVAL_SECONDS="${SMOKE_POLL_SECONDS:-10}"
ATTEMPTS="${SMOKE_ATTEMPTS:-3}"
READY_PATTERN="${SMOKE_READY_PATTERN:-[MP] Server created.}"
READY_PATTERN_FALLBACK="${SMOKE_READY_PATTERN_FALLBACK:-[MP] Session running.}"
SERVER_LOG="${SMOKE_SERVER_LOG:-/home/steam/.local/share/Euro Truck Simulator 2/server.log.txt}"

# The steamcmd client state (appcache) and the game install live in a host
# directory that CI caches between runs (actions/cache). Within a run the
# same directory is reused across retry attempts, so a retry does not start
# from a cold steamcmd and does not re-download the whole game. The dirs
# are bind-mounted, so they must be writable by the container's steam user
# (uid 1000).
CACHE_DIR="${SMOKE_CACHE_DIR:-/tmp/ets2-smoke-cache}"

LOG_FILE="$(mktemp)"
LOG_PID=""
DISPLAY_PID=""
EXEC_HINT=""

stop_log_follower() {
  if [ -n "$LOG_PID" ]; then
    kill "$LOG_PID" 2>/dev/null || true
    wait "$LOG_PID" 2>/dev/null || true
    LOG_PID=""
  fi
  if [ -n "$DISPLAY_PID" ]; then
    kill "$DISPLAY_PID" 2>/dev/null || true
    wait "$DISPLAY_PID" 2>/dev/null || true
    DISPLAY_PID=""
  fi
}

cleanup() {
  stop_log_follower
  docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
  rm -f "$LOG_FILE"
}
trap cleanup EXIT

mkdir -p "$CACHE_DIR/steam" "$CACHE_DIR/app"
if [ "$(id -u)" -eq 0 ]; then
  chown -R 1000:1000 "$CACHE_DIR"
elif command -v sudo >/dev/null 2>&1; then
  sudo chown -R 1000:1000 "$CACHE_DIR"
fi

# Warm up steamcmd once: an install after an earlier anonymous sign-in
# reliably avoids the "Missing configuration" first-install failure.
echo "Pre-warming steamcmd appcache ..."
docker run --rm --name "${CONTAINER_NAME}-warmup" \
  -v "$CACHE_DIR/steam:/home/steam/Steam" \
  --entrypoint /home/steam/steamcmd/steamcmd.sh \
  "$IMAGE" +login anonymous +quit >/dev/null 2>&1 || true

for attempt in $(seq 1 "$ATTEMPTS"); do
  echo
  echo "=== Smoke test attempt $attempt/$ATTEMPTS ==="
  docker run -d --name "$CONTAINER_NAME" \
    -t \
    -v "$CACHE_DIR/steam:/home/steam/Steam" \
    -v "$CACHE_DIR/app:/app" \
    -e "ETS_SERVER_UPDATE_ON_START=true" \
    -e "ETS_SERVER_NAME=CI Smoke Test" \
    "$IMAGE" >/dev/null

  : > "$LOG_FILE"
  # Write the raw log to a file for grepping, and mirror it live into the
  # CI log. The file write is a plain redirect (no tee in between: tee's
  # file output turned out to be buffered, which delayed greps).
  docker logs -f "$CONTAINER_NAME" > "$LOG_FILE" 2>&1 &
  LOG_PID=$!
  stdbuf -oL tail -f -n +1 "$LOG_FILE" 2>/dev/null | sed -u 's/^/[ets2] /' &
  DISPLAY_PID=$!

  start_time=$(date +%s)
  while true; do
    state="$(docker inspect -f '{{.State.Status}}' "$CONTAINER_NAME" 2>/dev/null || echo missing)"
    if [ "$state" != "running" ]; then
      exit_code="$(docker inspect -f '{{.State.ExitCode}}' "$CONTAINER_NAME" 2>/dev/null || echo unknown)"
      echo "::warning::Container exited before the server became ready (exit code: $exit_code)."
      stop_log_follower
      break
    fi

    find_marker() {
      local pattern="$1" out=""
      if grep -qF "$pattern" "$LOG_FILE" 2>/dev/null; then
        echo "docker log"
        return 0
      fi
      out="$(docker exec "$CONTAINER_NAME" grep -aF "$pattern" "$SERVER_LOG" 2>&1 || true)"
      if [ -n "$out" ] && [ "${out#grep:}" != "$out" ]; then
        EXEC_HINT="${out:0:120}"
        return 1
      fi
      if [ -n "$out" ]; then
        echo "server.log.txt"
        return 0
      fi
      EXEC_HINT=""
      return 1
    }

    marker_source="$(find_marker "$READY_PATTERN" || true)"
    if [ -z "$marker_source" ]; then
      marker_source="$(find_marker "$READY_PATTERN_FALLBACK" || true)"
    fi

    if [ -n "$marker_source" ]; then
      elapsed=$(( $(date +%s) - start_time ))
      echo
      echo "SUCCESS: server ready after ${elapsed}s (attempt $attempt): ready marker found in $marker_source."
      stop_log_follower
      exit 0
    fi

    now=$(date +%s)
    if [ $((now - start_time)) -gt "$TIMEOUT_SECONDS" ]; then
      echo "::error::Server did not become ready within ${TIMEOUT_SECONDS}s (markers not found)."
      echo "Last [MP] log lines (docker log):"
      grep -a "\[MP\]" "$LOG_FILE" 2>/dev/null | tail -5 || true
      echo "Last lines of $SERVER_LOG inside the container:"
      docker exec "$CONTAINER_NAME" tail -15 "$SERVER_LOG" 2>/dev/null || echo "(could not read $SERVER_LOG: ${EXEC_HINT:-unknown})"
      exit 1
    fi

    echo "Waiting for server ... (marker: ${marker_source:-not yet}, server.log check: ${EXEC_HINT:--}, elapsed: $((now - start_time))s)"
    sleep "$POLL_INTERVAL_SECONDS"
  done

  docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
  sleep 5
done

echo "::error::Container exited before the server became ready in all $ATTEMPTS attempts."
exit 1
