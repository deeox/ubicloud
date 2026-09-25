# frozen_string_literal: true

class PostgresWalListenerCluster < Sequel::Model
  module Metal
    private

    def metal_cluster_client_token
      raise "wal_listener_cluster for location #{location.name}: metal locations have no wal-listener cluster"
    end

    def metal_describe_cluster
      raise "wal_listener_cluster for location #{location.name}: metal locations have no wal-listener cluster"
    end
  end
end
