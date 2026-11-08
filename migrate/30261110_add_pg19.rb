# frozen_string_literal: true

# Fork copy of upstream's migrate/20261110_add_pg19.rb, numbered in the fork's
# 3026xxxx range. The change is idempotent: it drops the version check
# constraints and re-adds them with the same definitions, so when the upstream
# migration arrives in a sync and also runs, it re-applies the same
# constraints without problem, whichever of the two runs first.
Sequel.migration do
  up do
    alter_table(:postgres_resource) do
      drop_constraint(:target_version_check)
      add_constraint(:target_version_check, Sequel.lit("target_version IN ('16', '17', '18', '19')"))
    end

    alter_table(:postgres_server) do
      drop_constraint(:version_check)
      add_constraint(:version_check, Sequel.lit("version IN ('16', '17', '18', '19')"))
    end
  end

  down do
    alter_table(:postgres_resource) do
      drop_constraint(:target_version_check)
      add_constraint(:target_version_check, Sequel.lit("target_version IN ('16', '17', '18')"))
    end

    alter_table(:postgres_server) do
      drop_constraint(:version_check)
      add_constraint(:version_check, Sequel.lit("version IN ('16', '17', '18')"))
    end
  end
end
