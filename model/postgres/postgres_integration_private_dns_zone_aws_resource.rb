# frozen_string_literal: true

require_relative "../../model"

# Route53 state of a PostgresIntegrationPrivateDnsZone, keyed by its id.
class PostgresIntegrationPrivateDnsZoneAwsResource < Sequel::Model
  many_to_one :zone, class: :PostgresIntegrationPrivateDnsZone, key: :id, read_only: true

  plugin ResourceMethods, referencing: UBID::TYPE_ETC
end

# Table: postgres_integration_private_dns_zone_aws_resource
# Columns:
#  id             | uuid | PRIMARY KEY
#  hosted_zone_id | text |
# Indexes:
#  postgres_integration_private_dns_zone_aws_resource_pkey | PRIMARY KEY btree (id)
# Foreign key constraints:
#  postgres_integration_private_dns_zone_aws_resource_id_fkey | (id) REFERENCES postgres_integration_private_dns_zone(id) ON DELETE CASCADE
