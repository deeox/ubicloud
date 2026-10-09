# frozen_string_literal: true

require "aws-sdk-cloudwatch"

class LocationCredentialAws
  CLOUDWATCH_TIMEOUT_SECONDS = 5

  module PrependMethods
    def cloudwatch_client
      @cloudwatch_client ||= Aws::CloudWatch::Client.new(
        region: location.name,
        credentials:,
        http_open_timeout: CLOUDWATCH_TIMEOUT_SECONDS,
        http_read_timeout: CLOUDWATCH_TIMEOUT_SECONDS,
        retry_limit: 1,
      )
    end
  end
end
