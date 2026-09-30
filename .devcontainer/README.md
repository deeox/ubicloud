# Devcontainer Setup

## Usage

1. Open folder in devcontainer in VSCode or Cursor

1. Run prepare script
    ```bash
        .devcontainer/scripts/prepare-pg-ubicloud.sh
    ```

    The script will login against GitHub and AWS.    

    It also registers the GCP location `gcp-us-east4-cell-0`, which needs an
    interactive `gcloud auth application-default login` the first time. To set up
    an AWS-only onebox, skip GCP:

    ```bash
        .devcontainer/scripts/prepare-pg-ubicloud.sh --no-gcp
    ```

    `ENABLE_GCP=false` in the container environment does the same thing without a
    flag, and additionally drops the GCP entries from `env-overrides.rb`. The E2E
    CI workflow sets both, because GCP provisioning is not stable enough yet to
    gate a run on.

1. Follow foreman logs

    Foreman is started automatically by the prepare script.
    To follow the logs:

    ```bash
        tail -f /var/log/foreman/foreman.log
    ```

### Claude Code

Claude code can be run inside devcontainer

```bash
    claude
```

use skill /ubicloud-onebox to interact with onebox

To use your Anthropic API key across all devcontainers, first create one at https://console.anthropic.com/settings/keys, then add it to your shell profile (`~/.zshrc`):

```bash
export ANTHROPIC_API_KEY="sk-ant-your-key-here"
```

The devcontainer picks it up automatically via `docker-compose.yml`. No need to log in again inside the container.

### Or use Pry

```bash
    bundle exec bin/pry
```

### Environment overrides

`.devcontainer/env-overrides.rb` is loaded by the container entrypoint and can be used to override configuration values. Changes to this file take effect on container restart — no rebuild required.

### Restart foreman if needed

```bash
    .devcontainer/scripts/start-foreman.sh --restart
```

### Connect to PG instance

```bash
    .devcontainer/scripts/ssh-pg.sh <server-name> <instance-index>
```

## Running Multiple Devcontainers Simultaneously (Test Mode)

1. Install devcontainer cli 
    ```bash
        brew install devcontainer
    ``` 

1. Each devcontainer instance needs a unique host port. By default port `3100` is used. To run a second instance on a different port.

   Start the container manually with a unique port and project name before opening VS Code:
    ```bash
    HOST_PORT=3101 COMPOSE_PROJECT_NAME=clickgres2 devcontainer up --workspace-folder .
    ```
    `COMPOSE_PROJECT_NAME` scopes all named volumes to the project, so each instance gets fully isolated data (`clickgres2_postgres-data`, etc.).

1. Open the VS Code and select "Attach to Running Container"

1. Navigate to the specific code folder under /workspaces/

1. To stop a specific instance:
    ```bash
    HOST_PORT=3101 COMPOSE_PROJECT_NAME=clickgres2 docker compose -f .devcontainer/docker-compose.yml down
    ```

## Podman on macOS (workspace not writable)

Podman machine mounts the workspace over virtiofs without remapping file
ownership, so the in-container `vscode` user (uid 1000) cannot write to files
owned by your macOS user and the entrypoint fails with `Permission denied` on
`.env.rb`. Build the image with the `vscode` uid set to your host uid:

```bash
USER_UID=$(id -u) devcontainer up --workspace-folder .
```

Pass the same `USER_UID` to every later `devcontainer up` / `docker compose`
invocation for that instance, otherwise compose will rebuild the image with the
default uid.

Podman machine also needs macOS permission to read the folder. If reads fail
with `Operation not permitted` and the workspace lives under `~/Documents`,
grant Podman Desktop access in System Settings > Privacy & Security > Files and
Folders (Documents Folder).

## Teardown

### Stop containers

```bash
docker compose -f .devcontainer/docker-compose.yml down
```

### Full reset (remove volumes)

> **WARNING:** Delete all PostgresResource objects before running this, or AWS resources will leak. Use the `/ubicloud-onebox` Claude skill to delete them and confirm none remain.

```bash
docker compose -f .devcontainer/docker-compose.yml down -v
```


