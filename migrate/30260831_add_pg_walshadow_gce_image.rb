# frozen_string_literal: true

Sequel.migration do
  up do
    create_table(:pg_walshadow_gce_image) do
      column :id, :uuid, primary_key: true
      column :gce_image_name, :text, null: false, collate: '"C"'
      column :arch, :text, null: false, collate: '"C"'
      column :pg_versions, "text[]", null: false, collate: '"C"'

      index [:arch, :gce_image_name], unique: true
    end
  end

  down do
    drop_table(:pg_walshadow_gce_image)
  end
end
