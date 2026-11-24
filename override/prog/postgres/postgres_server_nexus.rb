# frozen_string_literal: true

require "yaml"

class Prog::Postgres::PostgresServerNexus
  label :setup_otel_collector
  label :setup_bcache
  label :setup_cache
  label :connect_listener

  frame_accessor :otel_token_jwt, :wal_shadow_switchover, :wal_shadow_deadline, :wal_mount_size_gib, :listener_next_label

  # old primary is already fenced, so a stuck walshadow must not hold the database down
  WAL_SHADOW_PROMOTION_GATE_TIMEOUT = 2 * 60

  module PrependClassMethods
    # Replaces upstream's data volume request with one per configured network
    # volume, in stripe order.
    def storage_volumes(postgres_resource)
      volumes = super
      return volumes unless postgres_resource.network_backed?

      data = volumes.pop
      volumes + PostgresStorageConfiguration.network_volume_specs(postgres_resource.storage_configuration).map do |spec|
        data.merge(
          size_gib: spec[PostgresStorageConfiguration::JsonField::SIZE_GIB],
          network_volume_type: spec[PostgresStorageConfiguration::JsonField::VOLUME_TYPE],
          provisioned_iops: spec[PostgresStorageConfiguration::JsonField::IOPS],
          provisioned_throughput_mibps: spec[PostgresStorageConfiguration::JsonField::THROUGHPUT_MIBPS],
          storage_configuration_id: postgres_resource.storage_configuration_id,
          storage_configuration_volume: spec[PostgresStorageConfiguration::JsonField::ID],
        )
      end
    end
  end

  module PrependMethods
    include OtelTokenMethods

    # While the primary is unavailable, keep the sync_wal_listener listener's tail durable in S3
    # and its persisted frontier fresh, so recovery_decision's down-listener floor stays
    # authoritative even if the listener dies too, and so total loss (no candidate ever
    # promotes) still gets an explicit flush.
    def unavailable
      resource.wal_listener&.incr_flush_frontier if postgres_server.is_representative
      super
    end

    # Once standby's synchronized - re-apply wal listener to ensure placement in the
    # correct availability zone.
    def wait_synchronization
      flow_control = catch(:prog_return) { super }
      resource.wal_listener&.incr_reconcile_cr if flow_control.is_a?(Prog::Base::Hop) && flow_control.new_label == "wait"
      throw(:prog_return, flow_control)
    end

    def prepare_taking_over
      gate_wal_shadow_promotion
      prepare_listener_recovery
      super
    end

    # sync_wal_listener failover recovery: pick recovery_mode before the generic promote flow.
    #   - default: the streaming standby holds every acked commit.
    #   - listener_dr_tail: the listener flushes its tail to S3 and configure recovery
    #     to use it.
    #   - wait: the frontier can't be confirmed yet leads the standby -> block
    def prepare_listener_recovery
      register_deadline("wait", 10 * 60, message: "confirm the WAL listener recovery point")
      if !postgres_server.read_replica? && (listener = resource.wal_listener)
        standby_lsn = postgres_server.run_query("SELECT COALESCE(pg_last_wal_receive_lsn(), pg_last_wal_replay_lsn(), '0/0'::pg_lsn)::text").chomp
        mode, recovery_floor = listener.recovery_decision(standby_lsn:)
        # Emit the chosen mode: this is the only record of WHY a failover took the
        # plain-promote fastpath vs a dr-tail recovery vs blocking, and the failover
        # tests assert on it (the default branch is otherwise silent).
        Clog.emit("sync_wal_listener prepare_taking_over recovery_mode=#{mode}", {
          ubid: postgres_server.ubid,
          # The resource ubid is what the failover tests key on to scope a run: the
          # control-plane log is global, so without it a concurrent cluster's failover
          # is indistinguishable from this one's.
          resource_ubid: resource.ubid,
          listener_ubid: listener.ubid,
          recovery_mode: mode.to_s,
          standby_lsn:,
          recovery_floor:,
        })
        case mode
        when :listener_dr_tail then set_listener_dr_tail_recovery(recovery_floor)
        when :blocked then nap 5
        else unset_listener_dr_tail_recovery
        end
      end
    end

    # Set in the same step as super's timeline switch, so the listener's CR gets the new bucket.
    def finalize_taking_over
      resource.wal_listener&.incr_update_primary
      super
    end

    # Configure listener_dr_tail recovery on the candidate.
    def set_listener_dr_tail_recovery(target_lsn)
      sshable = postgres_server.vm.sshable
      sshable.cmd("sudo install -d -m 0755 /var/lib/postgresql/walg-tail")
      sshable.cmd("sudo tee /var/lib/postgresql/walg-tail/.target_lsn > /dev/null", stdin: "#{target_lsn}\n")
      sshable.cmd("sudo tee /var/lib/postgresql/walg-tail/recovery_mode > /dev/null", stdin: "listener_dr_tail\n")
    end

    # Clear any listener_dr_tail markers so a default-mode promote is a plain pg_promote
    # even on a VM previously promoted via listener_dr_tail.
    def unset_listener_dr_tail_recovery
      postgres_server.vm.sshable.cmd("sudo rm -f /var/lib/postgresql/walg-tail/recovery_mode /var/lib/postgresql/walg-tail/.target_lsn")
    end

    def prepare_for_planned_take_over
      pause_wal_shadow
      super
    end

    # walshadow does not support unplanned promotion, see its docs/failover.md
    def prepare_for_unplanned_take_over
      self.wal_shadow_switchover = "restart" if wal_shadow_follows_promotion?
      super
    end

    def gate_wal_shadow_promotion
      return unless %w[paused repointed].include?(wal_shadow_switchover) && (ws = resource.postgres_wal_shadow)

      unless wal_shadow_deadline
        self.wal_shadow_deadline = Time.now.to_i + WAL_SHADOW_PROMOTION_GATE_TIMEOUT
        # gate waits come on top of take over's own budget
        register_deadline("backfill_wal_archive", WAL_SHADOW_PROMOTION_GATE_TIMEOUT + 5 * 60, allow_extension: true, message: "pass the walshadow promotion gate")
      end
      begin
        # repoint while target is still in recovery, so walshadow checks replay on it
        if wal_shadow_switchover == "paused"
          ws.switchover_repoint(postgres_server)
          self.wal_shadow_switchover = "repointed"
        end
        if ws.promotion_ready?
          # recorded, so a later re-entry cannot re-poll a gate that already
          # opened and fall through to the page on a transient failure
          self.wal_shadow_switchover = "gate_open"
          return
        end
      rescue *Sshable::SSH_CONNECTION_ERRORS, Sshable::SshError, ChConfig::ParseError => e
        Clog.emit("walshadow promotion gate unreadable", Util.exception_to_hash(e, into: {server_ubid: postgres_server.ubid}))
      end

      nap 1 if Time.now.to_i < wal_shadow_deadline

      Prog::PageNexus.assemble("Walshadow switchover gate did not open before promotion on #{ws.ubid}",
        ["WalShadowSwitchoverGateTimeout", ws.id], [ws.ubid, resource.ubid], resource_id: ws.id)
      # promoting past a closed gate forks below walshadow's position
      self.wal_shadow_switchover = "restart"
    end

    # super hops only once promote succeeds, naps otherwise
    def taking_over
      flow_control = catch(:prog_return) { super }
      if flow_control.is_a?(Prog::Base::Hop)
        finish_wal_shadow_switchover
        # Connect in a step of its own: if it raises, only the connect is retried,
        # and the promote bookkeeping above is already saved.
        if resource.wal_listener
          self.listener_next_label = flow_control.new_label
          hop_connect_listener
        end
      end
      throw(:prog_return, flow_control)
    end

    # The promoted server's commits already wait for the listener, so point it here now.
    # The listener creates its own slot when it connects. Then carry on where taking_over was going.
    def connect_listener
      next_label = listener_next_label
      resource.wal_listener&.connect(host: postgres_server.vm.ip4_string)
      delete_from_stack("listener_next_label")
      dynamic_hop(next_label.to_sym)
    end

    # walshadow cannot follow a major upgrade's new system identifier, and a read
    # replica takeover promotes nothing
    def wal_shadow_follows_promotion?
      resource.postgres_wal_shadow && !postgres_server.read_replica? && version == resource.version
    end

    # walshadow crosses a planned promotion only when paused before fence, see its
    # docs/failover.md, otherwise it is rebuilt once promotion is done
    def pause_wal_shadow
      return unless wal_shadow_follows_promotion?

      self.wal_shadow_switchover = "restart"
      ws = resource.postgres_wal_shadow
      # still provisioning against old primary
      return unless ws.strand.label == "wait"

      ws.switchover_pause
      self.wal_shadow_switchover = "paused"
    rescue *Sshable::SSH_CONNECTION_ERRORS, Sshable::SshError => e
      Clog.emit("walshadow pause failed, rebuilding after promotion", Util.exception_to_hash(e, into: {server_ubid: postgres_server.ubid}))
    end

    def finish_wal_shadow_switchover
      ws = resource.postgres_wal_shadow
      case wal_shadow_switchover
      when "repointed", "gate_open" then ws&.incr_resume
      when "restart" then ws&.incr_restart
      end
      ws&.incr_configure_otel
      delete_from_stack("wal_shadow_switchover", "wal_shadow_deadline")
    end

    def mount_data_disk
      hop_setup_cache if postgres_server.network_backed?
      super
    end

    # nofail lets boot reach the unit that assembles the cache device.
    def data_mount_options
      return super unless postgres_server.network_backed?
      # jolt's unit creates the mapped device /dat lives on.
      postgres_server.jolt_cache? ? "#{super},nofail,x-systemd.requires=ubicloud-jolt.service" : "#{super},nofail"
    end

    BCACHE_DEVICE = "/dev/bcache0"
    JOLT_DEVICE = "/dev/mapper/jolt-dat"
    # ext4's 4 KiB blocks in a GiB.
    BLOCKS_PER_GIB = 1024**3 / 4096

    # A strand provisioning across the deploy that added setup_cache can
    # still sit at this label.
    # TODO: drop setup_bcache once no strand can be at it.
    def setup_bcache
      hop_setup_cache
    end

    # Runs the cache's assembler, then formats and mounts the device it maps.
    def setup_cache
      jolt = postgres_server.jolt_cache?
      unit, script, device = jolt ? ["setup_jolt", "postgres/bin/setup-jolt", JOLT_DEVICE] : ["setup_bcache", "postgres/bin/setup-bcache", BCACHE_DEVICE]
      case vm.sshable.d_check(unit)
      when "Succeeded"
        case vm.sshable.d_check("format_disk")
        when "Succeeded"
          jolt ? mount_dat_by_path(device) : mount_data_device(device)
          self.wal_mount_size_gib = postgres_server.measure_wal_mount_size_gib
          hop_run_init_script
        when "Failed", "NotStarted"
          vm.sshable.d_run("format_disk", "sudo", "mkfs", "--type", "ext4", device)
        end
      when "Failed", "NotStarted"
        glob = postgres_server.instance_store_device_glob
        args = if jolt
          [glob, postgres_server.jolt_profile, postgres_server.jolt_chunk_n.to_s, *postgres_server.network_device_paths]
        else
          [postgres_server.data_volumes.find(&:network_volume_id).device_path, glob]
        end
        vm.sshable.d_run(unit, "sudo", script, *args)
      end

      nap 5
    end

    # jolt's mapped device shares its backing volume's filesystem UUID;
    # mount /dat by device path so a UUID lookup cannot bypass the cache.
    def mount_dat_by_path(device)
      # ext4 reserves 5% for root by default; cap it at 50 GiB, as upstream does.
      reserve_blocks = [(postgres_server.storage_size_gib * BLOCKS_PER_GIB * 0.05).to_i, 50 * BLOCKS_PER_GIB].min
      vm.sshable.cmd("sudo postgres/bin/mount-dat-by-path :device :reserve_blocks :options", device:, reserve_blocks:, options: data_mount_options)
    end

    # configure_metrics already sets up log collection in our fork, so the
    # upstream configure-logs daemon command is a no-op. Run `true` so the
    # daemonizer marker exists and super's success branch hops as normal.
    def configure_logs
      Clog.emit("configure_logs skipped; logs handled by configure_metrics")
      vm.sshable.d_run("configure_logs", "true")
      super
    end

    # Super's success path rewrites pg_hba.conf → re-lock via the post-success Hop.
    # Base progs signal control flow with throw(:prog_return, ...) (Hop/Nap/Exit),
    # not exceptions, so intercept the throw, re-lock on a Hop, then re-throw so the
    # strand runner still processes the transition.
    def configure
      register_deadline("wait", 10 * 60, message: "finish configuring")
      flow_control = catch(:prog_return) { super }
      reapply_lockout_if_still_deactivated if flow_control.is_a?(Prog::Base::Hop)
      throw(:prog_return, flow_control)
    end

    # Refresh + dataset-query: cached association can lag the concurrent resource-strand writes.
    def reapply_lockout_if_still_deactivated
      pg = postgres_server.resource.refresh
      return unless pg.project.get_ff_chc_postgres_deactivate_lockout
      return unless pg.deactivate_requested?
      return if pg.semaphores_dataset.where(name: "mark_billing_activated").any?
      postgres_server.apply_lockout
    end

    def setup_otel_collector
      register_deadline("bootstrap_rhizome", 2 * 60, message: "set up the OpenTelemetry collector")
      setup_otel
      vm.sshable.cmd("sudo systemctl enable --now otelcol-contrib")
      vm.sshable.cmd("sudo systemctl reload otelcol-contrib || sudo systemctl restart otelcol-contrib")
      hop_bootstrap_rhizome
    end

    # Clickhouse override metrics collectors.
    def setup_override_metrics
      write_availability_service = <<SERVICE
