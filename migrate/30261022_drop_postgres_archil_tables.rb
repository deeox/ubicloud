# frozen_string_literal: true

Sequel.migration do
  revert do
    create_table(:postgres_archil_disk) do
      column :id, :uuid, primary_key: true, default: Sequel.lit("gen_random_ubid_uuid(723)")
      column :created_at, :timestamptz, null: false, default: Sequel::CURRENT_TIMESTAMP
      column :disk_id, :text, collate: '"C"'
      column :token, :text
      column :token_identifier, :text, collate: '"C"'
      column :region, :text, collate: '"C"', null: false
    end

    create_table(:postgres_branch_disk) do
      column :id, :uuid, primary_key: true, default: Sequel.lit("gen_random_ubid_uuid(435)")
      column :created_at, :timestamptz, null: false, default: Sequel::CURRENT_TIMESTAMP
      foreign_key :postgres_resource_id, :postgres_resource, type: :uuid, null: false
      foreign_key :archil_disk_id, :postgres_archil_disk, type: :uuid, null: false
      foreign_key :attached_to_id, :postgres_resource, type: :uuid, on_delete: :set_null
      column :state, :text, collate: '"C"', null: false, default: "creating"
      column :target_time, :timestamptz
      column :source_time, :timestamptz
      column :wal_source_branch, :text, collate: '"C"'
      column :recovered_at, :timestamptz
      column :owned, :boolean, null: false, default: false
      column :token_identifier, :text, collate: '"C"'

      constraint(:postgres_branch_disk_state_check, Sequel.lit("state IN ('creating', 'ready', 'attached', 'deleting', 'failed')"))

      index :postgres_resource_id
      index :attached_to_id, unique: true, where: Sequel.lit("attached_to_id IS NOT NULL")
    end
  end
end
