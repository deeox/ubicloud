# frozen_string_literal: true

class PostgresVpcEndpoint < Sequel::Model
  module Gcp
    private

    def gcp_ensure_private_dns_zone_provider_resource(zone)
      PostgresIntegrationPrivateDnsZoneGcpResource.create_with_id(zone) unless zone.gcp_resource
    end

    def gcp_provider_region
      gcp_resource.region
    end

    def gcp_provider_connection_id
      gcp_resource.psc_connection_id
    end

    def gcp_provider_connection_target
      gcp_resource.address
    end
  end
end
