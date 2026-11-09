# frozen_string_literal: true

require_relative "../../model"

# A subnet of a PostgreSQL resource's GCP VPC in a region other than the
# resource's own, hosting the addresses of the resource's PSC endpoints to
# service attachments in that region. Created by the first such endpoint,
# deleted with the last.
class PostgresVpcEndpointGcpSubnet < Sequel::Model
  many_to_one :postgres_resource, read_only: true
  one_to_many :gcp_resources, class: :PostgresVpcEndpointGcpResource, key: :gcp_subnet_id, read_only: true

  plugin ResourceMethods, etc_type: true

  # Callers hold the PostgresResource row lock, which serializes creation.
  def self.find_or_create(postgres_resource, region)
    where(postgres_resource_id: postgres_resource.id, region:).first || create(postgres_resource_id: postgres_resource.id, region:)
  end

  def name
    "ubicloud-vpce-#{ubid}"
  end

  def used_by_other_endpoints?(gcp_resource)
    !gcp_resources_dataset.exclude(id: gcp_resource.id).empty?
  end
end

# Table: postgres_vpc_endpoint_gcp_subnet
# Columns:
#  id                   | uuid                     | PRIMARY KEY DEFAULT gen_random_ubid_uuid(474)
#  created_at           | timestamp with time zone | NOT NULL DEFAULT CURRENT_TIMESTAMP
#  postgres_resource_id | uuid                     | NOT NULL
#  region               | text                     | NOT NULL
#  cidr                 | cidr                     |
#  ready                | boolean                  | NOT NULL DEFAULT false
# Indexes:
#  postgres_vpc_endpoint_gcp_subnet_pkey                           | PRIMARY KEY btree (id)
#  postgres_vpc_endpoint_gcp_subne_postgres_resource_id_region_key | UNIQUE btree (postgres_resource_id, region)
# Foreign key constraints:
#  postgres_vpc_endpoint_gcp_subnet_postgres_resource_id_fkey | (postgres_resource_id) REFERENCES postgres_resource(id)
# Referenced By:
#  postgres_vpc_endpoint_gcp_resource | postgres_vpc_endpoint_gcp_resource_gcp_subnet_id_fkey | (gcp_subnet_id) REFERENCES postgres_vpc_endpoint_gcp_subnet(id)
