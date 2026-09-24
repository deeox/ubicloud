#!/bin/bash
# Starts foreman in the background, streaming logs to /var/log/foreman/foreman.log.
# Detects running foreman by process name instead of PID file.
#
# Usage: start-foreman.sh [--restart]
#   --restart  Stop any running foreman instance first, then start fresh.
#              Without this flag, exits early if foreman is already running.
#
# Returns only once the API is answering, so callers can use the API
# immediately. Override the wait with FOREMAN_READY_TIMEOUT (seconds).

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
WORKDIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
LOG_DIR="/var/log/foreman"
LOG_FILE="$LOG_DIR/foreman.log"

RESTART=false
for arg in "$@"; do
  [[ "$arg" == "--restart" ]] && RESTART=true
done

is_foreman_running() {
  pgrep -f "foreman: main" > /dev/null 2>&1
}

# `foreman start` backgrounds web/respirate/monitor and this script returned as
# soon as it was spawned, so callers continued while Puma was still binding.
# prepare-pg-ubicloud.sh runs this as its last step, and CI raced the gap: in
# run 34822079956 prepare "finished" at 08:24:59, both smoke-test attempts were
# refused at 08:25:02-03, and Puma reached "Listening on 0.0.0.0:3100" at
# 08:25:03. Block until the API answers instead.
wait_for_api() {
  local port="${PORT:-3100}"
  local timeout="${FOREMAN_READY_TIMEOUT:-120}"
  local deadline=$((SECONDS + timeout))

  echo "=== Waiting for the API on port $port ==="
  while [ "$SECONDS" -lt "$deadline" ]; do
    if curl -fsS -o /dev/null --max-time 3 "http://localhost:$port/"; then
      echo "API ready on port $port"
      return 0
    fi
    sleep 1
  done

  echo "Timed out after ${timeout}s waiting for the API on port $port" >&2
  echo "  tail -f $LOG_FILE" >&2
  return 1
}

stop_foreman() {
  if is_foreman_running; then
    echo "=== Stopping foreman ==="
    pkill -f "foreman: main" 2>/dev/null
    # Wait for it to exit
    for i in $(seq 1 10); do
      is_foreman_running || break
      sleep 1
    done
    # Force kill if still running
    if is_foreman_running; then
      pkill -9 -f "foreman: main" 2>/dev/null || true
    fi
    echo "Foreman stopped"
  fi
}

# If already running, either exit early or stop first
if is_foreman_running; then
  if [ "$RESTART" = true ]; then
    stop_foreman
  else
    echo "Foreman already running"
    echo "  tail -f $LOG_FILE"
    wait_for_api
    exit 0
  fi
fi

# Start foreman
sudo mkdir -p "$LOG_DIR"
sudo chown vscode:vscode "$LOG_DIR"
cd "$WORKDIR"
echo "=== Starting foreman (log: $LOG_FILE) ==="
# Run through mise so foreman gets the ruby mise.toml pins. A shell that activated
# before the config was trusted carries that ruby's bin directory on PATH ahead of
# the shims, and bare `bundle exec` then dies with Bundler::RubyVersionMismatch
# against a Gemfile pinning an exact version. Containers created before the
# entrypoint started trusting mise.toml still have such shells.
MISE_RUN=()
command -v mise > /dev/null 2>&1 && MISE_RUN=(mise exec --)
RACK_ENV=development PORT="${PORT:-3100}" "${MISE_RUN[@]}" bundle exec foreman start >> "$LOG_FILE" 2>&1 &
echo "Foreman started (PID: $!)"
echo "  tail -f $LOG_FILE"

# Set up logrotate config (idempotent)
sudo tee /etc/logrotate.d/foreman > /dev/null <<EOF
$LOG_FILE {
    daily
    rotate 7
    compress
    delaycompress
    missingok
    notifempty
    copytruncate
}
EOF

# Start cron for log rotation if not already running
if ! pgrep -x cron > /dev/null 2>&1; then
  echo "=== Starting cron for log rotation ==="
  sudo cron
fi

wait_for_api
