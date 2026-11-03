# frozen_string_literal: true

class PostgresVpcEndpoint < Sequel::Model
  module Aws
    private

    def aws_ensure_private_dns_zone_provider_resource(zone)
      PostgresIntegrationPrivateDnsZoneAwsResource.create_with_id(zone) unless zone.aws_resource
    end

    def aws_provider_region
      aws_resource.service_region
    end

    # What the producer needs to accept the connection.
    def aws_provider_connection_id
      aws_resource.vpc_endpoint_id
    end

    # What clients in the VPC connect to; the target of the private records.
    def aws_provider_connection_target
      aws_resource.dns_name
    end
  end
end
