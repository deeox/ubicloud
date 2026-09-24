# frozen_string_literal: true

class PostgresWalListenerCluster < Sequel::Model
  module Gcp
    private

    # GKE would mint an OAuth2 access token here rather than presigning a URL, and
    # discovery would be container.projects.locations.clusters.get. Both are stated
    # explicitly rather than left out, because ProviderDispatcher requires every
    # provider to implement the same set -- an omission would fail at load time.
    def gcp_cluster_client_token
      raise "wal_listener_cluster for location #{location.name}: GKE is not supported yet"
    end

    def gcp_describe_cluster
      raise "wal_listener_cluster for location #{location.name}: GKE is not supported yet"
    end
  end
end
