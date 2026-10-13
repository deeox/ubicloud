# frozen_string_literal: true

Sequel.migration do
  # Tables that need REPLICA IDENTITY FULL for logical replication
  # (tables without primary keys that are included in publications).
  # IF EXISTS: on a fresh database upstream's 20261006_drop_archived_record
  # runs before this fork migration.
  TABLES = %w[
    archived_record
    dns_servers_dns_zones
    dns_servers_vms
    seen_dns_records_by_dns_servers
  ].freeze

  up do
    TABLES.each do |table|
      run "ALTER TABLE IF EXISTS #{table} REPLICA IDENTITY FULL"
    end
  end

  down do
    TABLES.each do |table|
      run "ALTER TABLE IF EXISTS #{table} REPLICA IDENTITY DEFAULT"
    end
  end
end
