# frozen_string_literal: true

require_relative "../../../model/spec_helper"

RSpec.describe PostgresResource::PrependMethods do # rubocop:disable RSpec/SpecFilePathFormat
  let(:project) { Project.create(name: "postgres-resource") }
  let(:location_id) { Location::HETZNER_FSN1_ID }
  let(:resource) { create_postgres_resource(project:, location_id:) }

  describe "#read_replica_type" do
    it "is none for a non-replica resource" do
      expect(resource.read_replica_type).to eq(PostgresResource::ReadReplicaType::NONE)
    end

    it "is regional for a read replica" do
      parent = create_postgres_resource(project:, location_id:)
      resource.update(parent_id: parent.id)
      expect(resource.read_replica_type).to eq(PostgresResource::ReadReplicaType::REGIONAL)
    end
  end

  describe "#send_failover_notification" do
    let(:notification_strands) { Strand.where(prog: "ChcSendFailoverNotification") }

    before do
      allow(Config).to receive(:chc_notification_queue_url)
        .and_return("https://sqs.us-east-2.amazonaws.com/662591887723/NotificationEventQueue-dev")
    end

    it "creates a notification strand keyed to the representative server instead of emailing" do
      server = create_postgres_server(resource:)
      expect(Util).not_to receive(:send_email)
      resource.send_failover_notification(mode: "unplanned")
      expect(notification_strands.count).to eq(1)
      notification = notification_strands.first
      expect(notification.label).to eq("start")
      expect(notification.stack[0]).to include(
        "resource_ubid" => resource.ubid, "server_ubid" => server.ubid, "mode" => "unplanned",
      )
      expect(notification.stack[0]["ts_completed"]).to match(/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\z/)
    end

    it "creates a strand the notification prog can run as-is" do
      server = create_postgres_server(resource:)
      resource.send_failover_notification(mode: "planned")
      notification = notification_strands.first
      expect(ChcNotificationQueue).to receive(:notify_postgres_failover).with(
        resource_ubid: resource.ubid, server_ubid: server.ubid, mode: "planned",
        ts_completed: notification.stack[0].fetch("ts_completed"),
      )
      expect { Prog::ChcSendFailoverNotification.new(notification).start }.to exit({"msg" => "sent"})
    end

    it "falls back to the upstream email when the queue is not configured" do
      allow(Config).to receive(:chc_notification_queue_url).and_return(nil)
      expect(Util).to receive(:send_email).with(anything, "PostgreSQL Failover: #{resource.name}", hash_including(greeting: "Hello,"))
      resource.send_failover_notification(mode: "unplanned")
      expect(notification_strands).to be_empty
    end
  end

  describe "#display_state" do
    before { project.set_ff_chc_postgres_deactivate_lockout(true) }

    it "returns 'deactivated' when the chc_state tag is set" do
      resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_state", "value" => "deactivated"}]))
      expect(resource.display_state).to eq("deactivated")
    end

    it "returns 'deleting' (super) when destroy is set, even if chc_state=deactivated tag is present" do
      resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_state", "value" => "deactivated"}]))
      resource.incr_destroy
      expect(resource.display_state).to eq("deleting")
    end

    it "returns 'deleting' (super) when destroying is set (destroy strand mid-flight)" do
      resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_state", "value" => "deactivated"}]))
      resource.incr_destroying
      expect(resource.display_state).to eq("deleting")
    end

    it "delegates to super when no chc_state tag is set" do
      allow(resource).to receive(:representative_server).and_return(
        instance_double(PostgresServer, strand: instance_double(Strand, label: "wait"), restart_set?: false),
      )
      expect(resource.display_state).not_to eq("deactivated")
    end

    it "ignores customer tags whose key is 'chc_state' but value differs from 'deactivated'" do
      resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_state", "value" => "something_else"}]))
      allow(resource).to receive(:representative_server).and_return(
        instance_double(PostgresServer, strand: instance_double(Strand, label: "wait"), restart_set?: false),
      )
      expect(resource.display_state).not_to eq("deactivated")
    end

    it "delegates to super when the chc_postgres_deactivate_lockout feature flag is OFF for the project" do
      project.set_ff_chc_postgres_deactivate_lockout(false)
      resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_state", "value" => "deactivated"}]))
      allow(resource).to receive(:representative_server).and_return(
        instance_double(PostgresServer, strand: instance_double(Strand, label: "wait"), restart_set?: false),
      )
      expect(resource.display_state).not_to eq("deactivated")
    end
  end

  describe "#deactivate_requested?" do
    it "returns true when chc_state=deactivated tag is present" do
      resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_state", "value" => "deactivated"}]))
      expect(resource.deactivate_requested?).to be(true)
    end

    it "returns false when no chc_state tag is present" do
      expect(resource.deactivate_requested?).to be(false)
    end

    it "returns false when chc_state tag has a different value" do
      resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_state", "value" => "other"}]))
      expect(resource.deactivate_requested?).to be(false)
    end
  end

  describe "#deactivated?" do
    it "returns true when both chc_state and chc_deactivated_at tags are set" do
      resource.update(tags: Sequel.pg_jsonb([
        {"key" => "chc_state", "value" => "deactivated"},
        {"key" => "chc_deactivated_at", "value" => "2026-01-01T00:00:00Z"},
      ]))
      expect(resource.deactivated?).to be(true)
    end

    it "returns false when only chc_state is present (legacy hotfix row)" do
      resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_state", "value" => "deactivated"}]))
      expect(resource.deactivated?).to be(false)
    end

    it "returns false when neither tag is present" do
      expect(resource.deactivated?).to be(false)
    end
  end

  describe "#wal_listener_cluster" do
    it "is nil when the resource's location has no cluster configured" do
      expect(resource.wal_listener_cluster).to be_nil
    end

    it "delegates to the location's wal_listener_cluster when present" do
      cluster = PostgresWalListenerCluster.create(cluster_name: "c") { it.id = resource.location_id }
      expect(resource.wal_listener_cluster).to eq(cluster)
    end
  end
end