[Unit]
Description=Postgres Write-Availability Probe
After=postgresql.service

[Service]
Type=oneshot
User=ubi_monitoring
# Same privilege model as pg-collect-metrics
AmbientCapabilities=CAP_DAC_READ_SEARCH
NoNewPrivileges=true
TimeoutStartSec=9s
ExecStart=/usr/bin/env ruby /home/ubi/postgres/bin/collect-pg-write-availability
StandardOutput=journal
StandardError=journal
SERVICE
      vm.sshable.write_file("/etc/systemd/system/pg-write-availability.service", write_availability_service)

      write_availability_timer = <<TIMER
[Unit]
Description=Run Postgres Write-Availability Probe periodically

[Timer]
OnBootSec=30s
OnUnitActiveSec=10s
AccuracySec=1s

[Install]
WantedBy=timers.target
TIMER
      vm.sshable.write_file("/etc/systemd/system/pg-write-availability.timer", write_availability_timer)

      vm.sshable.write_file("/etc/systemd/system/pgbouncer-metrics.service", <<SERVICE)
[Unit]
Description=PgBouncer Metrics Collection

[Service]
Type=oneshot
User=ubi_monitoring
# Same privilege model as pg-collect-metrics
AmbientCapabilities=CAP_DAC_READ_SEARCH
NoNewPrivileges=true
# The collector probes every instance at once, each bounded at 3s.
TimeoutStartSec=15s
ExecStart=/usr/bin/env ruby /home/ubi/postgres/bin/collect-pgbouncer-metrics #{postgres_server.pgbouncer_instances}
StandardOutput=journal
StandardError=journal
SERVICE

      vm.sshable.write_file("/etc/systemd/system/pgbouncer-metrics.timer", <<TIMER)
