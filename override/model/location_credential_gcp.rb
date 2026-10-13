# frozen_string_literal: true

require "google/apis/dns_v1"
require "google/apis/monitoring_v3"

class LocationCredentialGcp
  MONITORING_TIMEOUT_SECONDS = 5

  module PrependMethods
    # The instances client cannot manage standalone disks.
    def disks_client
      @disks_client ||= Google::Cloud::Compute::V1::Disks::Rest::Client.new(&config_block)
    end

    def forwarding_rules_client
      @forwarding_rules_client ||= Google::Cloud::Compute::V1::ForwardingRules::Rest::Client.new(&config_block)
    end

    def dns_client
      @dns_client ||= Google::Apis::DnsV1::DnsService.new.tap { it.authorization = auth_credentials }
    end

    def monitoring_client
      @monitoring_client ||= begin
        client = Google::Apis::MonitoringV3::MonitoringService.new
        client.authorization = auth_credentials
        client.client_options.open_timeout_sec = MONITORING_TIMEOUT_SECONDS
        client.client_options.read_timeout_sec = MONITORING_TIMEOUT_SECONDS
        client
      end
    end
  end
end
