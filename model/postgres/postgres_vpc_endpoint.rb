# frozen_string_literal: true

require_relative "../../model"

# A consumer-side private endpoint from a PostgreSQL resource's VPC to a
# producer service (AWS PrivateLink or GCP Private Service Connect), with
# optional records for it in a private zone attached to the VPC. Provider
# state lives in the provider sibling row.
class PostgresVpcEndpoint < Sequel::Model
  one_to_one :strand, key: :id, read_only: true
  many_to_one :postgres_resource, read_only: true
  many_to_one :private_dns_zone, class: :PostgresIntegrationPrivateDnsZone, read_only: true
  one_to_one :aws_resource, class: :PostgresVpcEndpointAwsResource, key: :id, read_only: true
  one_to_one :gcp_resource, class: :PostgresVpcEndpointGcpResource, key: :id, read_only: true

  plugin :association_dependencies, aws_resource: :destroy, gcp_resource: :destroy
  plugin ResourceMethods
  plugin ProviderDispatcher, __FILE__
  plugin SemaphoreMethods, :destroy, :update_dns_records, :detach_private_dns_zone, :refresh_state
  dataset_module Pagination

  module State
    CREATING = "creating"
    PENDING_ACCEPTANCE = "pending_acceptance"
    AVAILABLE = "available"
    FAILED = "failed"
    DELETING = "deleting"
  end

  MAX_PER_RESOURCE = 20
  MAX_DNS_RECORDS = 100

  def location
    postgres_resource.location
  end

  def display_location
    postgres_resource.display_location
  end

  def display_state
    (destroy_set? || destroying_set?) ? State::DELETING : state
  end

  def dns_record_names
    dns_records.to_a
  end

  # The API reports desired DNS state: a detach in flight already shows no zone.
  def display_private_dns_zone
    private_dns_zone&.name unless detach_private_dns_zone_set?
  end

  def display_dns_records
    detach_private_dns_zone_set? ? [].freeze : dns_record_names
  end

  def self.validate_private_dns(postgres_resource, zone, records)
    if zone.nil?
      unless records.nil? || records.empty?
        fail Validation::ValidationFailed.new({dns_records: "DNS records need a private DNS zone"})
      end
      return [nil, []]
    end

    zone = Validation::VpcEndpoint.validate_postgres_private_dns_zone(zone, Config.postgres_vpc_endpoint_dns_domains, [postgres_resource.hostname_suffix])
    [zone, Validation::VpcEndpoint.validate_postgres_private_dns_records(records, zone)]
  end

  # Names of the given list that another endpoint of the zone already owns.
  def self.taken_dns_records(zone, fqdns, except: nil)
    ds = where(private_dns_zone_id: zone.id).where(Sequel.pg_array_op(:dns_records).overlaps(Sequel.pg_array(fqdns, :text)))
    ds = ds.exclude(id: except.id) if except
    ds.select_map(:dns_records).flatten & fqdns
  end

  def self.refuse_taken_dns_records(zone, fqdns, except: nil)
    taken = taken_dns_records(zone, fqdns, except:)
    return if taken.empty?

    fail Validation::ValidationFailed.new({dns_records: "Already used by another endpoint of this zone: #{taken.join(", ")}"})
  end

  def replace_dns_records(fqdns)
    unless private_dns_zone_id
      fail Validation::ValidationFailed.new({dns_records: "The endpoint has no private DNS zone; set private_dns_zone together with the records"})
    end
    fqdns = Validation::VpcEndpoint.validate_postgres_private_dns_records(fqdns, private_dns_zone.name)

    DB.transaction do
      private_dns_zone.lock!
      refuse_dns_change_in_flight
      # make sure new FQDNs are not conflicting with other endpoints of the zone
      PostgresVpcEndpoint.refuse_taken_dns_records(private_dns_zone, fqdns, except: self)
      update(dns_records: Sequel.pg_array(fqdns, :text))
      incr_update_dns_records
    end
  end

  # No zone to a zone. Changing the zone of an endpoint that has one is a
  # detach followed by an attach, so one row never references two zones.
  def attach_private_dns_zone(zone_name, fqdns)
    zone_name, fqdns = PostgresVpcEndpoint.validate_private_dns(postgres_resource, zone_name, fqdns)
    if private_dns_zone_id
      unless private_dns_zone.name == zone_name
        fail Validation::ValidationFailed.new({private_dns_zone: "The endpoint already has zone #{private_dns_zone.name}; detach it first by setting private_dns_zone to an empty string"})
      end
      return replace_dns_records(fqdns)
    end

    DB.transaction do
      postgres_resource.lock!
      refuse_dns_change_in_flight
      zone = PostgresIntegrationPrivateDnsZone.find_or_create(postgres_resource, zone_name)
      ensure_private_dns_zone_provider_resource(zone)
      PostgresVpcEndpoint.refuse_taken_dns_records(zone, fqdns)
      update(private_dns_zone_id: zone.id, dns_records: Sequel.pg_array(fqdns, :text))
      incr_update_dns_records
    end
  end

  # A zone to no zone. The columns keep their values until the provider nexus
  # has removed the records and, when this was the zone's last endpoint, the
  # zone itself; it clears them together once that is done.
  def request_private_dns_zone_detach
    unless private_dns_zone_id
      fail Validation::ValidationFailed.new({private_dns_zone: "The endpoint has no private DNS zone"})
    end

    DB.transaction do
      postgres_resource.lock!
      refuse_dns_change_in_flight
      incr_detach_private_dns_zone
    end
  end

  private

  def refuse_dns_change_in_flight
    return unless detach_private_dns_zone_set?(cached: false)

    fail Validation::ValidationFailed.new({private_dns_zone: "A private DNS zone change is in progress; retry once it has finished"})
  end
