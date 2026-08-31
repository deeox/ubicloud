# frozen_string_literal: true

Sequel.migration do
  up do
    create_table(:pg_walshadow_aws_ami) do
      column :id, :uuid, primary_key: true
      column :aws_location_name, :text, null: false
      column :aws_ami_id, :text, null: false
      column :pg_version, :text, null: false
      column :arch, :text, null: false

      index [:aws_location_name, :pg_version, :arch], unique: true
    end
  end

  down do
    drop_table(:pg_walshadow_aws_ami)
  end
end
