# frozen_string_literal: true

class Serializers::PostgresWalShadow < Serializers::Base
  def self.serialize_internal(ws, options = {})
    base = {
      id: ws.ubid,
      postgres_id: ws.postgres_resource.ubid,
      location: ws.display_location,
      state: ws.display_state,
      vm_size: ws.strand.stack.first["vm_size"],
      storage_size_gib: ws.strand.stack.first["storage_size_gib"],
      data_on_boot_volume: ws.data_on_boot_volume,
      created_at: ws.created_at.iso8601,
      clickhouse: ws.clickhouse_info,
    }

    if options[:detailed]
      base[:status] = serialize_status(ws)
      base[:config] = ws.api_config_hash
    end

    base
  end

  STATUS_KEYS = %w[
    error error_detail error_at error_count
    daemon_state daemon_result daemon_restarts
    paused rows_synced backfills_pending lag_bytes lag_seconds uptime_secs
    ch_host tables
    crossing_blocked_on crossing_detail
    promotion_blocked_on promotion_ready
    source_swap_blocked_on source_swap_pending
    pause_consumed_lsn pause_received_lsn pause_refrozen
    drain emitter_ack floor floor_timeline
    shadow_replay shadow_replay_timeline shadow_served_timeline
    source_received source_system_id source_timeline
    target_in_recovery target_receive_lsn target_replay_lsn
  ].freeze

  TABLE_KEYS = %w[source_table destination_table initial_load cdc].freeze

  ERROR_KEYS = %w[error error_detail error_at error_count daemon_state daemon_result daemon_restarts].freeze

  def self.serialize_status(ws)
    status = ws.status || {}
    status = status.except(*ERROR_KEYS) if ws.status_error_stale?
    STATUS_KEYS.to_h { [it.to_sym, status[it]] }
      .merge(tables: serialize_status_tables(status["tables"]), refreshed_at: ws.status_at&.iso8601)
  end

  # The snapshot is whatever the daemon printed, so a key it adds or drops would
  # otherwise fail response validation against the fixed table schema.
  def self.serialize_status_tables(tables)
    return unless tables.is_a?(Array)

    tables.filter_map { |table| TABLE_KEYS.to_h { [it.to_sym, table[it]] } if table.is_a?(Hash) }
  end
end
