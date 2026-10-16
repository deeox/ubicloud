# frozen_string_literal: true

Sequel.migration do
  change do
    alter_table(:pg_walshadow_aws_ami) do
      add_column :family, :text, collate: '"C"', null: false, default: "ubuntu-2204"
      add_constraint(:pg_walshadow_aws_ami_family_check, family: %w[ubuntu-2204 ubuntu-2604])
    end

    alter_table(:pg_walshadow_gce_image) do
      add_column :family, :text, collate: '"C"', null: false, default: "ubuntu-2204"
      add_constraint(:pg_walshadow_gce_image_family_check, family: %w[ubuntu-2204 ubuntu-2604])
    end

    alter_table(:pg_walshadow_release) do
      add_column :family, :text, collate: '"C"', null: false, default: "ubuntu-2204"
      add_constraint(:pg_walshadow_release_family_check, family: %w[ubuntu-2204 ubuntu-2604])
    end

    alter_table(:postgres_wal_shadow) do
      add_column :image_family, :text, collate: '"C"', null: false, default: "ubuntu-2204"
      add_constraint(:image_family_check, image_family: %w[ubuntu-2204 ubuntu-2604])
    end
  end
end
