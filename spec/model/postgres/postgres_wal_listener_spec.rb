# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe PostgresWalListener do
  subject(:listener) {
    described_class.create(
      postgres_resource_id: resource.id,
      name: "#{resource.ubid}-listener",
    )
  }

  let(:project) { Project.create(name: "test-project") }
  let(:location_id) { Location::HETZNER_FSN1_ID }
  let(:resource) { create_postgres_resource(project:, location_id:) }

  it "has a ubid with the w1 type prefix" do
    expect(listener.ubid).to start_with("w1")
  end

  it "belongs to its resource" do
    expect(listener.resource).to eq(resource)
    expect(resource.reload.wal_listener).to eq(listener)
  end

  it "connects under its ubid, so synchronous_standby_names needs no quoting" do
    expect(listener.application_name).to eq(listener.ubid)
    expect(listener.application_name).to match(/\A[a-z0-9]{26}\z/)
  end

  describe "#connected?" do
    it "is false by default (provisioning)" do
      expect(listener.connection_status).to eq("provisioning")
      expect(listener.connected?).to be false
    end

    it "is true when connection_status is connected" do
      listener.update(connection_status: PostgresWalListener::ListenerStatus::CONNECTED)
      expect(listener.connected?).to be true
    end
  end

  describe "Option B control API" do
    before { listener.update(control_client_common_name: "cp-cn") }

    describe "#control_client" do
      # Stubs the CR read so only the endpoint resolution varies. The cluster row
      # has to be present for any of it to run.
      def stub_cr(listener, cr)
        eks = instance_double(WalListener::ClusterClient)
        allow(listener.resource).to receive(:wal_listener_cluster).and_return(instance_double(PostgresWalListenerCluster, client: eks))
        allow(eks).to receive(:get_wal_listener).with(listener.name).and_return(cr)
      end

      it "is nil when the region has no wal_listener_cluster" do
        allow(listener.resource).to receive(:wal_listener_cluster).and_return(nil)
        expect(listener.control_client).to be_nil
      end

      it "builds a client from the persisted control-plane cert (no minting on the hot path)" do
        listener.update(control_client_cert: "cert", control_client_cert_key: "key")
        stub_cr(listener, {status: {controlEndpoint: "lb.example.com:8444"}})
        expect(listener).not_to receive(:mint_control_client_certificate)
        expect(listener.control_client).to be_a(WalListener::ControlClient)
      end

      it "is nil when the cluster API cannot be reached" do
        listener.update(control_client_cert: "cert", control_client_cert_key: "key")
        cluster = instance_double(PostgresWalListenerCluster)
        allow(listener.resource).to receive(:wal_listener_cluster).and_return(cluster)
        allow(cluster).to receive(:client).and_raise(Kubeclient::HttpError.new(500, "boom", nil))
        expect(listener.control_client).to be_nil
      end

      it "is nil when the CR is not present yet" do
        listener.update(control_client_cert: "cert", control_client_cert_key: "key")
        stub_cr(listener, nil)
        expect(listener.control_client).to be_nil
      end

      it "is nil when the CR has no status hash yet" do
        listener.update(control_client_cert: "cert", control_client_cert_key: "key")
        stub_cr(listener, double(to_h: nil))
        expect(listener.control_client).to be_nil
      end

      it "is nil when the control cert has not been persisted yet" do
        stub_cr(listener, {status: {controlEndpoint: "h:8444"}})
        expect(listener.control_client).to be_nil
      end
    end

    describe "#mint_control_client_certificate" do
      it "mints a clientAuth cert carrying control_client_common_name, signed by the resource client CA" do
        root, root_key = Util.create_root_certificate(common_name: "Client CA", duration: 60 * 60 * 24 * 365 * 5)
        resource.update(client_root_cert_1: root, client_root_cert_key_1: root_key, client_root_cert_2: root, client_root_cert_key_2: root_key)
        cert_pem, key_pem = listener.mint_control_client_certificate
        expect(OpenSSL::X509::Certificate.new(cert_pem).subject.to_s).to include("CN=cp-cn")
        expect(key_pem).to include("BEGIN")
      end
    end

    describe "#control_client_cert_needs_refresh?" do
      it "is true when no cert is persisted" do
        expect(listener.control_client_cert_needs_refresh?).to be true
      end

      it "is false for a cert well before expiry" do
        cert, = Util.create_root_certificate(common_name: "c", duration: 60 * 60 * 24 * 365)
        listener.update(control_client_cert: cert)
        expect(listener.control_client_cert_needs_refresh?).to be false
      end

      it "is true for a cert within 30 days of expiry" do
        cert, = Util.create_root_certificate(common_name: "c", duration: 60 * 60 * 24 * 10)
        listener.update(control_client_cert: cert)
        expect(listener.control_client_cert_needs_refresh?).to be true
      end
    end

    describe "#last_accepted_lsn" do
      it "delegates to the control client" do
        client = instance_double(WalListener::ControlClient, last_accepted_lsn: "0/9000000")
        allow(listener).to receive(:control_client).and_return(client)
        expect(listener.last_accepted_lsn).to eq("0/9000000")
      end

      it "returns nil (logged) when the control call errors" do
        client = instance_double(WalListener::ControlClient)
        allow(listener).to receive(:control_client).and_return(client)
        allow(client).to receive(:last_accepted_lsn).and_raise(WalListener::ControlClient::Error, "unreachable")
        expect(listener.last_accepted_lsn).to be_nil
      end

      it "is nil when there is no control client" do
        allow(listener).to receive(:control_client).and_return(nil)
        expect(listener.last_accepted_lsn).to be_nil
      end
    end

    describe "#connect" do
      it "delegates to the control client" do
        client = instance_double(WalListener::ControlClient)
        allow(listener).to receive(:control_client).and_return(client)
        expect(client).to receive(:connect).with(host: "10.0.0.1", port: nil).and_return({"lastAcceptedLsn" => "0/5"})
        expect(listener.connect(host: "10.0.0.1")).to eq({"lastAcceptedLsn" => "0/5"})
      end

      it "returns nil (logged) when the control call errors, so the server nexus stays K8s-agnostic" do
        client = instance_double(WalListener::ControlClient)
        allow(listener).to receive(:control_client).and_return(client)
        allow(client).to receive(:connect).and_raise(WalListener::ControlClient::Error, "unreachable")
        expect(listener.connect(host: "10.0.0.1")).to be_nil
      end

      it "returns nil (logged) when the cluster lookup hits a cloud error" do
        errors = [Aws::Errors::ServiceError.new(nil, "throttled"), Seahorse::Client::NetworkingError.new(Errno::ECONNREFUSED.new), Google::Apis::Error.new("denied")]
        expect(Clog).to receive(:emit).with("wal-listener connect failed; relying on CR-roll re-target", hash_including(ubid: listener.ubid, host: "10.0.0.1")).exactly(errors.size).times.and_call_original
        errors.each do |error|
          allow(listener).to receive(:control_client).and_raise(error)
          expect(listener.connect(host: "10.0.0.1")).to be_nil
        end
      end

      it "returns nil (logged) when there is no control endpoint" do
        allow(listener).to receive(:control_client).and_return(nil)
        expect(listener.connect(host: "10.0.0.1")).to be_nil
      end
    end

    describe "#recovery_decision" do
      it "listener_dr_tail: flushes the tail and returns the delivered floor when the live frontier leads" do
        allow(listener).to receive_messages(last_accepted_lsn: "0/6000000", last_known_accepted_lsn: "0/4000000")
        expect(listener).to receive(:upload_recovery_tail).with(from_lsn: "0/5000000").and_return("0/6000000")
        expect(listener.recovery_decision(standby_lsn: "0/5000000")).to eq([:listener_dr_tail, "0/6000000"])
      end

      it "promotes from an upload that went past the acked LSN (the live frontier moved on)" do
        allow(listener).to receive_messages(last_accepted_lsn: "0/6000000", last_known_accepted_lsn: "0/4000000")
        expect(listener).to receive(:upload_recovery_tail).with(from_lsn: "0/5000000").and_return("0/6100000")
        expect(listener.recovery_decision(standby_lsn: "0/5000000")).to eq([:listener_dr_tail, "0/6100000"])
      end

      # The listener reports how far it got when a PUT fails or its disk has a gap.
      # Promoting there loses the acked commits above it.
      it "waits when the upload stopped short of the acked LSN" do
        allow(listener).to receive_messages(last_accepted_lsn: "0/6000000", last_known_accepted_lsn: "0/4000000")
        expect(listener).to receive(:upload_recovery_tail).with(from_lsn: "0/5000000").and_return("0/5F00000")
        expect(Clog).to receive(:emit).with("wal-listener recovery_decision: dr-tail stopped short of the acked frontier; blocked", hash_including(frontier: "0/6000000", recovery_target_lsn: "0/5F00000")).and_call_original
        expect(listener.recovery_decision(standby_lsn: "0/5000000")).to eq([:blocked, nil])
      end

      it "returns the existing durable floor without uploading when it already covers the accepted LSN" do
        listener.update(last_known_uploaded_lsn: "0/7000000")
        allow(listener).to receive_messages(last_accepted_lsn: "0/6000000", last_known_accepted_lsn: "0/6000000")
        expect(listener).not_to receive(:upload_recovery_tail)
        expect(listener.recovery_decision(standby_lsn: "0/5000000")).to eq([:listener_dr_tail, "0/7000000"])
      end

      it "waits when the flush reports no delivered LSN instead of assuming the live frontier is durable" do
        allow(listener).to receive_messages(last_accepted_lsn: "0/6000000", last_known_accepted_lsn: nil)
        expect(listener).to receive(:upload_recovery_tail).and_return("")
        expect(listener.recovery_decision(standby_lsn: "0/5000000")).to eq([:blocked, nil])
      end

      it "waits when the flush delivered nothing (pushedThroughLsn 0/0) instead of gating replay at nothing" do
        allow(listener).to receive_messages(last_accepted_lsn: "0/6000000", last_known_accepted_lsn: "0/4000000")
        expect(listener).to receive(:upload_recovery_tail).and_return("0/0")
        expect(listener.recovery_decision(standby_lsn: "0/5000000")).to eq([:blocked, nil])
      end

      it "waits when the delivered floor does not advance past the candidate" do
        allow(listener).to receive_messages(last_accepted_lsn: "0/6000000", last_known_accepted_lsn: "0/4000000")
        expect(listener).to receive(:upload_recovery_tail).and_return("0/5000000")
        expect(listener.recovery_decision(standby_lsn: "0/5000000")).to eq([:blocked, nil])
      end

      it "waits (retry) when the flush returns nil (transient control-channel failure)" do
        allow(listener).to receive_messages(last_accepted_lsn: "0/6000000", last_known_accepted_lsn: nil)
        expect(listener).to receive(:upload_recovery_tail).and_return(nil)
        expect(listener.recovery_decision(standby_lsn: "0/5000000")).to eq([:blocked, nil])
      end

      it "default when a live frontier is at/behind the standby" do
        allow(listener).to receive_messages(last_accepted_lsn: "0/4000000", last_known_accepted_lsn: nil)
        expect(listener).not_to receive(:upload_recovery_tail)
        expect(listener.recovery_decision(standby_lsn: "0/5000000")).to eq([:default, nil])
      end

      it "treats a 0/0 (reset) frontier as down: waits even when the cache is at/behind the standby" do
        allow(listener).to receive_messages(last_accepted_lsn: "0/0", last_known_accepted_lsn: "0/4800000")
        expect(listener).not_to receive(:upload_recovery_tail)
        expect(listener.recovery_decision(standby_lsn: "0/5000000")).to eq([:blocked, nil])
      end

      it "treats a zero frontier written as 0/00000000 the same as 0/0" do
        allow(listener).to receive_messages(last_accepted_lsn: "0/00000000", last_known_accepted_lsn: "0/4800000")
        expect(listener).not_to receive(:upload_recovery_tail)
        expect(listener.recovery_decision(standby_lsn: "0/5000000")).to eq([:blocked, nil])
      end

      it "treats a REGRESSED frontier (behind the cache) as down: waits when the cache leads the standby" do
        allow(listener).to receive_messages(last_accepted_lsn: "0/3000000", last_known_accepted_lsn: "0/6000000")
        expect(listener).not_to receive(:upload_recovery_tail)
        expect(listener.recovery_decision(standby_lsn: "0/5000000")).to eq([:blocked, nil])
      end

      it "waits when the listener is down and has no cached frontier" do
        allow(listener).to receive_messages(last_accepted_lsn: nil, last_known_accepted_lsn: nil)
        expect(listener.recovery_decision(standby_lsn: "0/5000000")).to eq([:blocked, nil])
      end

      it "waits when the listener is down and the cached frontier leads the standby" do
        allow(listener).to receive_messages(last_accepted_lsn: nil, last_known_accepted_lsn: "0/6000000")
        expect(listener.recovery_decision(standby_lsn: "0/5000000")).to eq([:blocked, nil])
      end
    end

    describe "#upload_recovery_tail" do
      let(:client) { instance_double(WalListener::ControlClient) }

      before { allow(listener).to receive(:control_client).and_return(client) }

      it "uploads from the durable floor and persists the new one" do
        allow(listener).to receive(:last_accepted_lsn).and_return("0/6000000")
        expect(client).to receive(:upload).with(from_lsn: nil, to_lsn: "0/6000000").and_return({"pushedThroughLsn" => "0/5F00000"})
        expect(listener.upload_recovery_tail).to eq("0/5F00000")
        expect(listener.reload.last_known_uploaded_lsn).to eq("0/5F00000")
      end

      it "anchors on an existing durable floor" do
        listener.update(last_known_uploaded_lsn: "0/4000000")
        allow(listener).to receive(:last_accepted_lsn).and_return("0/6000000")
        expect(client).to receive(:upload).with(from_lsn: "0/4000000", to_lsn: "0/6000000").and_return({"pushedThroughLsn" => "0/5F00000"})
        expect(listener.upload_recovery_tail).to eq("0/5F00000")
        expect(listener.reload.last_known_uploaded_lsn).to eq("0/5F00000")
      end

      it "accepts an explicit anchor so a candidate only gets the range it lacks" do
        listener.update(last_known_uploaded_lsn: "0/4000000")
        allow(listener).to receive(:last_accepted_lsn).and_return("0/6000000")
        expect(client).to receive(:upload).with(from_lsn: "0/5000000", to_lsn: "0/6000000").and_return({"pushedThroughLsn" => "0/5F00000"})
        expect(listener.upload_recovery_tail(from_lsn: "0/5000000")).to eq("0/5F00000")
      end

      it "leaves the floor alone when the upload delivered an empty LSN" do
        listener.update(last_known_uploaded_lsn: "0/4000000")
        allow(listener).to receive(:last_accepted_lsn).and_return("0/6000000")
        expect(client).to receive(:upload).and_return({"pushedThroughLsn" => ""})
        expect(listener.upload_recovery_tail).to eq("")
        expect(listener.reload.last_known_uploaded_lsn).to eq("0/4000000")
      end

      it "leaves the floor alone when the response omits the LSN" do
        listener.update(last_known_uploaded_lsn: "0/4000000")
        allow(listener).to receive(:last_accepted_lsn).and_return("0/6000000")
        expect(client).to receive(:upload).and_return({})
        expect(listener.upload_recovery_tail).to be_nil
        expect(listener.reload.last_known_uploaded_lsn).to eq("0/4000000")
      end

      it "returns nil without uploading when the listener has no accepted LSN" do
        listener.update(last_known_uploaded_lsn: "0/4000000")
        allow(listener).to receive(:last_accepted_lsn).and_return(nil)
        expect(client).not_to receive(:upload)
        expect(listener.upload_recovery_tail).to be_nil
        expect(listener.reload.last_known_uploaded_lsn).to eq("0/4000000")
      end

      it "returns nil when the accepted LSN is 0/0 (listener reset)" do
        allow(listener).to receive(:last_accepted_lsn).and_return("0/0")
        expect(client).not_to receive(:upload)
        expect(listener.upload_recovery_tail).to be_nil
      end

      it "returns nil (logged) when the control call errors, leaving the floor intact" do
        listener.update(last_known_uploaded_lsn: "0/4000000")
        allow(listener).to receive(:last_accepted_lsn).and_return("0/6000000")
        allow(client).to receive(:upload).and_raise(WalListener::ControlClient::Error, "unreachable")
        expect(listener.upload_recovery_tail).to be_nil
        expect(listener.reload.last_known_uploaded_lsn).to eq("0/4000000")
      end

      it "returns nil (logged) when there is no control endpoint" do
        allow(listener).to receive_messages(last_accepted_lsn: "0/6000000", control_client: nil)
        expect(listener.upload_recovery_tail).to be_nil
      end
    end

    describe "#lsn_gt? / #lsn_to_i" do
      it "compares pg_lsn X/Y hex values numerically (no DB round-trip)" do
        expect(listener.lsn_gt?("0/6000000", "0/5000000")).to be true
        expect(listener.lsn_gt?("0/5000000", "0/6000000")).to be false
        expect(listener.lsn_gt?("1/0", "0/FFFFFFFF")).to be true
        expect(listener.lsn_to_i("1/2")).to eq((1 << 32) + 2)
      end

      # psql renders a NULL pg_lsn as an empty string, which used to reach
      # Integer() and raise "base specified for non string value" from the middle
      # of a failover decision.
      it "names a malformed LSN instead of raising from Integer()" do
        expect { listener.lsn_to_i("") }.to raise_error(ArgumentError, 'malformed LSN ""')
        expect { listener.lsn_to_i(nil) }.to raise_error(ArgumentError, "malformed LSN nil")
      end
    end
  end
end
