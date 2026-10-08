# frozen_string_literal: true

require_relative "../../model"

# GCP-only configuration for a location's wal-listener cluster.
class PostgresWalListenerClusterGcp < Sequel::Model
  plugin ResourceMethods, referencing: UBID::TYPE_LOCATION
  many_to_one :cluster, class: :PostgresWalListenerCluster, key: :id
end

# Table: postgres_wal_listener_cluster_gcp
# Columns:
#  id                 | uuid | PRIMARY KEY
#  cluster_project_id | text |
#  gcs_principal      | text |
# Indexes:
#  postgres_wal_listener_cluster_gcp_pkey | PRIMARY KEY btree (id)
# Foreign key constraints:
#  postgres_wal_listener_cluster_gcp_id_fkey | (id) REFERENCES postgres_wal_listener_cluster(id) ON DELETE CASCADE