[Unit]
Description=Run PgBouncer Metrics Collection periodically

[Timer]
OnBootSec=30s
OnUnitActiveSec=30s
AccuracySec=1s

[Install]
WantedBy=timers.target
TIMER

      # The file is always current: jolt-status-prom reports a failed dmsetup
      # in it (jolt_status_up 0) rather than exiting nonzero. Root writes in
      # its own directory and renames into place because ubi_monitoring owns
      # node_exporter's, and root writing there could follow a planted link.
      vm.sshable.write_file("/etc/systemd/system/jolt-metrics.service", <<SERVICE)
[Unit]
Description=jolt status export for node_exporter

[Service]
Type=oneshot
StateDirectory=jolt-metrics
StateDirectoryMode=0700
TimeoutStartSec=15s
ExecStart=/bin/sh -c '/usr/local/sbin/jolt-status-prom jolt-dat > /var/lib/jolt-metrics/jolt.prom && mv -fT /var/lib/jolt-metrics/jolt.prom /var/lib/node_exporter/jolt.prom'
SERVICE

      vm.sshable.write_file("/etc/systemd/system/jolt-metrics.timer", <<TIMER)
[Unit]
Description=Export jolt status periodically

[Timer]
OnBootSec=30s
OnUnitActiveSec=30s
AccuracySec=1s