end

# Table: postgres_vpc_endpoint
# Columns:
#  id                   | uuid                     | PRIMARY KEY DEFAULT gen_random_ubid_uuid(878)
#  created_at           | timestamp with time zone | NOT NULL DEFAULT CURRENT_TIMESTAMP
#  postgres_resource_id | uuid                     | NOT NULL
#  private_dns_zone_id  | uuid                     |
#  service_name         | text                     | NOT NULL
#  dns_records          | text[]                   | NOT NULL DEFAULT '{}'::text[]
#  state                | text                     | NOT NULL DEFAULT 'creating'::text
#  error                | text                     |
# Indexes:
#  postgres_vpc_endpoint_pkey                                  | PRIMARY KEY btree (id)
#  postgres_vpc_endpoint_postgres_resource_id_service_name_key | UNIQUE btree (postgres_resource_id, service_name)
#  postgres_vpc_endpoint_private_dns_zone_id_index             | btree (private_dns_zone_id)
# Check constraints:
#  postgres_vpc_endpoint_dns_check   | ((private_dns_zone_id IS NULL) = (cardinality(dns_records) = 0))
#  postgres_vpc_endpoint_state_check | (state = ANY (ARRAY['creating'::text, 'pending_acceptance'::text, 'available'::text, 'failed'::text, 'deleting'::text]))
# Foreign key constraints:
#  postgres_vpc_endpoint_postgres_resource_id_fkey | (postgres_resource_id) REFERENCES postgres_resource(id)
#  postgres_vpc_endpoint_private_dns_zone_id_fkey  | (private_dns_zone_id) REFERENCES postgres_integration_private_dns_zone(id)
# Referenced By:
#  postgres_vpc_endpoint_aws_resource | postgres_vpc_endpoint_aws_resource_id_fkey | (id) REFERENCES postgres_vpc_endpoint(id) ON DELETE CASCADE
#  postgres_vpc_endpoint_gcp_resource | postgres_vpc_endpoint_gcp_resource_id_fkey | (id) REFERENCES postgres_vpc_endpoint(id) ON DELETE CASCADE
