# frozen_string_literal: true

require_relative "../../model"

class PostgresVpcEndpointAwsResource < Sequel::Model
  many_to_one :vpc_endpoint, class: :PostgresVpcEndpoint, key: :id, read_only: true

  plugin ResourceMethods, referencing: UBID::TYPE_POSTGRES_VPC_ENDPOINT
end

# Table: postgres_vpc_endpoint_aws_resource
# Columns:
#  id                 | uuid   | PRIMARY KEY
#  service_region     | text   | NOT NULL
#  vpc_endpoint_id    | text   |
#  vpc_endpoint_state | text   |
#  dns_name           | text   |
#  subnet_ids         | text[] | NOT NULL DEFAULT '{}'::text[]
#  security_group_id  | text   |
# Indexes:
#  postgres_vpc_endpoint_aws_resource_pkey | PRIMARY KEY btree (id)
# Foreign key constraints:
#  postgres_vpc_endpoint_aws_resource_id_fkey | (id) REFERENCES postgres_vpc_endpoint(id) ON DELETE CASCADE
