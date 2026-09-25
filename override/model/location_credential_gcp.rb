# frozen_string_literal: true

# The instances client cannot manage standalone disks.
class LocationCredentialGcp
  module PrependMethods
    def disks_client
      @disks_client ||= Google::Cloud::Compute::V1::Disks::Rest::Client.new(&config_block)
    end
  end
end
