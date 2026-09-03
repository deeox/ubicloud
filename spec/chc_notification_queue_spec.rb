# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe ChcNotificationQueue do
  let(:queue_url) { "https://sqs.us-east-2.amazonaws.com/662591887723/NotificationEventQueue-dev" }

  before do
    require "aws-sdk-sqs"
    allow(Config).to receive(:chc_notification_queue_url).and_return(queue_url)
  end

  describe ".notify_postgres_failover" do
    it "no-ops without constructing a client when the queue url is blank" do
      allow(Config).to receive(:chc_notification_queue_url).and_return("")
      expect(Aws::SQS::Client).not_to receive(:new)
      described_class.notify_postgres_failover(resource_ubid: "pgubid", server_ubid: "srvubid", mode: "planned", ts_completed: "2026-08-05T18:00:00Z")
    end

    it "sends the CP notification contract with a stable identifier" do
      sqs = instance_double(Aws::SQS::Client)
      expect(Aws::SQS::Client).to receive(:new).with(region: "us-east-2", http_open_timeout: 5, http_read_timeout: 10, retry_limit: 1).and_return(sqs)
      expect(sqs).to receive(:send_message) do |args|
        expect(args[:queue_url]).to eq(queue_url)
        body = JSON.parse(args[:message_body])
        notification = body["notification"]
        expect(notification["notificationName"]).to eq("postgres_failover_unplanned")
        expect(notification["resourceId"]).to eq("pgubid")
        expect(notification["resourceType"]).to eq("postgres")
        expect(notification["payload"]).to eq("mode" => "unplanned", "ts_completed" => "2026-08-05T18:00:00Z")
        expect(body["identifier"]).to eq("failover:srvubid")
      end
      described_class.notify_postgres_failover(resource_ubid: "pgubid", server_ubid: "srvubid", mode: "unplanned", ts_completed: "2026-08-05T18:00:00Z")
    end
  end
end