[Install]
WantedBy=timers.target
TIMER

      vm.sshable.write_file("/etc/systemd/system/pg-sample@.service", <<SERVICE)
[Unit]
Description=Postgres sample %i
After=postgresql.service

[Service]
Type=oneshot
User=ubi_monitoring
Group=otelcol
AmbientCapabilities=CAP_DAC_READ_SEARCH
NoNewPrivileges=true
StateDirectory=pg-samples/%i
StateDirectoryMode=0750
UMask=0027
Environment="PGOPTIONS=-c statement_timeout=3000 -c lock_timeout=100"
TimeoutStartSec=20s
SyslogLevel=notice
LogLevelMax=notice
ExecStart=/usr/bin/env ruby /home/ubi/postgres/bin/pg-sample %i
SERVICE

      vm.sshable.write_file("/etc/systemd/system/pg-sample@.timer", <<TIMER)
[Unit]
Description=Run Postgres sample %i periodically

[Timer]
OnBootSec=30s
OnUnitActiveSec=30s
AccuracySec=1s

[Install]
WantedBy=timers.target
TIMER

      vm.sshable.cmd("sudo mkdir -p /etc/systemd/system/pg-sample@pg_advisor.timer.d /etc/systemd/system/pg-sample@pg_advisor.service.d")
      # An empty OnUnitActiveSec= clears all inherited timer settings, OnBootSec included.
      vm.sshable.write_file("/etc/systemd/system/pg-sample@pg_advisor.timer.d/override.conf", <<TIMER)
