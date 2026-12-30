# shellcheck shell=bash
# ============================================================================
# Starting and stopping the chaos apps' Rails servers. Sourced by
# bin/pre-release-test and bin/full-integration-test.
#
# Runs in two checkouts at once must not touch each other's servers, or
# anything else on the machine (hardening-1-0-rc2/REQ-140). So a server takes a
# port the OS picks as it binds, never a fixed one, and is stopped by its own
# pid, never by looking up who holds a port.
# ============================================================================

# The servers this run started and hasn't stopped. However the run ends,
# interrupted included, none is left running.
STARTED_PIDS=()
SERVERS_STARTED=0
stop_started_servers() {
  local pid
  for pid in ${STARTED_PIDS[@]+"${STARTED_PIDS[@]}"}; do
    kill "$pid" 2>/dev/null || true
  done
}
trap stop_started_servers EXIT

# ---------------------------------------------------------------------------
# Wait for a server this script started until it answers /up.
# Args: log pid [seconds]
#
# Returns 0 once it answers, with its port in SERVER_PORT; 1 when its process
# has exited or the deadline has passed. The deadline is SERVER_BOOT_TIMEOUT
# seconds, 120 unless set.
#
# The port comes from the line Puma logs once it is listening. If a Puma
# release words that line differently, every start fails here at the deadline,
# with the log shown.
#
# This was a fixed wait: 3 seconds, a look, 5 more, a look, and then "Server
# failed to start". A production boot on a loaded machine takes longer than 8
# seconds, and a server that was still booting failed its whole app
# (hardening-1-0-rc2/REQ-105). A server that dies is still reported at once.
# ---------------------------------------------------------------------------
wait_for_server() {
  local log=$1
  local pid=$2
  local deadline=${3:-${SERVER_BOOT_TIMEOUT:-120}}
  local started=$SECONDS

  while true; do
    SERVER_PORT=$(sed -n 's|^.*\* Listening on http://.*:\([0-9][0-9]*\)$|\1|p' "$log" 2>/dev/null | head -1)
    if [ -n "$SERVER_PORT" ] && curl -s -o /dev/null --max-time 5 "http://localhost:$SERVER_PORT/up" 2>/dev/null; then
      return 0
    fi
    kill -0 "$pid" 2>/dev/null || return 1
    # SECONDS counts whole seconds, so it can tick within moments of
    # `started`: -ge gave up as much as a second before the deadline. -gt
    # waits at least the deadline, and at most about a second more.
    [ $((SECONDS - started)) -gt "$deadline" ] && return 1
    sleep 0.5
  done
}

# ---------------------------------------------------------------------------
# Start an app's server and wait until it answers.
# Args: app_dir
#
# Returns 0 with SERVER_PORT and SERVER_PID set, or 1 with the end of the
# server's log shown and its process gone. Call it in the script's own shell,
# not in $(...): stop_server can only wait for a child.
# ---------------------------------------------------------------------------
start_server() {
  local app_dir=$1
  # A log per start: an app's second server must not be given the port in its
  # first server's "Listening" line.
  SERVERS_STARTED=$((SERVERS_STARTED + 1))
  local log="$app_dir/log/server-$SERVERS_STARTED.log"
  mkdir -p "$app_dir/log"

  log_step "Starting Rails server on a free port..."
  # Do NOT daemonize (-d): that can cause issues with DB connections and file
  # descriptor inheritance, and $! would not be the server.
  # exec: the subshell becomes the server, so $! is Puma's pid. Without it,
  # killing $! killed only the subshell and Puma kept running.
  (cd "$app_dir" && exec bin/rails server -p 0 > "$log" 2>&1) &
  SERVER_PID=$!
  STARTED_PIDS+=("$SERVER_PID")

  if ! wait_for_server "$log" "$SERVER_PID"; then
    log_error "Server failed to start"
    log_error "Server log:"
    tail -30 "$log" 2>/dev/null || true
    # KILL: a server that never answered may not answer TERM either
    stop_server "$SERVER_PID" KILL
    return 1
  fi
  log_success "Server running on port $SERVER_PORT (pid: $SERVER_PID)"
}

# ---------------------------------------------------------------------------
# Stop a server start_server started, and wait until it is gone.
# Args: pid [signal]
# ---------------------------------------------------------------------------
stop_server() {
  local stopped=$1
  kill -"${2:-TERM}" "$stopped" 2>/dev/null || true
  wait "$stopped" 2>/dev/null || true

  # Gone, so its pid can be another process's by the time the run ends
  local pid
  local running=()
  for pid in ${STARTED_PIDS[@]+"${STARTED_PIDS[@]}"}; do
    [ "$pid" = "$stopped" ] || running+=("$pid")
  done
  STARTED_PIDS=(${running[@]+"${running[@]}"})
}
