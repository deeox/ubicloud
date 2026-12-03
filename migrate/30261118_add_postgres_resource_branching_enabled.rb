# frozen_string_literal: true

Sequel.migration do
  change do
    alter_table(:postgres_resource) do
      add_column :branching_enabled, :bool, default: false, null: false
    end
  end
end
