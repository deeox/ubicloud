# frozen_string_literal: true

Sequel.migration do
  no_transaction

  change do
    alter_table(:network_volume) do
      # Removing a configuration nulls the volumes that refer to it.
      add_index :storage_configuration_id, concurrently: true
    end
  end
end
