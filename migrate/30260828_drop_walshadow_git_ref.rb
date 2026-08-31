# frozen_string_literal: true

Sequel.migration do
  up do
    alter_table(:postgres_wal_shadow) do
      drop_column :git_ref
    end
  end

  down do
    alter_table(:postgres_wal_shadow) do
      add_column :git_ref, :text, collate: '"C"', null: false, default: "main"
    end
  end
end
