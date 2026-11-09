# frozen_string_literal: true

require_relative "../../model"

# Private Service Connect state of a PostgresVpcEndpoint, keyed by its id.
# The address and forwarding rule share the endpoint's name.
class PostgresVpcEndpointGcpResource < Sequel::Model
  many_to_one :vpc_endpoint, class: :PostgresVpcEndpoint, key: :id, read_only: true
  many_to_one :gcp_subnet, class: :PostgresVpcEndpointGcpSubnet, read_only: true

  plugin ResourceMethods, referencing: UBID::TYPE_POSTGRES_VPC_ENDPOINT
end

# Table: postgres_vpc_endpoint_gcp_resource
# Columns:
#  id                     | uuid    | PRIMARY KEY
#  region                 | text    | NOT NULL
#  gcp_subnet_id          | uuid    |
#  address                | text    |
#  psc_connection_id      | text    |
#  psc_connection_status  | text    |
#  firewall_rule_priority | integer |
# Indexes:
#  postgres_vpc_endpoint_gcp_resource_pkey                | PRIMARY KEY btree (id)
#  postgres_vpc_endpoint_gcp_resource_gcp_subnet_id_index | btree (gcp_subnet_id)
# Foreign key constraints:
#  postgres_vpc_endpoint_gcp_resource_gcp_subnet_id_fkey | (gcp_subnet_id) REFERENCES postgres_vpc_endpoint_gcp_subnet(id)
#  postgres_vpc_endpoint_gcp_resource_id_fkey            | (id) REFERENCES postgres_vpc_endpoint(id) ON DELETE CASCADE
