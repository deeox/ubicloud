# frozen_string_literal: true

require_relative "vercel_integration"

class PostgresResource
  dataset_module do
    def billing_eligible
      where(id: Strand.where(label: RUNNING_STRAND_LABELS).select(:id))
        .exclude(id: Semaphore.where(name: %w[initial_provisioning destroy destroying]).select(:strand_id))
        .exclude(Sequel.pg_jsonb_op(:tags).contains(Sequel.pg_jsonb([{"key" => "chc_state", "value" => "deactivated"}])))
    end

    # Mirrors #network_backed?.
    def network_backed
      where(Sequel.pg_jsonb_op(:target_storage_configuration).get_text(PostgresStorageConfiguration::JsonField::KIND) => PostgresStorageConfiguration::Kind::STORAGE_CONFIGURATION)
    end
  end

  module ReadReplicaType
    NONE = "none"
    REGIONAL = "regional"
  end

  module TagKey
    BLOCKING_QUERIES_ENABLED = "chc_postgres_blocking_queries_enabled"
    PERFORMANCE_ADVISOR_ENABLED = "chc_postgres_performance_advisor_enabled"
    PGBOUNCER_METRICS_ENABLED = "chc_postgres_pgbouncer_metrics_enabled"
    # Selects the network volume's cache and its profile, one of
    # PostgresStorageConfiguration::CACHE_CHOICES.
    STORAGE_CACHE = "chc_postgres_storage_cache"
  end

  module PrependClassMethods
    def build_storage_configuration(volume_type, size_gib, iops, throughput_mibps, vm_size:, cache:, stripes: 1, chunk_n: Jolt::DEFAULT_CHUNK_N)
      disks = NetworkStorage.local_disks(vm_size)
      kind, profile = PostgresStorageConfiguration::CACHE_CHOICES.fetch(cache)
      if kind == PostgresStorageConfiguration::Kind::JOLT
        PostgresStorageConfiguration.jolt_spec(disks, volume_type:, size_gib:, iops:, throughput_mibps:, profile:, stripes:, chunk_n:)
      else
        fail ArgumentError, "bcache fronts one network volume" unless stripes == 1
        PostgresStorageConfiguration.bcache_spec(disks, volume_type:, size_gib:, iops:, throughput_mibps:)
      end
    end
  end

  module PrependMethods
    def storage_configuration = network_backed? ? target_storage_configuration : {}

    # A storage configuration is the network offering. Anything else,
    # including none, is local NVMe, as upstream provisions.
    def network_backed? = PostgresStorageConfiguration.network?(target_storage_configuration)

    # The network volume holding the data.
    def data_volume_spec = PostgresStorageConfiguration.find_network_volume_spec(storage_configuration, PostgresStorageConfiguration::DEFAULT_DATA_VOLUME_ID) || {}

    def storage_type = data_volume_spec[PostgresStorageConfiguration::JsonField::VOLUME_TYPE] || NetworkStorage::LOCAL_NVME

    # Totals across the stripes, or nil where none is set.
    def network_volume_size_gib = network_volume_total(PostgresStorageConfiguration::JsonField::SIZE_GIB)

    def network_volume_iops = network_volume_total(PostgresStorageConfiguration::JsonField::IOPS)

    def network_volume_throughput_mibps = network_volume_total(PostgresStorageConfiguration::JsonField::THROUGHPUT_MIBPS)

    def network_volume_total(field) = PostgresStorageConfiguration.network_volume_specs(storage_configuration).filter_map { it[field] }.sum.nonzero?

    def network_volume_count = PostgresStorageConfiguration.network_volume_specs(storage_configuration).size

    def storage_configuration_id = storage_configuration[PostgresStorageConfiguration::JsonField::ID]

    # The configured chunk size, or the default where none is recorded.
    def jolt_chunk_n = PostgresStorageConfiguration.data_device_spec(storage_configuration)&.[](PostgresStorageConfiguration::JsonField::CHUNK_N) || Jolt::DEFAULT_CHUNK_N

    def storage_cache = PostgresStorageConfiguration.cache_choice(storage_configuration) || PostgresStorageConfiguration::DEFAULT_CACHE_CHOICE

    # Convergence replaces servers on another layout; read replicas follow.
    def update_storage_configuration(configuration)
      # Read replicas get fresh configuration IDs below, which recycles their
      # servers, so an unchanged plan must not get that far.
      return if configuration == target_storage_configuration

      update(target_storage_configuration: configuration)
      read_replicas.each { it.update(target_storage_configuration: copy_storage_configuration(vm_size: it.target_vm_size)) }
    end

    # Replicas and forks inherit storage settings with a fresh configuration
    # ID, laid out for vm_size's local disks.
    def copy_storage_configuration(vm_size: target_vm_size, cache: storage_cache, stripes: network_volume_count, chunk_n: jolt_chunk_n)
      return unless network_backed?

      self.class.build_storage_configuration(storage_type, network_volume_size_gib, network_volume_iops, network_volume_throughput_mibps, vm_size:, cache:, stripes:, chunk_n:)
    end

    # target_storage_size_gib sizes the local cache, not the network volume.
    def data_volume_size_gib
      network_backed? ? network_volume_size_gib : super
    end

    # The backup has to fit the volume that holds the data.
    def target_storage_capacity_gib
      network_backed? ? network_volume_size_gib.to_f : super
    end

    # AWS instance storage uses decimal GB; EBS uses binary GiB.
    # Compare capacities in GiB when switching between them.
    def latest_backup_too_large_for_target?
      return super unless network_backed? || representative_server&.network_backed?

      limit = target_storage_capacity_gib
      limit *= STORAGE_SCALE_DOWN_MAX_USAGE_RATIO if representative_server && limit < data_capacity_gib
      effective_timeline.latest_backup_size_in_gib > limit
    end

    # Use binary GiB to match disk usage measurements.
    def data_capacity_gib
      server = representative_server
      server.network_backed? ? server.storage_size_gib.to_f : local_storage_capacity_gib(server.storage_size_gib)
    end

    def local_storage_capacity_gib(size)
      location.aws? ? size / DECIMAL_GB_PER_BINARY_GIB : size.to_f
    end

    # The representative server's disk usage on the same scale, or nil
    # without a recent reading.
    def data_usage_gib
      return unless (percent = representative_server.observed_disk_usage_percent)

      percent * data_capacity_gib / 100.0
    end

    # Returning no option prevents server replacement for network storage
    # while preserving high-usage alerts.
    def next_storage_auto_scale_option
      return if network_backed?

      super
    end

    # Cancellation would overwrite the requested cache size with the
    # representative server's network volume size.
    def can_cancel_storage_auto_scale?
      return false if network_backed?

      super
    end

    # pamjwt validators keyed to this resource's UUID as the audience, or nil
    # when the resource is not tagged or the issuer is unconfigured.
    def vercel_pamjwt_config
      return unless VercelIntegration.enabled?(tags)
      validators = VercelIntegration.jwt_validators or return
      validators.map { it.merge("audience" => id) }
    end

    def read_replica_type
      read_replica? ? ReadReplicaType::REGIONAL : ReadReplicaType::NONE
    end

    # Replaces the upstream email with the CP SQS event; unconfigured envs keep the email.
    def send_failover_notification(mode:)
      return super unless ChcNotificationQueue.enabled?
      Strand.create(
        prog: "ChcSendFailoverNotification", label: "start",
        stack: [{"resource_ubid" => ubid, "server_ubid" => representative_server.ubid, "mode" => mode, "ts_completed" => Time.now.utc.iso8601}],
      )
    end

    # chc_state tag set. Deactivate flow has started but may not have completed.
    def deactivate_requested?
      (tags || []).any? { it["key"] == "chc_state" && it["value"] == "deactivated" }
    end

    def blocking_queries_enabled?
      true_tag?(tags, TagKey::BLOCKING_QUERIES_ENABLED)
    end

    def performance_advisor_enabled?
      true_tag?(tags, TagKey::PERFORMANCE_ADVISOR_ENABLED)
    end

    def pgbouncer_metrics_enabled?
      true_tag?(tags, TagKey::PGBOUNCER_METRICS_ENABLED)
    end

    # Compare the locked stored row; callers may save tags read before a toggle.
    def around_update
      return super unless changed_columns.include?(:tags)
      stored_tags = this.for_update.get(:tags)
      blocking_was = true_tag?(stored_tags, TagKey::BLOCKING_QUERIES_ENABLED)
      advisor_was = true_tag?(stored_tags, TagKey::PERFORMANCE_ADVISOR_ENABLED)
      pgbouncer_was = true_tag?(stored_tags, TagKey::PGBOUNCER_METRICS_ENABLED)
      vercel_was = VercelIntegration.enabled?(stored_tags)
      super
      blocking_flipped = blocking_queries_enabled? != blocking_was
      pgbouncer_flipped = pgbouncer_metrics_enabled? != pgbouncer_was
      advisor_flipped = performance_advisor_enabled? != advisor_was
      vercel_flipped = VercelIntegration.enabled?(tags) != vercel_was
      semaphores = []
      # configure rewrites pg_hba, the pam files, and pgbouncer's stats_users.
      semaphores << "configure" if vercel_flipped || (pgbouncer_flipped && !pgbouncer_was)
      semaphores << "configure_metrics" if blocking_flipped || pgbouncer_flipped || advisor_flipped
      server_incr(*semaphores) unless semaphores.empty?
      # Vercel is not propagated to read replicas yet.
      replica_tags = {}
      replica_tags[TagKey::BLOCKING_QUERIES_ENABLED] = !blocking_was if blocking_flipped
      replica_tags[TagKey::PGBOUNCER_METRICS_ENABLED] = !pgbouncer_was if pgbouncer_flipped
      read_replicas.each { it.set_opt_in_tags(replica_tags) } unless replica_tags.empty?
    end

    # Rebuild from the locked row, so a concurrent tag write survives.
    def set_opt_in_tags(enabled_by_key)
      lock!
      other_tags = tags.reject { enabled_by_key.key?(it["key"]) }
      opt_ins = enabled_by_key.filter_map { |key, enabled| {"key" => key, "value" => "true"} if enabled }
      update(tags: Sequel.pg_jsonb(other_tags + opt_ins))
    end

    # Both chc_state and chc_deactivated_at tags present. Handler ran end-to-end.
    def deactivated?
      ts = tags || []
      ts.any? { it["key"] == "chc_state" && it["value"] == "deactivated" } &&
        ts.any? { it["key"] == "chc_deactivated_at" }
    end

    def display_state
      # Skip project association fetch when tag is absent (avoids extra query per row in list responses).
      return super unless strand && deactivate_requested? && !destroy_set? && !destroying_set?
      return super unless project.get_ff_chc_postgres_deactivate_lockout
      "deactivated"
    end

    # sync_wal_listener commits synchronously too (the listener joins as the 2nd ANY-1 acker).
    def needs_sync_replication?
      super || ha_type == HaType::SYNC_WAL_LISTENER
    end

    # The wal-g listener is the sync_wal_listener 2nd ANY-1 acker; its create/destroy is
    # reconciled by ConvergePostgresResource alongside the streaming standbys, keyed
    # off this target-state predicate.
    def needs_wal_listener?
      ha_type == HaType::SYNC_WAL_LISTENER
    end

    def wal_listener_needs_convergence?
      needs_wal_listener? ? wal_listener.nil? : !wal_listener.nil?
    end

    # Fold the listener topology into the generic convergence check.
    def needs_convergence?
      super || wal_listener_needs_convergence?
    end

    # Regional wal-listener EKS cluster config for this resource's location (nil when
    # the region has no cluster configured). Mirrors #otel_otlp_destination.
    def wal_listener_cluster
      location.wal_listener_cluster
    end

    private

    def true_tag?(tag_list, key)
      tag_list.any? { it["key"] == key && it["value"] == "true" }
    end
  end
end
