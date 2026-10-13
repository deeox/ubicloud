# frozen_string_literal: true

class PostgresVpcEndpoint < Sequel::Model
  module Gcp
    private

    def gcp_ensure_private_dns_zone_provider_resource(zone)
      raise "VPC endpoints are not supported on GCP yet"
    end
  end
end
