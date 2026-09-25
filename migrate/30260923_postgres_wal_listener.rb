# frozen_string_literal: true

Sequel.migration do
  change do
    create_table(:postgres_wal_listener) do
      # UBID.to_base32_n("w1") => 897 ("wl" encodes here too; L aliases to 1)
      column :id, :uuid, primary_key: true, default: Sequel.function(:gen_random_ubid_uuid, 897)
      column :created_at, :timestamptz, null: false, default: Sequel::CURRENT_TIMESTAMP

      foreign_key :postgres_resource_id, :postgres_resource, type: :uuid, null: false

      # name == "<resource.ubid>-listener";
      column :name, :text, collate: '"C"', null: false

      # Readiness state machine (mirrors postgres_server.synchronization_status).
      column :connection_status, :text, collate: '"C"', null: false, default: "provisioning"
      constraint(:connection_status_check, "connection_status IN ('provisioning', 'connected')")

      # Control-API mTLS: the listener pins the control plane's client-cert Common Name
      column :control_client_common_name, :text, collate: '"C"'

      # Persisted control-plane mTLS client cert (minted from the resource client CA,
      # rotated on the resource cert to-expiry cadence).
      column :control_client_cert, :text, collate: '"C"'
      column :control_client_cert_key, :text, collate: '"C"'

      # Cached frontier from the PRIMARY's pg_stat_replication
      column :last_known_accepted_lsn, :text, collate: '"C"'
      column :last_known_standby_lsn, :text, collate: '"C"'
      column :last_known_lsn_at, :timestamptz

      # Highest LSN the listener has uploaded to object storage.
      column :last_known_uploaded_lsn, :text, collate: '"C"'

      # At most one listener per resource.
      index [:postgres_resource_id], unique: true
    end
  end
end