[Timer]
OnUnitActiveSec=
OnBootSec=30s
OnUnitActiveSec=1h
TIMER
      # Customer roles can shadow catalog functions from public; client PGOPTIONS override ALTER DATABASE ... SET search_path.
      # DateStyle and TimeZone keep the ::text timestamps ISO and UTC whatever a database sets.
      # PGCONNECT_TIMEOUT bounds a hung connection attempt, so one stuck database cannot hold the run until TimeoutStartSec.
      vm.sshable.write_file("/etc/systemd/system/pg-sample@pg_advisor.service.d/override.conf", <<SERVICE)
[Service]
Environment="PGOPTIONS=-c statement_timeout=10000 -c lock_timeout=2000 -c default_transaction_read_only=on -c search_path=pg_catalog -c DateStyle=ISO -c TimeZone=UTC"
Environment="PGCONNECT_TIMEOUT=10"
TimeoutStartSec=10min
SERVICE

      vm.sshable.cmd("sudo systemctl daemon-reload")
      vm.sshable.cmd("sudo systemctl enable --now pg-write-availability.timer")
      if Config.postgres_pgbouncer_metrics_enabled && resource.pgbouncer_metrics_enabled?
        vm.sshable.cmd("sudo systemctl enable --now pgbouncer-metrics.timer")
      else
        vm.sshable.cmd("sudo systemctl disable --now pgbouncer-metrics.timer")
        vm.sshable.cmd("sudo systemctl stop pgbouncer-metrics.service")
        vm.sshable.cmd("sudo rm -f /var/lib/node_exporter/pgbouncer.prom")
      end
      if postgres_server.jolt_cache?
        vm.sshable.cmd("sudo systemctl enable --now jolt-metrics.timer")
      else
        vm.sshable.cmd("sudo systemctl disable --now jolt-metrics.timer")
        vm.sshable.cmd("sudo systemctl stop jolt-metrics.service")
        vm.sshable.cmd("sudo rm -f /var/lib/node_exporter/jolt.prom")
      end
      {
        "pg_blocking" => Config.postgres_pg_blocking_sampling_enabled && resource.blocking_queries_enabled?,
        "pg_advisor" => Config.postgres_pg_advisor_sampling_enabled && resource.performance_advisor_enabled? && !postgres_server.read_replica?,
      }.each do |sample, enabled|
        if Config.postgres_otel_otlp_export_enabled && enabled
          vm.sshable.cmd("sudo systemctl enable --now pg-sample@:sample.timer", sample:)
        else
          vm.sshable.cmd("sudo systemctl disable --now pg-sample@:sample.timer", sample:)
          # A running sample would recreate the metric removed below.
          vm.sshable.cmd("sudo systemctl stop pg-sample@:sample.service", sample:)
          # Otherwise node_exporter exports a stale success time forever.
          vm.sshable.cmd("sudo rm -f /var/lib/node_exporter/pg_sample_:sample.prom", sample:)
        end
      end
    end

    def setup_otel
      tag_attributes = postgres_server.resource.tags.filter { |tag| tag["key"].start_with? "chc_" }.map { |tag|
        safe_key = tag["key"].gsub(/[^a-zA-Z0-9_]/, "_")
        safe_value = tag["value"].gsub("'", "''")

        <<TAG_ATTR.chomp
      - key: ubi.postgres_resource_tags_label_#{safe_key}
        value: '#{safe_value}'
        action: upsert
TAG_ATTR
      }.join("\n")

      auth_config = if Config.postgres_otel_otlp_export_jwt_oidc_provider_id
        <<AUTH
    auth:
      authenticator: bearertokenauth/otlp-export
