# frozen_string_literal: true

require "excon"
require "json"
require "time"

module ChcNotificationQueue
  def self.enabled?
    !Config.chc_notification_queue_url.to_s.empty?
  end

  def self.notify_postgres_failover(resource_ubid:, server_ubid:, mode:, ts_completed:)
    return unless enabled?

    message = {
      notification: {
        # One name per mode: CP gates each separately.
        notificationName: "postgres_failover_#{mode}",
        resourceId: resource_ubid,
        resourceType: "postgres",
        payload: {mode:, ts_completed:},
      },
      # A server is promoted once, so retries dedup on this.
      identifier: "failover:#{server_ubid}",
    }
    client.send_message(queue_url: Config.chc_notification_queue_url, message_body: JSON.generate(message))
    Clog.emit("chc postgres failover notification sent", {chc_failover_notification: {resource_ubid:, mode:, identifier: message[:identifier]}})
    nil
  end

  def self.queue_region
    Config.chc_notification_queue_url[%r{sqs\.([a-z0-9-]+)\.amazonaws\.com}, 1]
  end

  CLIENT_TIMEOUTS = {http_open_timeout: 5, http_read_timeout: 10, retry_limit: 1}.freeze

  # Not memoized: clover_freeze freezes this module.
  def self.client
    require "aws-sdk-sqs"
    options = {region: queue_region, **CLIENT_TIMEOUTS}
    options[:credentials] = gcp_credentials unless Config.chc_notification_aws_role_arn.to_s.empty?
    Aws::SQS::Client.new(**options)
  end

  # Standard GCP metadata endpoint; only the requested audience varies.
  GCP_IDENTITY_URL = "http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/identity"

  def self.gcp_credentials
    token = Excon.get(
      GCP_IDENTITY_URL,
      query: {audience: Config.chc_notification_gcp_audience},
      headers: {"Metadata-Flavor" => "Google"},
      expects: 200, debug_response: true, disable_proxy: true, connect_timeout: 5, read_timeout: 10,
    ).body
    creds = Aws::STS::Client.new(region: queue_region, credentials: nil, **CLIENT_TIMEOUTS).assume_role_with_web_identity(
      role_arn: Config.chc_notification_aws_role_arn, role_session_name: "clickgres-workers", web_identity_token: token,
    ).credentials
    Aws::Credentials.new(creds.access_key_id, creds.secret_access_key, creds.session_token)
  end
end
