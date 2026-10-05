FROM ubuntu:24.04

ARG DEBIAN_FRONTEND=noninteractive
ARG WORKSPACE_FOLDER_NAME=ubicloud

# Install system dependencies
RUN apt-get update --fix-missing && apt-get install -y --no-install-recommends \
    build-essential \
    ca-certificates \
    curl \
    git \
    gnupg \
    libffi-dev \
    libgmp-dev \
    libpq-dev \
    libreadline-dev \
    libssl-dev \
    libxml2-dev \
    libxslt1-dev \
    libyaml-dev \
    libz-dev \
    openssh-client \
    postgresql-client \
    psmisc \
    sudo \
    tzdata \
    wget \
    nano \
    unzip \
    vim \
    gh \
    jq \
    neovim \
    logrotate \
    cron \
    python3 \
    python3-pip \
    iproute2 \
    iputils-ping \
    net-tools \
    dnsutils \
    traceroute \
    nmap \
    tcpdump \
    netcat-openbsd \
    lsof \
    tmux \
    && rm -rf /var/lib/apt/lists/*

# Install AWS CLI (arch-aware)
RUN ARCH=$(uname -m) && curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-${ARCH}.zip" -o /tmp/awscliv2.zip \
    && unzip -q /tmp/awscliv2.zip -d /tmp && /tmp/aws/install && rm -rf /tmp/aws /tmp/awscliv2.zip

# Install Google Cloud CLI, for the GCP locations. Delegated to a script rather
# than inlined so an already-built container can install it without a rebuild.
COPY .devcontainer/scripts/install-gcloud.sh /tmp/install-gcloud.sh
RUN bash /tmp/install-gcloud.sh && rm -f /tmp/install-gcloud.sh

# Install otelcol-contrib (arch-aware) for spec/overrides/prog/postgres/postgres_server_nexus_spec.rb
ARG OTEL_VERSION=0.146.0
RUN ARCH=$(uname -m) && case "$ARCH" in x86_64) ARCH=amd64;; aarch64) ARCH=arm64;; esac \
    && curl -fsSL "https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/v${OTEL_VERSION}/otelcol-contrib_${OTEL_VERSION}_linux_${ARCH}.tar.gz" \
    | tar xz -C /usr/local/bin otelcol-contrib

# Install kubectl (arch-aware) for .devcontainer/scripts/wal-listener, which reads
# the dev datagres cells. Keep within one minor version of those EKS clusters.
ARG KUBECTL_VERSION=1.34.12
RUN curl -fsSLo /usr/local/bin/kubectl "https://dl.k8s.io/release/v${KUBECTL_VERSION}/bin/linux/$(dpkg --print-architecture)/kubectl" \
    && chmod 0755 /usr/local/bin/kubectl

# Install Docker CLI ("docker outside of docker" — daemon stays on the host;
# the socket is bind-mounted in via docker-compose.yml). vscode user has
# passwordless sudo, so docker is invoked as `sudo docker ...` to sidestep
# host-vs-container docker-group GID mismatch.
RUN install -m 0755 -d /etc/apt/keyrings \
    && curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg \
    && chmod a+r /etc/apt/keyrings/docker.gpg \
    && . /etc/os-release \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" \
    > /etc/apt/sources.list.d/docker.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends docker-ce-cli docker-buildx-plugin \
    && rm -rf /var/lib/apt/lists/*

# Create non-root vscode user. USER_UID is empty by default (useradd picks the
# uid); set it to the host uid when the container runtime does not remap
# bind-mount ownership (podman machine on macOS), otherwise the workspace is
# read-only for vscode. An existing user holding that uid is removed first.
ARG USER_UID=
RUN if [ -n "${USER_UID}" ] && getent passwd "${USER_UID}" > /dev/null; then \
      userdel -r "$(getent passwd "${USER_UID}" | cut -d: -f1)"; \
    fi \
    && useradd -m -s /bin/bash ${USER_UID:+-u "${USER_UID}"} vscode \
    && echo "vscode ALL=(ALL) NOPASSWD:ALL" >> /etc/sudoers \
    && usermod -aG root vscode

USER vscode
WORKDIR /home/vscode

# Install mise (tool versions are synced from mise.toml in a later step)
RUN curl https://mise.run | sh \
    && echo 'eval "$(/home/vscode/.local/bin/mise activate bash)"' >> /home/vscode/.bashrc

# Use mise shims for version-independent PATH
ENV PATH="/home/vscode/.local/share/mise/shims:/home/vscode/.local/bin:${PATH}" \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    MISE_TRUSTED_CONFIG_PATHS=/workspaces

WORKDIR /workspaces/${WORKSPACE_FOLDER_NAME}

# --- Tool version boundary (mise.toml is the single source of truth) ---
# Installs ruby/nodejs/golang/victoria-metrics via mise plus bundler+foreman.
# Invalidates the cache below whenever mise.toml/mise.lock or the sync script changes.
COPY --chown=vscode:vscode mise.toml mise.lock ./
COPY --chown=vscode:vscode .devcontainer/scripts/sync-tool-versions.sh .devcontainer/scripts/sync-tool-versions.sh
RUN bash .devcontainer/scripts/sync-tool-versions.sh

# Install Node dependencies (cached unless package.json changes)
COPY --chown=vscode:vscode package.json package-lock.json ./
RUN npm install

# Install Claude Code globally
RUN npm install -g @anthropic-ai/claude-code

# Install Ruby dependencies (cached unless Gemfile changes)
COPY --chown=vscode:vscode Gemfile Gemfile.lock ./
RUN bundle install

# Copy app source and generate .env.rb
COPY --chown=vscode:vscode . .
RUN rake overwrite_envrb

COPY --chown=vscode:vscode .devcontainer/entrypoint.sh /usr/local/bin/entrypoint.sh
ENTRYPOINT ["entrypoint.sh"]
CMD ["sleep", "infinity"]
