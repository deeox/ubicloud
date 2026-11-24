# frozen_string_literal: true

class Prog::DnsZone::DnsServerVmMetricsNexus < Prog::Base
  include OtelTokenMethods

  subject_is :vm, :sshable

  frame_reader :dns_server_id
  frame_accessor :metrics_config_digest, :otel_token_jwt

  OTELCOL_VERSION = "0.150.1"
  NODE_EXPORTER_VERSION = "1.11.1"
  KNOT_EXPORTER_VERSION = "3.5.3"

  # Frozen so Sshable#cmd accepts a string that interpolates only constants.
  INSTALL_METRICS_SCRIPT = <<~SH.freeze
    set -ueo pipefail
    metrics_dir=$(mktemp -d)
    trap 'rm -rf -- "$metrics_dir"' EXIT
    arch=$(dpkg --print-architecture)
    case "$arch" in
      amd64)
        knot_exporter_sha256=b2e8769de756abf5fc64f9d7e34d9bc1999b0a493cd6942b921d8a44eaa7f845
        otelcol_sha256=c8ded6c8dbe38e63b63fbfb86b5eff485ba91616254b58ae21dc71d03ba1b922
        node_exporter_sha256=9f5ea48e5bc7b656f8a91a32e7d7deb89f70f73dabd0d974418aca15f37d6810 ;;
      arm64)
        knot_exporter_sha256=2175bf1e4770a9dcfe236520cf7624fd8465201b5e0b5a4b160d5a136f4c0066
        otelcol_sha256=34a33b870e29d6b868ce3149ce9a1793bb49d33a4d85b7b3d9ac3e14bb4e2587
        node_exporter_sha256=ba1886efbd76cb96b0087c695ea8d1b9cb6e8aa946c996d744e9ee16c8e3591a ;;
    esac
    # The pinned exporter links libknot.so.16 independently of the daemon.
    if ! dpkg-query -W -f='${Status}' libknot16 2>/dev/null | grep -q '^install ok installed$'; then
      sudo apt-get update
      sudo apt-get -y install libknot16
    fi
    if ! test -e /usr/bin/knot-exporter; then
      curl -fsSL -o "$metrics_dir/knot-exporter.tar.gz" "https://github.com/CZ-NIC/knot-exporter/releases/download/v#{KNOT_EXPORTER_VERSION}/knot-exporter_linux_${arch}.tar.gz"
      echo "$knot_exporter_sha256  $metrics_dir/knot-exporter.tar.gz" | sha256sum --check --strict -
      tar -xzf "$metrics_dir/knot-exporter.tar.gz" -C "$metrics_dir" knot-exporter
      sudo cp "$metrics_dir/knot-exporter" /usr/bin/knot-exporter
    fi
    sudo chown knot:knot /usr/bin/knot-exporter
    sudo chmod 100 /usr/bin/knot-exporter
    if ! id otelcol > /dev/null 2>&1; then
      sudo adduser --disabled-password --gecos '' otelcol
    fi
    if ! sudo test -f /home/otelcol/otlp-export.token; then
      sudo -u otelcol touch /home/otelcol/otlp-export.token
    fi
    sudo chown otelcol:otelcol /home/otelcol/otlp-export.token
    sudo chmod 600 /home/otelcol/otlp-export.token
    if ! command -v otelcol-contrib > /dev/null; then
      curl -fsSL -o "$metrics_dir/otelcol-contrib.deb" "https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/v#{OTELCOL_VERSION}/otelcol-contrib_#{OTELCOL_VERSION}_linux_${arch}.deb"
      echo "$otelcol_sha256  $metrics_dir/otelcol-contrib.deb" | sha256sum --check --strict -
      sudo dpkg -i "$metrics_dir/otelcol-contrib.deb"
    fi
    if ! test -e /usr/bin/node_exporter; then
      curl -fsSL -o "$metrics_dir/node_exporter.tar.gz" "https://github.com/prometheus/node_exporter/releases/download/v#{NODE_EXPORTER_VERSION}/node_exporter-#{NODE_EXPORTER_VERSION}.linux-${arch}.tar.gz"
      echo "$node_exporter_sha256  $metrics_dir/node_exporter.tar.gz" | sha256sum --check --strict -
      tar -xzf "$metrics_dir/node_exporter.tar.gz" -C "$metrics_dir"
      sudo cp "$metrics_dir/node_exporter-#{NODE_EXPORTER_VERSION}.linux-${arch}/node_exporter" /usr/bin/node_exporter
    fi
    if ! id prometheus > /dev/null 2>&1; then
      sudo adduser --disabled-password --gecos '' prometheus
    fi
    sudo chown prometheus:prometheus /usr/bin/node_exporter
    sudo chmod 100 /usr/bin/node_exporter
  SH

  NODE_EXPORTER_UNIT = <<~UNIT
    [Unit]
    Description=Prometheus Node Exporter
    Wants=network-online.target
    After=network-online.target

    [Service]
    User=prometheus
    Group=prometheus
    Type=simple
    ExecStart=/usr/bin/node_exporter --web.listen-address=127.0.0.1:9100
    Restart=always

    [Install]
    WantedBy=multi-user.target
  UNIT

  KNOT_EXPORTER_UNIT = <<~UNIT
    [Unit]
    Description=Prometheus exporter for Knot DNS
    Wants=network-online.target
    After=network-online.target knot.service

    [Service]
    User=knot
    Group=knot
    Type=simple
    ExecStart=/usr/bin/knot-exporter -web-listen-addr 127.0.0.1 -web-listen-port 9433 -knot-socket-path /run/knot/knot.sock
    Restart=always
    RestartSec=5

    [Install]
    WantedBy=multi-user.target
  UNIT

  OTELCOL_UNIT_OVERRIDE = <<~UNIT
    [Unit]
    After=network-online.target
    StartLimitIntervalSec=0
    [Service]
    User=otelcol
    Group=otelcol
    Restart=always
    RestartSec=5
    WorkingDirectory=/home/otelcol
    ExecStart=
    ExecStart=/usr/bin/otelcol-contrib --config=/home/otelcol/otel-config.yaml --config=/home/otelcol/otel-config-override.yaml
  UNIT

  # A no-op base config, so only the override file drives the collector.
  OTEL_BASE_CONFIG = <<~OTEL_CONFIG_BASE
    service:
      pipelines:
        traces:
          receivers: [nop]
          exporters: [nop]
    receivers:
      nop:
    exporters:
      nop:
  OTEL_CONFIG_BASE

  def ds
    @ds ||= DnsServer[dns_server_id]
  end

  def metrics_wanted?
    Config.dns_otel_otlp_export_enabled && vm && ds && ds.vms_dataset.where(id: vm.id).any? && vm.location.otel_otlp_destination
  end

  def otel_token_audience
    vm.location.otel_otlp_destination.auth_audience
  end

  def otel_token_metadata
    {dns_server_id: ds.ubid, vm_id: vm.ubid}
  end

  label def configure_metrics
    pop "DNS metrics no longer needed" unless metrics_wanted?

    install_metrics_stack
    sshable.write_file("/home/otelcol/otel-config.yaml", OTEL_BASE_CONFIG, user: "otelcol")
    sshable.write_file("/home/otelcol/otel-config-override.yaml", otel_config_override, user: "otelcol")
    write_otel_token(self, timeout: 10)
    # The new token's lifetime may be shorter than the cached one's.
    self.otel_token_jwt = nil
    sshable.cmd("sudo systemctl enable node_exporter knot-exporter otelcol-contrib")
    # reload would not apply a changed unit, ExecStart drop-in or config file.
    sshable.cmd("sudo systemctl restart node_exporter knot-exporter otelcol-contrib")
    self.metrics_config_digest = desired_metrics_config_digest
    hop_wait_metrics
  end

  label def wait_metrics
    pop "DNS metrics no longer needed" unless metrics_wanted?
    if metrics_config_digest != desired_metrics_config_digest
      register_deadline("wait_metrics", 15 * 60, page: "warning", message: "apply the DNS metrics config")
      hop_configure_metrics
    end

    write_otel_token(self, timeout: 10) if otel_token_needs_refresh?
    nap 5 * 60
  end

  def desired_metrics_config_digest
    Digest::SHA256.hexdigest([
      INSTALL_METRICS_SCRIPT, NODE_EXPORTER_UNIT, KNOT_EXPORTER_UNIT, OTELCOL_UNIT_OVERRIDE, OTEL_BASE_CONFIG,
      otel_config_override,
      vm.location.otel_otlp_destination.auth_audience,
      Config.postgres_otel_otlp_export_jwt_oidc_provider_id,
    ].join)
  end

  def install_metrics_stack
    sshable.cmd(INSTALL_METRICS_SCRIPT)
    sshable.write_file("/etc/systemd/system/node_exporter.service", NODE_EXPORTER_UNIT)
    sshable.write_file("/etc/systemd/system/knot-exporter.service", KNOT_EXPORTER_UNIT)
    sshable.cmd("sudo mkdir -p /etc/systemd/system/otelcol-contrib.service.d")
    sshable.write_file("/etc/systemd/system/otelcol-contrib.service.d/override.conf", OTELCOL_UNIT_OVERRIDE)
    sshable.cmd("sudo systemctl daemon-reload")
  end

  def otel_config_override
    detector = vm.location.gcp? ? "gcp" : "ec2"
    auth_config = if Config.postgres_otel_otlp_export_jwt_oidc_provider_id
      <<AUTH
    auth:
      authenticator: bearertokenauth/otlp-export
