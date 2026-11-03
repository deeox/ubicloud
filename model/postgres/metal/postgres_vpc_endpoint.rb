# frozen_string_literal: true

# Prog::Postgres::PostgresVpcEndpointNexus.assemble refuses metal locations.
class PostgresVpcEndpoint < Sequel::Model
  module Metal
    private

    def metal_ensure_private_dns_zone_provider_resource(zone)
      raise "VPC endpoints are not supported on metal locations"
    end

    def metal_provider_region
      raise "VPC endpoints are not supported on metal locations"
    end

    def metal_provider_connection_id
      raise "VPC endpoints are not supported on metal locations"
    end

    def metal_provider_connection_target
      raise "VPC endpoints are not supported on metal locations"
    end
  end
end
