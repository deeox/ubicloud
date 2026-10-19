# frozen_string_literal: true

Sequel.migration do
  no_transaction

  change do
    add_index :pg_walshadow_release, [:walshadow_version, :pg_version, :arch, :family], name: :pg_walshadow_release_version_pg_version_arch_family_index, unique: true, concurrently: true
  end
end
