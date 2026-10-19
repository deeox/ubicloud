# frozen_string_literal: true

Sequel.migration do
  no_transaction

  change do
    add_index :pg_walshadow_gce_image, [:arch, :family], name: :pg_walshadow_gce_image_arch_family_index, unique: true, concurrently: true
  end
end
