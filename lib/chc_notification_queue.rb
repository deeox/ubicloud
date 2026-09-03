# frozen_string_literal: true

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
    Aws::SQS::Client.new(region: queue_region, **CLIENT_TIMEOUTS)
  end
end
