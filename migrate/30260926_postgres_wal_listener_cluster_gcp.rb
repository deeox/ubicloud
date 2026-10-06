# frozen_string_literal: true

Sequel.migration do
  change do
    create_table(:postgres_wal_listener_cluster_gcp) do
      foreign_key :id, :postgres_wal_listener_cluster, type: :uuid, primary_key: true, on_delete: :cascade

      column :cluster_project_id, :text, collate: '"C"'
      # Granted objectUser on timeline buckets for the dr-tail;
      column :gcs_principal, :text, collate: '"C"'
    end
  end
end
