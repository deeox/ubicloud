# frozen_string_literal: true

Sequel.migration do
  change do
    create_table(:pg_walshadow_release) do
      column :id, :uuid, primary_key: true
      column :walshadow_version, :text, null: false, collate: '"C"'
      column :pg_version, :text, null: false, collate: '"C"'
      column :arch, :text, null: false, collate: '"C"'
      column :archive_sha256, :text, null: false, collate: '"C"'
      column :module_archive_sha256, :text, null: false, collate: '"C"'

      index [:walshadow_version, :pg_version, :arch], unique: true
    end
  end
end
