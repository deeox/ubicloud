# frozen_string_literal: true

class PostgresResource
  module ReadReplicaType
    NONE = "none"
    REGIONAL = "regional"
  end

  module PrependMethods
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
