#!/bin/bash
set -e

MARKER_FILE="/tmp/.container_initialized"

# Copy host .gitconfig if it was mounted as a file (Docker creates a directory if the host file doesn't exist)
if [ -f /tmp/.host-gitconfig ]; then
  cp /tmp/.host-gitconfig /home/vscode/.gitconfig
  chown vscode:vscode /home/vscode/.gitconfig
fi

# Fix git worktree paths: the .git file may reference a host path that doesn't
# exist inside the container.  Rewrite it to the container-local /workspaces path.
GIT_FILE="$(pwd)/.git"
if [ -f "$GIT_FILE" ]; then
  HOST_GITDIR=$(awk '{print $2}' "$GIT_FILE")
  # e.g. /Users/user/code/ubicloud/.git/worktrees/name → ubicloud/.git/worktrees/name
  REL_GITDIR=$(echo "$HOST_GITDIR" | awk -F'/.git/' '{print $1}' | xargs basename)
  CONTAINER_GITDIR="/workspaces/${REL_GITDIR}/.git/worktrees/$(basename "$(pwd)")"
  if [ -d "$CONTAINER_GITDIR" ]; then
    echo "gitdir: $CONTAINER_GITDIR" > "$GIT_FILE"
    echo "Fixed .git worktree pointer → $CONTAINER_GITDIR"
  fi
fi

# Trust this checkout's mise.toml before any shell activates.
#
# MISE_TRUSTED_CONFIG_PATHS is set in the image, but it does not reach the shells
# VS Code starts, so mise treats mise.toml as untrusted, falls back to whatever
# global ruby it has, and `mise activate` then puts that version's bin directory
# on PATH ahead of the shims. Every later `bundle exec` in this container resolves
# to the wrong ruby -- against a Gemfile that pins an exact version, foreman and
# rake fail outright with Bundler::RubyVersionMismatch.
#
# Trusting the file here makes activation resolve mise.toml's version instead, and
# installing it means the first shell does not race a compile.
if command -v mise > /dev/null 2>&1 && [ -f "mise.toml" ]; then
  echo "=== Trusting mise.toml and installing pinned tools ==="
  mise trust "$(pwd)/mise.toml" || true
  mise install || true
fi

# Generate .env.rb only if it doesn't exist (preserves encryption keys across
# container restarts so existing DB data remains decryptable).
if [ ! -f ".env.rb" ]; then
  echo "=== Generating .env.rb ==="
  rake overwrite_envrb
else
  echo "=== .env.rb already exists, preserving encryption keys ==="
fi

# Every start, not just the first: rewrites the marked block so overrides added
# to env-overrides.rb after this container was created still reach .env.rb.
echo "=== Syncing env-overrides.rb into .env.rb ==="
.devcontainer/scripts/sync-env-overrides.sh

# Run once on first start (equivalent to postCreateCommand)
if [ ! -f "$MARKER_FILE" ]; then
  echo "=== First start: initializing sql users and databases ==="
  psql -U postgres -d postgres -f ch-internal/scripts/create-users.sql || true
  psql -U postgres -d postgres -f ch-internal/scripts/create-db.sql || true
  bundle exec rake 'setup_database[development,false]'
  bundle exec rake 'setup_database[test,true]'
  touch "$MARKER_FILE"
fi

# Run on every start (equivalent to postStartCommand)
echo "=== Setting up databases ==="
bundle exec rake dev_up
npm ci
npm run prod

# Start foreman in background (idempotent — skips if already running)
echo "=== Starting foreman in background ==="
.devcontainer/scripts/start-foreman.sh || true

echo ""
echo "========================================"
echo "  Container is ready!"
echo "========================================"
echo ""
echo "  Connect in a new terminal (if not running in devcontainer):"
echo "    docker compose -f .devcontainer/docker-compose.yml exec app bash"
echo ""
echo "  Run the setup script (first time only):"
echo "    .devcontainer/scripts/prepare-pg-ubicloud.sh"
echo ""
echo "  Refresh AWS credentials:"
echo "    aws sso login --profile=pg-dev-postgresqladmindev"
echo ""
echo "  Foreman starts automatically. To follow logs:"
echo "    tail -f /var/log/foreman/foreman.log"
echo ""
echo "========================================"

# Execute the passed command (sleep infinity, bash, etc.)
exec "$@"