AUTH
    else
      ""
    end

    <<OTEL_CONFIG_OVERRIDE
extensions:
  health_check:
    endpoint: 127.0.0.1:13133
  bearertokenauth/otlp-export:
    filename: "otlp-export.token"
  file_storage/state:
    directory: /home/otelcol/storage
    create_directory: true
    recreate: true
    compaction:
      directory: /home/otelcol/compaction
      on_start: true
      on_rebound: true
      rebound_needed_threshold_mib: 1024
      rebound_trigger_threshold_mib: 100
receivers:
  # /metrics can succeed while Knot is down; /health checks its control socket.
  httpcheck/knot_health:
    collection_interval: 30s
    targets:
      - endpoint: http://127.0.0.1:9433/health
        method: GET
        timeout: 5s
  prometheus/knot:
    config:
      scrape_configs:
        - job_name: knot
          scrape_interval: 30s
          static_configs:
            - targets: ['localhost:9433']
  prometheus/node:
    config:
      scrape_configs:
        - job_name: node
          scrape_interval: 30s
          static_configs:
            - targets: ['localhost:9100']
processors:
  transform/knot_health:
    metric_statements:
      - context: datapoint
        statements:
          # Keep the same status-class series when Knot fails or recovers.
          # The receiver otherwise changes http.status_code on these transitions.
          - delete_key(attributes, "http.status_code") where metric.name == "httpcheck.status"
  resourcedetection/cloud:
    detectors:
      - #{detector}
  resource/datagres:
    attributes:
      - key: service.source
        value: datagres
        action: upsert
  resource/ubiMetadata:
    attributes:
      - key: ubi.dns_server_ubid
        value: '#{ds.ubid}'
        action: upsert
      - key: ubi.vm_ubid
        value: '#{vm.ubid}'
        action: upsert
      - key: ubi.location
        value: '#{vm.location.name}'
        action: upsert
      - key: ubi.dns_server_ip
        value: '#{vm.ip4_string}'
        action: upsert
exporters:
  otlp/export_metrics:
    endpoint: #{vm.location.otel_otlp_destination.metrics_endpoint}
    compression: zstd
    timeout: 30s
    sending_queue:
      enabled: true
      storage: file_storage/state
      queue_size: 1000
#{auth_config}service:
  extensions:
    - health_check
    - file_storage/state
    - bearertokenauth/otlp-export
  pipelines:
    metrics:
      receivers:
        - httpcheck/knot_health
        - prometheus/knot
        - prometheus/node
      processors:
        - transform/knot_health
        - resource/datagres
        - resourcedetection/cloud
        - resource/ubiMetadata
      exporters:
        - otlp/export_metrics
  telemetry:
    resource:
      service.otelcol.location: 'dns_server'
      service.instance.id: '#{vm.ubid}'
      service.name: 'otel-vm-agent'
    logs:
      encoding: console
OTEL_CONFIG_OVERRIDE
  end
end
