# frozen_string_literal: true

module Validation
  # Input checks for PostgreSQL VPC endpoints: the producer's service name and
  # the private DNS zone and records attached to an endpoint.
  module VpcEndpoint
    AWS_VPC_ENDPOINT_SERVICE_NAME = /\Acom\.amazonaws\.vpce\.([a-z]{2}(?:-gov)?-[a-z]+-\d)\.vpce-svc-[0-9a-f]{17}\z/
    GCP_SERVICE_ATTACHMENT = %r{\A(?:https://www\.googleapis\.com/compute/v1/)?projects/[a-z][a-z0-9-]{4,28}[a-z0-9]/regions/([a-z]+-[a-z]+\d)/serviceAttachments/[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?\z}
    PRIVATE_DNS_LABEL = /[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?/
    PRIVATE_DNS_NAME = /\A#{PRIVATE_DNS_LABEL}(?:\.#{PRIVATE_DNS_LABEL})+\z/
    PRIVATE_DNS_NAME_MAX_LENGTH = 253

    # Returns the producer region carried in the service name.
    def self.validate_aws_vpc_endpoint_service_name(service_name)
      unless (match = AWS_VPC_ENDPOINT_SERVICE_NAME.match(service_name))
        fail ValidationFailed.new({service_name: "Must be an AWS endpoint service name like com.amazonaws.vpce.eu-west-1.vpce-svc-0123456789abcdef0"})
      end
      match[1]
    end

    # Returns the region carried in the service attachment URI; a PSC endpoint
    # must be created in that region.
    def self.validate_gcp_service_attachment(service_attachment)
      unless (match = GCP_SERVICE_ATTACHMENT.match(service_attachment))
        fail ValidationFailed.new({service_name: "Must be a service attachment like projects/my-project/regions/us-east1/serviceAttachments/my-service"})
      end
      match[1]
    end

    def self.normalize_private_dns_name(name)
      name.to_s.strip.downcase.delete_suffix(".")
    end

    def self.private_dns_name?(name)
      name.length <= PRIVATE_DNS_NAME_MAX_LENGTH && name.match?(PRIVATE_DNS_NAME)
    end

    # A private zone attached to the VPC answers NXDOMAIN for every name under
    # it that it lacks, so the zone must be a strict subdomain of one of
    # allowed_domains, and may neither contain nor fall under any of
    # shadowed_domains, which carry names the database itself needs.
    def self.validate_postgres_private_dns_zone(zone, allowed_domains, shadowed_domains)
      zone = normalize_private_dns_name(zone)
      fail ValidationFailed.new({private_dns_zone: "Must be a domain name with at least two labels"}) unless private_dns_name?(zone)
      unless allowed_domains.any? { zone.end_with?(".#{it}") }
        fail ValidationFailed.new({private_dns_zone: "Must be a subdomain of one of: #{allowed_domains.join(", ")}"})
      end
      if (shadowed = shadowed_domains.find { it == zone || it.end_with?(".#{zone}") || zone.end_with?(".#{it}") })
        fail ValidationFailed.new({private_dns_zone: "Would shadow the database hostname domain #{shadowed} inside the VPC"})
      end
      zone
    end

    # Fully qualified names strictly under the zone, at any depth; the apex
    # itself cannot carry a CNAME.
    def self.validate_postgres_private_dns_records(records, zone)
      records = Array(records).map { normalize_private_dns_name(it) }
      fail ValidationFailed.new({dns_records: "At least one DNS record is required when a private DNS zone is set"}) if records.empty?
      fail ValidationFailed.new({dns_records: "At most #{PostgresVpcEndpoint::MAX_DNS_RECORDS} DNS records per endpoint"}) if records.length > PostgresVpcEndpoint::MAX_DNS_RECORDS
      unless (invalid = records.reject { private_dns_name?(it) }).empty?
        fail ValidationFailed.new({dns_records: "Not a valid DNS name: #{invalid.join(", ")}"})
      end
      unless (outside = records.reject { it.end_with?(".#{zone}") }).empty?
        fail ValidationFailed.new({dns_records: "Each record must be a fully qualified name under #{zone}: #{outside.join(", ")}"})
      end
      unless (repeated = records.tally.select { |_, n| n > 1 }.keys).empty?
        fail ValidationFailed.new({dns_records: "Each record can be listed once: #{repeated.join(", ")}"})
      end
      records
    end
  end
end
