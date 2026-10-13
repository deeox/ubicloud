# frozen_string_literal: true

require_relative "../../model"

# Route53 state of a PostgresPrivateDnsZone, keyed by its id.
class PostgresPrivateDnsZoneAwsResource < Sequel::Model
  many_to_one :zone, class: :PostgresPrivateDnsZone, key: :id, read_only: true

  plugin ResourceMethods, referencing: UBID::TYPE_ETC
end

# Table: postgres_private_dns_zone_aws_resource
# Columns:
#  id             | uuid | PRIMARY KEY
#  hosted_zone_id | text |
# Indexes:
#  postgres_private_dns_zone_aws_resource_pkey | PRIMARY KEY btree (id)
# Foreign key constraints:
#  postgres_private_dns_zone_aws_resource_id_fkey | (id) REFERENCES postgres_private_dns_zone(id) ON DELETE CASCADE
