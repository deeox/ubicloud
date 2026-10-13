# frozen_string_literal: true

class PostgresVpcEndpoint < Sequel::Model
  module Aws
    private

    def aws_ensure_private_dns_zone_provider_resource(zone)
      PostgresPrivateDnsZoneAwsResource.create_with_id(zone) unless zone.aws_resource
    end
  end
end
