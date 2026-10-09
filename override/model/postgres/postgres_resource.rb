# frozen_string_literal: true

class PostgresResource
  # Keys of target_storage_configuration. They carry the names the columns will
  # take once this object is decomposed, so that migration is a copy.
  module StorageConfiguration
    VOLUME_TYPE = "target_network_volume_type"
    SIZE_GIB = "target_network_storage_size_gib"
    IOPS = "target_network_iops"
    THROUGHPUT_MIBPS = "target_network_throughput_mibps"
    # Identifies the generation of the configuration: the time a writer
    # replaced the whole object, so a reader can tell whether the plan it acted
    # on is still current, and which of two plans is newer.
    BLUEPRINT_ID = "blueprint_id"
  end

  dataset_module do
    def billing_eligible
      where(id: Strand.where(label: RUNNING_STRAND_LABELS).select(:id))
        .exclude(id: Semaphore.where(name: %w[initial_provisioning destroy destroying]).select(:strand_id))
        .exclude(Sequel.pg_jsonb_op(:tags).contains(Sequel.pg_jsonb([{"key" => "chc_state", "value" => "deactivated"}])))
    end

    # Mirrors #network_backed?.
    def network_backed
      exclude(Sequel.pg_jsonb_op(:target_storage_configuration).get_text(StorageConfiguration::VOLUME_TYPE) => nil)
    end
  end

  module ReadReplicaType
    NONE = "none"
    REGIONAL = "regional"
  end

  module PrependClassMethods
    def build_storage_configuration(volume_type, size_gib, iops, throughput_mibps)
      {
        StorageConfiguration::BLUEPRINT_ID => Time.now.utc.iso8601(6),
        StorageConfiguration::VOLUME_TYPE => volume_type,
        StorageConfiguration::SIZE_GIB => size_gib,
        StorageConfiguration::IOPS => iops,
        StorageConfiguration::THROUGHPUT_MIBPS => throughput_mibps,
      }
    end
  end

  module PrependMethods
    include StorageConfiguration

    def storage_configuration = target_storage_configuration || {}

    # Network storage is requested by naming a volume type; its absence is the
    # local-NVMe offering, which is everything upstream provisions.
    def storage_type = storage_configuration[VOLUME_TYPE] || NetworkStorage::LOCAL_NVME

    def network_backed? = !storage_configuration[VOLUME_TYPE].nil?

    def network_volume_size_gib = storage_configuration[SIZE_GIB]

    def network_volume_iops = storage_configuration[IOPS]

    def network_volume_throughput_mibps = storage_configuration[THROUGHPUT_MIBPS]

    def storage_blueprint_id = storage_configuration[BLUEPRINT_ID]

    # Replicas and forks inherit storage settings with a fresh blueprint ID.
    def copy_storage_configuration
      return unless network_backed?

      self.class.build_storage_configuration(storage_type, network_volume_size_gib, network_volume_iops, network_volume_throughput_mibps)
    end

    # target_storage_size_gib sizes the local cache, not the network volume.
    def data_volume_size_gib
      network_backed? ? network_volume_size_gib : super
    end

    # The backup has to fit the volume that holds the data.
    def target_storage_capacity_gib
      network_backed? ? network_volume_size_gib.to_f : super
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
  end
end
