# frozen_string_literal: true

# Validates the provider-neutral part of a request, creates the endpoint with
# its zone, and leaves the provider-specific checks and rows to the provider
# nexus it then starts; holds no labels of its own.
class Prog::Postgres::PostgresVpcEndpointNexus
  PROVIDER_PROGS = {"aws" => "Postgres::Aws::VpcEndpointNexus", "gcp" => "Postgres::Gcp::VpcEndpointNexus"}.freeze

  def self.assemble(postgres_resource_id, service_name:, private_dns_zone: nil, dns_records: nil)
    unless (postgres_resource = PostgresResource[postgres_resource_id])
      fail "No existing PostgresResource"
    end
    unless (prog = PROVIDER_PROGS[postgres_resource.location.provider_dispatcher_group_name])
      fail Validation::ValidationFailed.new({service_name: "VPC endpoints are only supported on AWS and GCP"})
    end
    provider = Object.const_get("Prog::#{prog}")

    provider.validate_service_name(service_name)
    zone_name, fqdns = PostgresVpcEndpoint.validate_private_dns(postgres_resource, private_dns_zone, dns_records)

    DB.transaction do
      postgres_resource.lock!
      if postgres_resource.destroy_set? || postgres_resource.destroying_set?
        fail Validation::ValidationFailed.new({service_name: "The database is being deleted"})
      end
      provider.check_network_ready(postgres_resource)
      endpoints = postgres_resource.vpc_endpoints_dataset
      if endpoints.count >= PostgresVpcEndpoint::MAX_PER_RESOURCE
        fail Validation::ValidationFailed.new({service_name: "A database can have at most #{PostgresVpcEndpoint::MAX_PER_RESOURCE} VPC endpoints"})
      end
      unless endpoints.where(service_name:).empty?
        fail Validation::ValidationFailed.new({service_name: "An endpoint to #{service_name} already exists for this database"})
      end

      zone = nil
      if zone_name
        zone = PostgresIntegrationPrivateDnsZone.find_or_create(postgres_resource, zone_name)
        PostgresVpcEndpoint.refuse_taken_dns_records(zone, fqdns)
      end

      vpc_endpoint = PostgresVpcEndpoint.create(
        postgres_resource_id: postgres_resource.id,
        private_dns_zone_id: zone&.id,
        service_name:,
        dns_records: Sequel.pg_array(fqdns, :text),
      )
      vpc_endpoint.ensure_private_dns_zone_provider_resource(zone) if zone
      provider.create_provider_resource(vpc_endpoint)
      Strand.create_with_id(vpc_endpoint, prog:, label: "start")
    end
  end
end
