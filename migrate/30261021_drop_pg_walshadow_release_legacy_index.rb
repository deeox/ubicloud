# frozen_string_literal: true

Sequel.migration do
  no_transaction

  revert do
    add_index :pg_walshadow_release, [:walshadow_version, :pg_version, :arch], name: :pg_walshadow_release_walshadow_version_pg_version_arch_index, unique: true, concurrently: true
  end
end