AUTH
      else
        ""
      end

      destination = postgres_server.resource.otel_otlp_destination

      pg_samples_receiver = if Config.postgres_pg_blocking_sampling_enabled || Config.postgres_pg_advisor_sampling_enabled
        <<RECEIVER.chomp
  filelog/pg_samples:
    include:
      - /var/lib/pg-samples/*/*.json
    start_at: beginning
    storage: file_storage/state
    retry_on_failure:
      enabled: true
      # Retries must end before pg-sample prunes unread files after 1h.
      max_elapsed_time: 30m
    include_file_name: false
    include_file_path: true
    operators:
      - type: regex_parser
        parse_from: attributes["log.file.path"]
        regex: '^/var/lib/pg-samples/(?P<otel_logs_receiver>[^/]+)/'
        parse_to: resource
      - type: remove
        field: attributes["log.file.path"]
RECEIVER
      end

      # TODO add on_truncate: read_whole_file on file_log receiver once an applicable version is available
      vm.sshable.write_file("/home/otelcol/otel-config-override.yaml", <<OTEL_CONFIG_OVERRIDE, user: "otelcol")
extensions:
  health_check:
    endpoint: 0.0.0.0:13133
  bearertokenauth/otlp-export:
    filename: "otlp-export.token"
  file_storage/state:
    directory: /home/otelcol/storage
    create_directory: true
    recreate: true
    compaction:
      directory: /tmp/otelcol
      on_start: true
      on_rebound: true
      rebound_needed_threshold_mib: 1024
      rebound_trigger_threshold_mib: 100
receivers:
  otlp:
    protocols:
      grpc:
        endpoint: 0.0.0.0:4317
      http:
        endpoint: 0.0.0.0:4318
  journald:
    storage: file_storage/state
    operators:
      - id: add_journald_id
        type: add
        field: resource.otel_logs_receiver
        value: journald
      - id: move_all_to_attrs
        type: move
        from: body
        to: attributes.journald
      - id: move_journald_message
        type: move
        from: attributes.journald.MESSAGE
        to: body
      - id: flatten_journald_attributes
        type: flatten
        field: attributes.journald
  prometheus/node:
    config:
      scrape_configs:
        - job_name: node
          scrape_interval: 30s
          static_configs:
            - targets: ['localhost:9100']
  prometheus/postgres:
    config:
      scrape_configs:
        - job_name: postgres
          scrape_interval: 30s
          static_configs:
            - targets: ['localhost:9187']
  filelog/postgresql_json:
    storage: file_storage/state
    include:
      - /dat/16/data/pg_log/postgresql*.json
      - /dat/17/data/pg_log/postgresql*.json
      - /dat/18/data/pg_log/postgresql*.json
      - /dat/19/data/pg_log/postgresql*.json
      - /dat/20/data/pg_log/postgresql*.json
      - /dat/21/data/pg_log/postgresql*.json
      - /dat/22/data/pg_log/postgresql*.json
      - /dat/23/data/pg_log/postgresql*.json
      - /dat/24/data/pg_log/postgresql*.json
    operators:
      - type: json_parser
        severity:
          parse_from: attributes.error_severity
          mapping:
            debug:
              - DEBUG1
              - DEBUG2
              - DEBUG3
              - DEBUG4
              - DEBUG5
            info:
              - INFO
              - LOG
              - NOTICE
              - DETAIL
            warn: WARNING
            error: ERROR
            fatal:
              - FATAL
              - PANIC
        on_error: send
      - type: add
        field: resource.otel_logs_receiver
        value: postgresql
#{pg_samples_receiver}
exporters:
  nop:
  debug:
    verbosity: detailed
  file:
    path: /tmp/otel-logs/postgresql.json
    rotation:
      max_megabytes: 100
      max_days: 7
      max_backups: 3
#{build_otlp_exporter("otlp/export_otlp_data", destination&.otlp_data_endpoint, 2000, auth_config)}
#{build_otlp_exporter("otlp/export_otlp_arrow_data", destination&.otlp_arrow_endpoint, 250, auth_config)}
#{build_otlp_exporter("otlp/export_logs", destination&.logs_endpoint, 5000, auth_config)}
#{build_otlp_exporter("otlp/export_metrics", destination&.metrics_endpoint, 1000, auth_config)}
processors:
  resourcedetection/ec2:
    detectors:
      - ec2
  resource/datagres:
    attributes:
      - key: service.source
        value: datagres
        action: upsert
  resource/ubiMetadata:
    attributes:
      - key: ubi.postgres_server_ubid
        value: '#{postgres_server.ubid}'
        action: upsert
      - key: ubi.postgres_resource_ubid
        value: '#{postgres_server.resource.ubid}'
        action: upsert
      - key: ubi.postgres_resource_uuid
        value: '#{postgres_server.resource.id}'
        action: upsert
      - key: ubi.postgres_server_role
        value: '#{(postgres_server.id == postgres_server.resource.representative_server.id) ? "primary" : "standby"}'
        action: upsert
      - key: ubi.postgres_resource_read_replica_type
        value: '#{postgres_server.read_replica_type}'
        action: upsert
      - key: ubi.postgres_resource_ha_type
        value: '#{postgres_server.resource.ha_type}'
        action: upsert
      - key: ubi.postgres_resource_target_standby_count
        value: '#{postgres_server.resource.target_standby_count}'
        action: upsert
      - key: ubi.postgres_resource_target_server_count
        value: '#{postgres_server.resource.target_server_count}'
        action: upsert
#{tag_attributes}
connectors:
  routing/arrow_based:
    error_mode: ignore
    table:
      - context: resource
        condition: 'attributes["pg_stat_ch.block_format"] == "arrow_ipc"'
        pipelines: [logs/from_otlp_arrow]
    default_pipelines: [logs/from_otlp_default]
service:
  extensions:
    - health_check
    - file_storage/state
    - bearertokenauth/otlp-export
  pipelines:
    logs/from_otlp:
      receivers:
        - otlp
      processors:
        - resource/datagres
        - resourcedetection/ec2
        - resource/ubiMetadata
      exporters:
        - routing/arrow_based
    logs/from_otlp_arrow:
      receivers:
        - routing/arrow_based
      exporters:
        - otlp/export_otlp_arrow_data
    logs/from_otlp_default:
      receivers:
        - routing/arrow_based
      exporters:
        - otlp/export_otlp_data
    logs/from_node_logs:
      receivers:
        - filelog/postgresql_json
        - journald
#{"        - filelog/pg_samples" if pg_samples_receiver}
      processors:
        - resource/datagres
        - resourcedetection/ec2
        - resource/ubiMetadata
      exporters:
        - otlp/export_logs
    metrics:
      receivers:
        - otlp
        - prometheus/node
        - prometheus/postgres
      processors:
        - resource/datagres
        - resourcedetection/ec2
        - resource/ubiMetadata
      exporters:
        - otlp/export_metrics
    traces:
      receivers:
        - otlp
      processors:
        - resource/datagres
        - resourcedetection/ec2
        - resource/ubiMetadata
      exporters:
        - otlp/export_otlp_data
  telemetry:
    resource:
      service.otelcol.location: 'postgres_resource'
      service.instance.id: '#{postgres_server.ubid}'
      service.name: 'otel-vm-agent'
    logs:
      encoding: console
    metrics:
      level: normal
      readers:
        - periodic:
            interval: 30000
            exporter:
              otlp:
                protocol: grpc
                endpoint: http://localhost:4317
                insecure: true
OTEL_CONFIG_OVERRIDE
      # we will just reset the base config for now to prevent any issues on merging from previous images
      vm.sshable.write_file("/home/otelcol/otel-config.yaml", <<OTEL_CONFIG_BASE, user: "otelcol")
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

      write_otel_token(postgres_server)

      vm_sku_prom = <<~PROM
        # HELP node_memory_sku_total_bytes Total memory in bytes as defined by VM SKU
        # TYPE node_memory_sku_total_bytes gauge
        node_memory_sku_total_bytes #{postgres_server.sku_memory_bytes}
      PROM
      vm.sshable.write_file("/var/lib/node_exporter/vm_sku.prom", vm_sku_prom)
    end

    def build_otlp_exporter(name, endpoint, queue_size, auth_config)
      body = <<EXPORTER
  #{name}:
    endpoint: #{endpoint}
    compression: zstd
    timeout: 30s
    sending_queue:
      enabled: true
      storage: file_storage/state
      queue_size: #{queue_size}
EXPORTER
      (body + auth_config).rstrip
    end

    def postgres_exporter_queries_yaml
      base = YAML.safe_load(super)
      override = YAML.safe_load_file("override/config/postgres_exporter_queries.yml") || {}
      YAML.dump(base.merge(override).compact)
    end
  end
end
