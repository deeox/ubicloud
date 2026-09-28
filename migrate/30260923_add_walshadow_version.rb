# frozen_string_literal: true

Sequel.migration do
  change do
    alter_table(:postgres_wal_shadow) do
      add_column :walshadow_version, :text, collate: '"C"'
      add_column :target_walshadow_version, :text, collate: '"C"'
    end
  end
end
