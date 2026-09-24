# frozen_string_literal: true

require_relative "../../model"

# AWS-only configuration for a location's wal-listener cluster. Split out of
# PostgresWalListenerCluster so the cloud-neutral row carries no ARNs.
class PostgresWalListenerClusterAws < Sequel::Model
  plugin ResourceMethods, referencing: UBID::TYPE_LOCATION
  many_to_one :cluster, class: :PostgresWalListenerCluster, key: :id
end

# Table: postgres_wal_listener_cluster_aws
# Columns:
#  id               | uuid | PRIMARY KEY
#  cluster_role_arn | text |
#  s3_principal_arn | text |
# Indexes:
#  postgres_wal_listener_cluster_aws_pkey | PRIMARY KEY btree (id)
# Foreign key constraints:
#  postgres_wal_listener_cluster_aws_id_fkey | (id) REFERENCES postgres_wal_listener_cluster(id) ON DELETE CASCADE
