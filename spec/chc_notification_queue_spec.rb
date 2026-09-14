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
      expect(Config).to receive(:chc_notification_queue_url).and_return("")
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

  describe ".client" do
    let(:role_arn) { "arn:aws:iam::662591887723:role/gcp-us-east1-clickgres-workers-notifications-sqs" }
    let(:audience) { "112873946262270546468" }
    let(:identity_url) { "#{described_class::GCP_IDENTITY_URL}?audience=#{audience}" }

    before do
      allow(Config).to receive_messages(chc_notification_aws_role_arn: role_arn, chc_notification_gcp_audience: audience)
    end

    it "exchanges the workers GSA token over unsigned regional STS and signs both failover notifications" do
      stub_request(:get, identity_url).with(headers: {"Metadata-Flavor" => "Google"}).to_return(status: 200, body: "gcp-id-token")
      sts = stub_request(:post, "https://sts.us-east-2.amazonaws.com/").with { |req|
        !req.headers.key?("Authorization") &&
          req.body.include?("Action=AssumeRoleWithWebIdentity") &&
          req.body.include?("RoleArn=#{URI.encode_www_form_component(role_arn)}") &&
          req.body.include?("RoleSessionName=clickgres-workers") &&
          req.body.include?("WebIdentityToken=gcp-id-token")
      }.to_return(status: 200, headers: {"Content-Type" => "text/xml"}, body: <<~XML)
        <AssumeRoleWithWebIdentityResponse xmlns="https://sts.amazonaws.com/doc/2011-06-15/">
          <AssumeRoleWithWebIdentityResult>
            <Credentials>
              <AccessKeyId>AKIA</AccessKeyId>
              <SecretAccessKey>secret</SecretAccessKey>
              <SessionToken>session</SessionToken>
              <Expiration>2026-09-04T00:00:00Z</Expiration>
            </Credentials>
          </AssumeRoleWithWebIdentityResult>
        </AssumeRoleWithWebIdentityResponse>
      XML

      expect(Aws::SQS::Client).to receive(:new).twice.and_wrap_original do |original, options|
        expect(options).to include(region: "us-east-2", http_open_timeout: 5, http_read_timeout: 10, retry_limit: 1)
        creds = options.fetch(:credentials)
        expect([creds.access_key_id, creds.secret_access_key, creds.session_token]).to eq(["AKIA", "secret", "session"])
        original.call(**options)
      end

      %w[planned unplanned].each do |mode|
        message_body = JSON.generate(
          notification: {
            notificationName: "postgres_failover_#{mode}", resourceId: "pgubid", resourceType: "postgres",
            payload: {mode:, ts_completed: "2026-08-05T18:00:00Z"},
          },
          identifier: "failover:srvubid",
        )
        sqs = stub_request(:post, queue_url).with(
          headers: {"X-Amz-Security-Token" => "session", "X-Amz-Target" => "AmazonSQS.SendMessage"},
        ).with { |req|
          req.headers.fetch("Authorization").include?("Credential=AKIA/") &&
            JSON.parse(req.body) == {"QueueUrl" => queue_url, "MessageBody" => message_body}
        }.to_return(
          status: 200, headers: {"Content-Type" => "application/x-amz-json-1.0"},
          body: JSON.generate(MD5OfMessageBody: OpenSSL::Digest::MD5.hexdigest(message_body), MessageId: "notification-id"),
        )

        described_class.notify_postgres_failover(resource_ubid: "pgubid", server_ubid: "srvubid", mode:, ts_completed: "2026-08-05T18:00:00Z")
        expect(sqs).to have_been_requested
      end
      expect(sts).to have_been_requested.twice
    end

    it "surfaces the metadata server's rejection instead of forwarding its body as a token" do
      stub_request(:get, identity_url).to_return(status: 400, body: "non-empty audience parameter required")
      expect(Aws::SQS::Client).not_to receive(:new)
      expect { described_class.client }.to raise_error(Excon::Error::BadRequest, /audience parameter required/)
    end

    context "with a blank role arn" do
      let(:role_arn) { "" }

      it "uses the ambient credential chain" do
        expect(Aws::SQS::Client).to receive(:new).with(region: "us-east-2", http_open_timeout: 5, http_read_timeout: 10, retry_limit: 1)
        described_class.client
      end
    end
  end
end
