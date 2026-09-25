# frozen_string_literal: true

Sequel.migration do
  change do
    # AWS-only wal-listener cluster config.
    create_table(:postgres_wal_listener_cluster_aws) do
      foreign_key :id, :postgres_wal_listener_cluster, type: :uuid, primary_key: true, on_delete: :cascade

      # Role the control plane assumes for cluster operations (discovery + token
      # minting).
      column :cluster_role_arn, :text, collate: '"C"'
      # Cluster ServiceAccount principal granted r/w on the tenant S3 bucket (dr-tail).
      column :s3_principal_arn, :text, collate: '"C"'
    end
  end
end
