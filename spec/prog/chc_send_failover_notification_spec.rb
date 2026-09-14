# frozen_string_literal: true

require_relative "../model/spec_helper"

RSpec.describe Prog::ChcSendFailoverNotification do
  subject(:prog) { described_class.new(strand) }

  let(:strand) {
    Strand.create(
      prog: "ChcSendFailoverNotification", label: "start",
      stack: [{"resource_ubid" => "pgubid", "server_ubid" => "srvubid", "mode" => "unplanned", "ts_completed" => "2026-08-05T18:00:00Z"}],
    )
  }

  let(:networking_error) { Seahorse::Client::NetworkingError.new(SocketError.new("sqs down")) }

  describe "#start" do
    it "sends the notification from the frame and pops" do
      expect(ChcNotificationQueue).to receive(:notify_postgres_failover).with(
        resource_ubid: "pgubid", server_ubid: "srvubid", mode: "unplanned", ts_completed: "2026-08-05T18:00:00Z",
      )
      expect { prog.start }.to exit({"msg" => "sent"})
    end

    it "re-raises wire errors below the attempt limit so respirate retries with backoff" do
      strand.update(try: 1)
      expect(ChcNotificationQueue).to receive(:notify_postgres_failover).and_raise(networking_error)
      expect { prog.start }.to raise_error(Seahorse::Client::NetworkingError, "sqs down")
    end

    context "with GCP credentials" do
      before do
        allow(Config).to receive_messages(
          chc_notification_queue_url: "https://sqs.us-east-2.amazonaws.com/662591887723/NotificationEventQueue-dev",
          chc_notification_aws_role_arn: "arn:aws:iam::662591887723:role/gcp-us-east1-clickgres-workers-notifications-sqs",
          chc_notification_gcp_audience: "112873946262270546468",
        )
        stub_request(:get, "#{ChcNotificationQueue::GCP_IDENTITY_URL}?audience=112873946262270546468")
          .to_raise(Excon::Error::Timeout.new("metadata timeout"))
      end

      it "re-raises metadata-server errors below the attempt limit" do
        strand.update(try: 1)
        expect { prog.start }.to raise_error(Excon::Error::Timeout, "metadata timeout")
      end

      it "gives up on metadata-server errors at the attempt limit" do
        strand.update(try: described_class::MAX_ATTEMPTS)
        expect(Clog).to receive(:emit).with("chc failover notification failed", hash_including(server_ubid: "srvubid")).and_call_original
        expect { prog.start }.to exit({"msg" => "gave up after #{described_class::MAX_ATTEMPTS} attempts"})
      end
    end

    it "logs and pops once the attempt limit is exhausted" do
      strand.update(try: described_class::MAX_ATTEMPTS)
      expect(ChcNotificationQueue).to receive(:notify_postgres_failover).and_raise(networking_error)
      expect(Clog).to receive(:emit).with("chc failover notification failed", hash_including(server_ubid: "srvubid")).and_call_original
      expect { prog.start }.to exit({"msg" => "gave up after #{described_class::MAX_ATTEMPTS} attempts"})
    end

    it "propagates a non-wire error even past the attempt limit so a notifier bug stays visible" do
      strand.update(try: described_class::MAX_ATTEMPTS)
      expect(ChcNotificationQueue).to receive(:notify_postgres_failover).and_raise(ArgumentError.new("bad kwargs"))
      expect(Clog).not_to receive(:emit)
      expect { prog.start }.to raise_error(ArgumentError, "bad kwargs")
    end
  end
end
