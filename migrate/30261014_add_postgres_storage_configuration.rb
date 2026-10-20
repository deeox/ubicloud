# frozen_string_literal: true

Sequel.migration do
  up do
    create_table(:postgres_storage_configuration) do
      uuid :id, primary_key: true
      foreign_key :owner_id, :postgres_resource, type: :uuid, null: false, on_delete: :cascade
      timestamptz :created_at, null: false, default: Sequel::CURRENT_TIMESTAMP
      jsonb :configuration, null: false
      index [:owner_id, :created_at]
    end

    alter_table(:network_volume) do
      # A volume can outlive its resource's configurations while it tears down.
      add_foreign_key :storage_configuration_id, :postgres_storage_configuration, type: :uuid, on_delete: :set_null
      add_column :storage_configuration_volume, :text, collate: '"C"'
    end

    # Keeps every generation a resource is given, so volumes can be matched to
    # the plan they were provisioned for.
    run <<~SQL
      CREATE FUNCTION record_postgres_storage_configuration() RETURNS trigger AS $$
      BEGIN
        IF NEW.target_storage_configuration->>'kind' = 'storage_configuration'
            AND (TG_OP = 'INSERT' OR NEW.target_storage_configuration IS DISTINCT FROM OLD.target_storage_configuration) THEN
          INSERT INTO postgres_storage_configuration (id, owner_id, configuration)
          VALUES ((NEW.target_storage_configuration->>'id')::uuid, NEW.id, NEW.target_storage_configuration)
          ON CONFLICT (id) DO NOTHING;
        END IF;
        RETURN NULL;
      END
      $$ LANGUAGE plpgsql;

      CREATE TRIGGER record_postgres_storage_configuration
      AFTER INSERT OR UPDATE OF target_storage_configuration ON postgres_resource
      FOR EACH ROW EXECUTE FUNCTION record_postgres_storage_configuration();
    SQL
  end

  down do
    run "DROP TRIGGER record_postgres_storage_configuration ON postgres_resource"
    run "DROP FUNCTION record_postgres_storage_configuration()"
    alter_table(:network_volume) do
      drop_column :storage_configuration_volume
      drop_foreign_key :storage_configuration_id
    end
    drop_table(:postgres_storage_configuration)
  end
end
