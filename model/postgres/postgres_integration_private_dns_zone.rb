# frozen_string_literal: true

require_relative "../../model"

# A private DNS zone attached to a PostgreSQL resource's VPC, shared by every
# endpoint of the resource that names it. Created with the first endpoint and
# deleted with the last; provider state lives in the provider sibling row.
class PostgresIntegrationPrivateDnsZone < Sequel::Model
  many_to_one :postgres_resource, read_only: true
  one_to_one :aws_resource, class: :PostgresIntegrationPrivateDnsZoneAwsResource, key: :id, read_only: true
  one_to_one :gcp_resource, class: :PostgresIntegrationPrivateDnsZoneGcpResource, key: :id, read_only: true
  one_to_many :vpc_endpoints, class: :PostgresVpcEndpoint, key: :private_dns_zone_id, read_only: true

  plugin :association_dependencies, aws_resource: :destroy, gcp_resource: :destroy
  plugin ResourceMethods, etc_type: true

  # An existing zone is returned locked, so the rest of the caller's
  # transaction is ordered against the release path
  def self.find_or_create(postgres_resource, name)
    where(postgres_resource_id: postgres_resource.id, name:).for_update.first || create(postgres_resource_id: postgres_resource.id, name:)
  end

  def used_by_other_endpoints?(vpc_endpoint)
    !vpc_endpoints_dataset.exclude(id: vpc_endpoint.id).empty?
  end
end

# Table: postgres_integration_private_dns_zone
# Columns:
#  id                   | uuid                     | PRIMARY KEY DEFAULT gen_random_ubid_uuid(474)
#  created_at           | timestamp with time zone | NOT NULL DEFAULT CURRENT_TIMESTAMP
#  postgres_resource_id | uuid                     | NOT NULL
#  name                 | text                     | NOT NULL
# Indexes:
#  postgres_integration_private_dns_zone_pkey                      | PRIMARY KEY btree (id)
#  postgres_integration_private_dns__postgres_resource_id_name_key | UNIQUE btree (postgres_resource_id, name)
# Foreign key constraints:
#  postgres_integration_private_dns_zone_postgres_resource_id_fkey | (postgres_resource_id) REFERENCES postgres_resource(id)
# Referenced By:
#  postgres_integration_private_dns_zone_aws_resource | postgres_integration_private_dns_zone_aws_resource_id_fkey | (id) REFERENCES postgres_integration_private_dns_zone(id) ON DELETE CASCADE
#  postgres_integration_private_dns_zone_gcp_resource | postgres_integration_private_dns_zone_gcp_resource_id_fkey | (id) REFERENCES postgres_integration_private_dns_zone(id) ON DELETE CASCADE
#  postgres_vpc_endpoint                              | postgres_vpc_endpoint_private_dns_zone_id_fkey             | (private_dns_zone_id) REFERENCES postgres_integration_private_dns_zone(id)
