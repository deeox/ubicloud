# frozen_string_literal: true

require_relative "../../model"

# Per-location config for the regional wal-listener Kubernetes cluster.
# Cloud-specific k8s API and credentials logic dispatched to
# model/{aws,gcp,metal}/wal_listener_cluster.rb.
class PostgresWalListenerCluster < Sequel::Model
  plugin ResourceMethods, referencing: UBID::TYPE_LOCATION
  plugin ProviderDispatcher, __FILE__
  many_to_one :location, key: :id
  one_to_one :aws, class: :PostgresWalListenerClusterAws, key: :id, read_only: true
  one_to_one :gcp, class: :PostgresWalListenerClusterGcp, key: :id, read_only: true
  plugin :association_dependencies, aws: :destroy, gcp: :destroy

  # The namespace the wal-listener operator owns.
  OPERATOR_NAMESPACE = "wal-listeners"

  # Discovered (endpoint, CA) per cluster, cached for the life of the process.
  DESCRIPTION_CACHE = {}
  DESCRIPTION_CACHE_MUTEX = Mutex.new

  # Kubernetes API client for this cluster.
  def client
    WalListener::ClusterClient.new(
      endpoint: description.fetch(:endpoint),
      ca_pem: description.fetch(:ca),
      token: cluster_client_token,
      namespace: OPERATOR_NAMESPACE,
    )
  end

  private

  # Endpoint and CA, discovered once and held for the process lifetime.
  def description
    key = id
    if (cached = DESCRIPTION_CACHE_MUTEX.synchronize { DESCRIPTION_CACHE[key] })
      return cached
    end

    # Resolved outside the lock: this is a network round trip, and holding the
    # mutex across it would serialize every other cluster's first lookup.
    resolved = describe_cluster
    DESCRIPTION_CACHE_MUTEX.synchronize { DESCRIPTION_CACHE[key] ||= resolved }
  end
end

# Table: postgres_wal_listener_cluster
# Columns:
#  id           | uuid | PRIMARY KEY
#  cluster_name | text | NOT NULL
#  egress_cidr  | text |
#  zones        | text |
# Indexes:
#  postgres_wal_listener_cluster_pkey | PRIMARY KEY btree (id)
# Foreign key constraints:
#  postgres_wal_listener_cluster_id_fkey | (id) REFERENCES location(id) ON DELETE CASCADE
# Referenced By:
#  postgres_wal_listener_cluster_aws | postgres_wal_listener_cluster_aws_id_fkey | (id) REFERENCES postgres_wal_listener_cluster(id) ON DELETE CASCADE
#  postgres_wal_listener_cluster_gcp | postgres_wal_listener_cluster_gcp_id_fkey | (id) REFERENCES postgres_wal_listener_cluster(id) ON DELETE CASCADE
