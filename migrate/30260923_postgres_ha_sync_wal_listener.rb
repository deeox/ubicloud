# frozen_string_literal: true

Sequel.migration do
  up do
    add_enum_value(:ha_type, "sync_wal_listener", if_not_exists: true)
  end

  down do
    in_use = from(:postgres_resource).where(Sequel.lit("ha_type::text = 'sync_wal_listener'")).count
    raise Sequel::Error, "cannot remove sync_wal_listener from ha_type: #{in_use} postgres_resource row(s) still use it" if in_use > 0

    alter_table(:postgres_resource) { set_column_default :ha_type, nil }
    rename_enum(:ha_type, :ha_type_old)
    create_enum(:ha_type, %w[none async sync])
    run "ALTER TABLE postgres_resource ALTER COLUMN ha_type TYPE ha_type USING ha_type::text::ha_type"
    alter_table(:postgres_resource) { set_column_default :ha_type, "none" }
    drop_enum(:ha_type_old)
  end
end
