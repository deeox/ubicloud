# frozen_string_literal: true

require_relative "../../model"

# Cloud DNS state of a PostgresIntegrationPrivateDnsZone, keyed by its id.
class PostgresIntegrationPrivateDnsZoneGcpResource < Sequel::Model
  many_to_one :zone, class: :PostgresIntegrationPrivateDnsZone, key: :id, read_only: true

  plugin ResourceMethods, referencing: UBID::TYPE_ETC
end

# Table: postgres_integration_private_dns_zone_gcp_resource
# Columns:
#  id           | uuid | PRIMARY KEY
#  managed_zone | text |
# Indexes:
#  postgres_integration_private_dns_zone_gcp_resource_pkey | PRIMARY KEY btree (id)
# Foreign key constraints:
#  postgres_integration_private_dns_zone_gcp_resource_id_fkey | (id) REFERENCES postgres_integration_private_dns_zone(id) ON DELETE CASCADE
