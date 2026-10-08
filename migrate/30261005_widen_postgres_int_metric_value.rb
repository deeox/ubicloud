# frozen_string_literal: true

Sequel.migration do
  up do
    alter_table(:postgres_int_metric_monitor) { set_column_type :value, :bigint }
  end

  down do
    alter_table(:postgres_int_metric_monitor) { set_column_type :value, :integer }
  end
end
