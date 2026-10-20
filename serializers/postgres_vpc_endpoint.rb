# frozen_string_literal: true

class Serializers::PostgresVpcEndpoint < Serializers::Base
  def self.serialize_internal(ve, options = {})
    zone = ve.private_dns_zone
    {
      id: ve.ubid,
      postgres_id: ve.postgres_resource.ubid,
      location: ve.display_location,
      state: ve.display_state,
      error: ve.error,
      service_name: ve.service_name,
      private_dns_zone: ve.display_private_dns_zone,
      dns_records: ve.display_dns_records,
      created_at: ve.created_at.iso8601,
      aws: ve.aws_resource && serialize_aws(ve.aws_resource, zone),
      gcp: ve.gcp_resource && serialize_gcp(ve.gcp_resource, zone),
    }
  end

  def self.serialize_aws(aws_resource, zone)
    {
      service_region: aws_resource.service_region,
      vpc_endpoint_id: aws_resource.vpc_endpoint_id,
      vpc_endpoint_state: aws_resource.vpc_endpoint_state,
      dns_name: aws_resource.dns_name,
      subnet_ids: aws_resource.subnet_ids.to_a,
      security_group_id: aws_resource.security_group_id,
      hosted_zone_id: zone&.aws_resource&.hosted_zone_id,
    }
  end

  def self.serialize_gcp(gcp_resource, zone)
    {
      region: gcp_resource.region,
      address: gcp_resource.address,
      psc_connection_id: gcp_resource.psc_connection_id,
      psc_connection_status: gcp_resource.psc_connection_status,
      subnet_cidr: gcp_resource.gcp_subnet&.cidr&.to_s,
      managed_zone: zone&.gcp_resource&.managed_zone,
    }
  end
end
