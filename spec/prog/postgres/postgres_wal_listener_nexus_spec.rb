# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Prog::Postgres::PostgresWalListenerNexus do
  subject(:nx) { described_class.new(listener.strand) }

  let(:project) { Project.create(name: "test-project") }
  let(:location_id) { Location::HETZNER_FSN1_ID }
  let(:service_project) { Project.create(name: "postgres-service-project") }
  let(:postgres_resource) { create_postgres_resource(project:, location_id:) }

  let(:listener) {
    described_class.assemble(postgres_resource_id: postgres_resource.id).subject
  }

  before do
    allow(Config).to receive(:postgres_service_project_id).and_return(service_project.id)
  end

  describe ".assemble" do
    it "creates a listener named <ubid>-listener with a start strand" do
      st = described_class.assemble(postgres_resource_id: postgres_resource.id)
      r = st.subject
      expect(r).to be_a(PostgresWalListener)
      expect(r.name).to eq("#{postgres_resource.ubid}-listener")
      # The slot is the listener's own ubid, so configure can sweep it by prefix.
      expect(r.slot_name).to eq(r.ubid)
      expect(r.slot_name).to start_with("w1")
      expect(st.label).to eq("start")
    end

    it "fails when the resource does not exist" do
      expect { described_class.assemble(postgres_resource_id: nil) }.to raise_error(RuntimeError, "No existing PostgresResource")
    end

    it "fails with a clear message when a listener already exists" do
      described_class.assemble(postgres_resource_id: postgres_resource.id)
      expect { described_class.assemble(postgres_resource_id: postgres_resource.id) }
        .to raise_error(RuntimeError, "wal listener already exists for this PostgresResource")
    end
  end

  describe "#before_run" do
    it "hops to destroy when destroy is set" do
      listener.incr_destroy
      expect { nx.before_run }.to hop("destroy")
    end

    it "does nothing when destroy not set" do
      expect { nx.before_run }.not_to hop
    end

    it "does not re-hop when already in destroy" do
      listener.incr_destroy
      listener.strand.update(label: "destroy")
      expect { nx.before_run }.not_to hop
    end
  end

  describe "#start" do
    it "registers deadline, sets initial_provisioning, hops to open_firewall" do
      expect(nx).to receive(:register_deadline)
      expect { nx.start }.to hop("open_firewall")
      expect(listener.reload.initial_provisioning_set?).to be true
    end
  end

  describe "#open_firewall" do
    it "skips when no egress CIDR is configured and hops to issue_credentials" do
      allow(nx.resource).to receive(:wal_listener_cluster).and_return(nil)
      expect { nx.open_firewall }.to hop("issue_credentials")
    end

    it "opens the primary (5432) port on the internal firewall" do
      fw = instance_double(Firewall, firewall_rules_dataset: instance_double(Sequel::Dataset))
      allow(fw.firewall_rules_dataset).to receive(:where).and_return(instance_double(Sequel::Dataset, count: 0))
      allow(nx.resource).to receive_messages(wal_listener_cluster: instance_double(PostgresWalListenerCluster, egress_cidr: "10.9.0.0/16"), internal_firewall: fw)
      expect(fw).to receive(:insert_firewall_rule).with("10.9.0.0/16", Sequel.pg_range(5432..5432), description: anything)
      expect { nx.open_firewall }.to hop("issue_credentials")
    end

    it "is idempotent: skips rules that already exist" do
      fw = instance_double(Firewall, firewall_rules_dataset: instance_double(Sequel::Dataset))
      allow(fw.firewall_rules_dataset).to receive(:where).and_return(instance_double(Sequel::Dataset, count: 1))
      allow(nx.resource).to receive_messages(wal_listener_cluster: instance_double(PostgresWalListenerCluster, egress_cidr: "10.9.0.0/16"), internal_firewall: fw)
      expect(fw).not_to receive(:insert_firewall_rule)
      expect { nx.open_firewall }.to hop("issue_credentials")
    end

    it "skips opening the firewall when the internal firewall is absent" do
      allow(nx.resource).to receive_messages(wal_listener_cluster: instance_double(PostgresWalListenerCluster, egress_cidr: "10.9.0.0/16"), internal_firewall: nil)
      expect { nx.open_firewall }.to hop("issue_credentials")
    end
  end

  describe "#issue_credentials" do
    before do
      root, root_key = Util.create_root_certificate(common_name: "Client CA", duration: 60 * 60 * 24 * 365 * 5)
      postgres_resource.update(client_root_cert_1: root, client_root_cert_key_1: root_key, client_root_cert_2: root, client_root_cert_key_2: root_key)
    end

    it "records the CN, mints+persists the control client cert, and hops to create_slot" do
      expect { nx.issue_credentials }.to hop("create_slot")
      listener.reload
      expect(listener.control_client_common_name).to eq("#{postgres_resource.ubid}-control")
      expect(listener.control_client_cert).to include("BEGIN CERTIFICATE")
      expect(listener.control_client_cert_key).to include("BEGIN")
    end
  end

  describe "#create_slot" do
    # update_primary re-enters create_slot during a failover, and the old
    # representative is cleared before the promoted server takes the flag.
    it "naps while the resource has no representative server" do
      allow(nx.resource).to receive(:representative_server).and_return(nil)
      expect { nx.create_slot }.to nap(5)
    end

    it "creates the reserved slot on the primary when absent and hops to write_secret" do
      srv = create_postgres_server(resource: postgres_resource)
      allow(nx.resource).to receive(:representative_server).and_return(srv)
      # restart_lsn probe returns empty (slot absent) -> drop (no-op) + create.
      expect(srv).to receive(:_run_query).exactly(3).times.and_return("", "", "")
      expect { nx.create_slot }.to hop("write_secret")
    end

    it "drops and recreates the slot when it exists with a NULL restart_lsn and hops to write_secret" do
      srv = create_postgres_server(resource: postgres_resource)
      allow(nx.resource).to receive(:representative_server).and_return(srv)
      # restart_lsn probe returns an empty value (slot present but unreserved) -> drop
      # + reserved create.
      expect(srv).to receive(:_run_query).exactly(3).times.and_return("\n", "", "")
      # Recreating the slot resets where the listener resumes from, so it should not
      # happen silently.
      expect(Clog).to receive(:emit).with("wal-listener slot has a NULL restart_lsn; recreating it reserved", hash_including(slot: listener.slot_name)).and_call_original
      expect { nx.create_slot }.to hop("write_secret")
    end

    it "leaves a healthy reserved slot alone and hops to write_secret" do
      srv = create_postgres_server(resource: postgres_resource)
      allow(nx.resource).to receive(:representative_server).and_return(srv)
      # restart_lsn probe (healthy, returns a value) -> early return, no drop/create.
      expect(srv).to receive(:_run_query).once.and_return("0/E000060")
      expect { nx.create_slot }.to hop("write_secret")
    end

    it "reconfigures every server so their pg_hba admits the listener" do
      srv = create_postgres_server(resource: postgres_resource)
      standby = create_postgres_server(resource: postgres_resource, is_representative: false)
      allow(nx.resource).to receive(:representative_server).and_return(srv)
      allow(srv).to receive(:_run_query).and_return("0/E000060")
      expect { nx.create_slot }.to hop("write_secret")
      expect(Semaphore.where(strand_id: [srv.id, standby.id], name: "configure").count).to eq(2)
    end
  end

  describe "provisioning advance labels" do
    let(:eks) { instance_double(WalListener::ClusterClient) }

    before do
      # A configured region has a wal_listener_cluster row; cluster_client itself is
      # stubbed below, so operator_configured? just needs a non-nil cluster.
      allow(nx.resource).to receive(:wal_listener_cluster).and_return(instance_double(PostgresWalListenerCluster))
      # The fake resource has no client CA private key, so minting the listener's
      # replication client cert would fail; the cert contents are not under test here.
      allow(nx).to receive_messages(cluster_client: eks, create_client_certificate: ["cc", "ck"])
    end

    it "write_secret applies the Secret with streaming + control mTLS material and hops to write_cr" do
      expect(eks).to receive(:apply_secret) do |name:, string_data:|
        expect(name).to eq("wal-listener-#{postgres_resource.ubid}-secrets")
        expect(string_data).to include("client.crt", "client.key", "server-ca.crt")
        # Option B control mTLS: listener control-server identity (the resource's
        # server-CA-signed server cert/key) + the client CA to verify the control plane.
        expect(string_data["control-server.crt"]).to eq("server_cert")
        expect(string_data["control-server.key"]).to eq("server_cert_key")
        expect(string_data["client-ca.crt"]).to eq("client_root_cert_1\nclient_root_cert_2")
      end
      expect { nx.write_secret }.to hop("write_cr")
    end

    it "write_secret never ships object-store credentials, even when the timeline holds static keys" do
      # Object-store access is ambient (Pod Identity / IRSA / node role). Shipping a key
      # here would silently take precedence over that ambient identity, so assert the
      # absence rather than trusting the caller not to add one back.
      tl = instance_double(PostgresTimeline, access_key: "AKIAEXAMPLE", secret_key: "s3cr3t")
      rep = instance_double(PostgresServer, timeline: tl)
      allow(nx.resource).to receive(:representative_server).and_return(rep)
      expect(eks).to receive(:apply_secret) do |name:, string_data:|
        expect(string_data.keys).not_to include("aws-access-key-id", "aws-secret-access-key", "aws-session-token")
        expect(string_data.keys).to contain_exactly("client.crt", "client.key", "server-ca.crt", "control-server.crt", "control-server.key", "client-ca.crt")
      end
      expect { nx.write_secret }.to hop("write_cr")
    end

    it "write_cr clears reconcile_cr, applies the CR, and hops to wait_pod_running" do
      allow(nx).to receive(:cr_spec).and_return({})
      expect(nx).to receive(:decr_reconcile_cr)
      expect(eks).to receive(:apply_wal_listener).with(name: listener.name, spec: {})
      expect { nx.write_cr }.to hop("wait_pod_running")
    end

    it "wait_pod_running hops to wait_connected when phase is Running" do
      wr = Kubeclient::Resource.new(status: {phase: "Running"})
      expect(eks).to receive(:get_wal_listener).and_return(wr)
      expect { nx.wait_pod_running }.to hop("wait_connected")
    end

    it "wait_pod_running hops to wait_connected when a ready pod waits to upgrade" do
      wr = Kubeclient::Resource.new(status: {phase: "PendingUpgrade"})
      expect(eks).to receive(:get_wal_listener).and_return(wr)
      expect { nx.wait_pod_running }.to hop("wait_connected")
    end

    it "wait_pod_running naps while the pod is reconciling" do
      wr = Kubeclient::Resource.new(status: {phase: "Reconciling"})
      expect(eks).to receive(:get_wal_listener).and_return(wr)
      expect { nx.wait_pod_running }.to nap(10)
    end

    it "wait_pod_running naps while the wal listener is not found" do
      expect(eks).to receive(:get_wal_listener).and_return(nil)
      expect { nx.wait_pod_running }.to nap(10)
    end

    it "naps with a log when the operator is not configured" do
      allow(nx.resource).to receive(:wal_listener_cluster).and_return(nil)
      expect { nx.write_secret }.to nap(60)
    end
  end

  describe "#wait_connected (admission gate)" do
    let(:rep) { create_postgres_server(resource: postgres_resource) }
    let(:eks) { instance_double(WalListener::ClusterClient) }

    before do
      allow(nx).to receive(:postgres_wal_listener).and_return(listener)
      allow(nx.resource).to receive_messages(representative_server: rep)
    end

    it "re-targets via the control API + re-applies the CR (self-heal stale-primary pod) and naps while not streaming" do
      allow(rep).to receive_messages(_run_query: "startup\n", vm: instance_double(Vm, ip4_string: "1.2.3.4"))
      allow(nx).to receive(:cr_spec).and_return({})
      expect(listener).to receive(:connect).with(host: "1.2.3.4")
      expect(nx).to receive(:cluster_client).and_return(eks)
      expect(eks).to receive(:apply_wal_listener).with(name: listener.name, spec: {})
      expect { nx.wait_connected }.to nap(10)
    end

    it "drops a connected listener that is not streaming from the quorum" do
      standby = create_postgres_server(resource: postgres_resource, is_representative: false)
      listener.update(connection_status: "connected")
      allow(rep).to receive_messages(_run_query: "startup\n", vm: instance_double(Vm, ip4_string: "1.2.3.4"))
      allow(nx).to receive(:cr_spec).and_return({})
      expect(listener).to receive(:connect).with(host: "1.2.3.4")
      expect(nx).to receive(:cluster_client).and_return(eks)
      expect(eks).to receive(:apply_wal_listener).with(name: listener.name, spec: {})
      expect { nx.wait_connected }.to nap(10)
      expect(listener.reload.connection_status).to eq("provisioning")
      expect(Semaphore.where(strand_id: [rep.id, standby.id], name: "configure").count).to eq(2)
    end

    it "admits, configures every server, hops to wait_synchronized when streaming" do
      standby = create_postgres_server(resource: postgres_resource, is_representative: false)
      allow(rep).to receive(:_run_query).and_return("streaming")
      expect { nx.wait_connected }.to hop("wait_synchronized")
      expect(listener.reload.connection_status).to eq("connected")
      expect(Semaphore.where(strand_id: [rep.id, standby.id], name: "configure").count).to eq(2)
    end
  end

  describe "#wait_synchronized (confirmation gate)" do
    let(:rep) { create_postgres_server(resource: postgres_resource) }

    before { allow(nx.resource).to receive(:representative_server).and_return(rep) }

    it "hops to wait when sync_state is quorum" do
      allow(rep).to receive(:_run_query).and_return("quorum\n")
      expect { nx.wait_synchronized }.to hop("wait")
    end

    it "naps while still async" do
      allow(rep).to receive(:_run_query).and_return("async\n")
      expect { nx.wait_synchronized }.to nap(10)
    end
  end

  describe "#wait" do
    # Stubbed on the subject rather than in a before hook so nx stays lazy: the
    # Prog snapshots the strand's semaphores in its constructor, so building it
    # before an example's incr_* would hide that semaphore from decr/when_set?.
    subject(:nx) {
      described_class.new(listener.strand).tap do
        allow(it).to receive_messages(cr_spec: {}, cluster_client: instance_double(WalListener::ClusterClient, apply_wal_listener: nil))
      end
    }

    before do
      # A provisioned listener always has a persisted control client cert by the time it
      # reaches wait; give it a fresh (non-expiring) one so the cert-rotation check is a no-op.
      cert, = Util.create_root_certificate(common_name: "control", duration: 60 * 60 * 24 * 365)
      listener.update(control_client_cert: cert)
    end

    it "clears initial_provisioning and naps by default" do
      listener.incr_initial_provisioning
      expect { nx.wait }.to nap(30)
      expect(listener.reload.initial_provisioning_set?).to be false
    end

    it "hops to write_cr on reconcile_cr" do
      listener.incr_reconcile_cr
      expect { nx.wait }.to hop("write_cr")
    end

    it "hops to update_primary on update_primary" do
      listener.incr_update_primary
      expect(nx).to receive(:register_deadline)
      expect { nx.wait }.to hop("update_primary")
    end

    it "hops to issue_credentials on refresh_credentials" do
      listener.incr_refresh_credentials
      expect { nx.wait }.to hop("issue_credentials")
    end

    it "hops to issue_credentials to rotate a missing/expired control client cert" do
      listener.update(control_client_cert: nil)
      expect { nx.wait }.to hop("issue_credentials")
    end

    it "force-flushes the durable frontier and polls fast on flush_frontier" do
      listener.incr_flush_frontier
      expect(nx.postgres_wal_listener).to receive(:upload_recovery_tail)
      expect { nx.wait }.to nap(2)
      expect(listener.reload.flush_frontier_set?).to be false
    end

    it "does not re-apply the CR on a steady-state tick" do
      eks = instance_double(WalListener::ClusterClient)
      allow(nx).to receive_messages(cr_spec: {}, cluster_client: eks)
      expect(eks).not_to receive(:apply_wal_listener)
      expect { nx.wait }.to nap(30)
    end

    it "caches the listener and standby flush LSNs from the primary's pg_stat_replication" do
      rep = create_postgres_server(resource: postgres_resource)
      allow(nx.resource).to receive(:representative_server).and_return(rep)
      allow(rep).to receive(:_run_query).and_return("#{listener.application_name},0/6000000\nsome_standby,0/5000000\n")
      expect { nx.wait }.to nap(30)
      listener.reload
      expect(listener.last_known_accepted_lsn).to eq("0/6000000")
      expect(listener.last_known_standby_lsn).to eq("0/5000000")
      expect(listener.last_known_lsn_at).not_to be_nil
    end

    it "skips LSN caching when there is no representative server" do
      allow(nx.resource).to receive(:representative_server).and_return(nil)
      expect { nx.wait }.to nap(30)
      expect(listener.reload.last_known_lsn_at).to be_nil
    end

    it "skips LSN caching when pg_stat_replication has no rows yet" do
      rep = create_postgres_server(resource: postgres_resource)
      allow(nx.resource).to receive(:representative_server).and_return(rep)
      allow(rep).to receive(:_run_query).and_return("")
      expect { nx.wait }.to nap(30)
      expect(listener.reload.last_known_lsn_at).to be_nil
    end

    it "ignores blank flush_lsn fields and keeps the first standby row" do
      rep = create_postgres_server(resource: postgres_resource)
      allow(nx.resource).to receive(:representative_server).and_return(rep)
      # listener row, then a blank-lsn row (skipped), then two standby rows (first wins)
      allow(rep).to receive(:_run_query).and_return("#{listener.application_name},0/6000000\nghost,\nstandby_a,0/5000000\nstandby_b,0/4000000\n")
      expect { nx.wait }.to nap(30)
      listener.reload
      expect(listener.last_known_accepted_lsn).to eq("0/6000000")
      expect(listener.last_known_standby_lsn).to eq("0/5000000")
    end

    it "preserves the prior listener lsn when the listener row is absent (does not clobber with nil)" do
      listener.update(last_known_accepted_lsn: "0/6000000", last_known_standby_lsn: "0/6000000", last_known_lsn_at: Time.now - 10)
      rep = create_postgres_server(resource: postgres_resource)
      allow(nx.resource).to receive(:representative_server).and_return(rep)
      # only standby rows -- the listener has disconnected; we must NOT overwrite
      # the cached listener frontier with nil (that would skip a listener that was ahead)
      allow(rep).to receive(:_run_query).and_return("standby_a,0/5000000\nstandby_b,0/4000000\n")
      expect { nx.wait }.to nap(30)
      listener.reload
      expect(listener.last_known_accepted_lsn).to eq("0/6000000")
      expect(listener.last_known_standby_lsn).to eq("0/6000000")
    end

    it "does not write the cache when only blank-lsn rows are present" do
      rep = create_postgres_server(resource: postgres_resource)
      allow(nx.resource).to receive(:representative_server).and_return(rep)
      allow(rep).to receive(:_run_query).and_return("ghost,\n")
      expect { nx.wait }.to nap(30)
      expect(listener.reload.last_known_lsn_at).to be_nil
    end

    it "logs and skips when the LSN cache query raises" do
      rep = create_postgres_server(resource: postgres_resource)
      allow(nx.resource).to receive(:representative_server).and_return(rep)
      allow(rep).to receive(:_run_query).and_raise(Net::SSH::Disconnect.new("ssh down"))
      expect(Clog).to receive(:emit).with("wal-listener lsn cache update failed", hash_including(error: "ssh down")).and_call_original
      expect { nx.wait }.to nap(30)
      expect(listener.reload.last_known_lsn_at).to be_nil
    end
  end

  describe "#update_primary" do
    let(:rep) { create_postgres_server(resource: postgres_resource) }

    before do
      # before nx loads the row, so it sees these
      listener.update(connection_status: "connected")
      listener.incr_update_primary
      allow(nx.resource).to receive(:representative_server).and_return(rep)
    end

    it "resets to provisioning when not streaming from the new primary and hops to create_slot" do
      allow(rep).to receive(:_run_query).and_return("startup\n")
      expect { nx.update_primary }.to hop("create_slot")
      expect(listener.reload.connection_status).to eq("provisioning")
      expect(listener.update_primary_set?).to be false
    end

    it "resets to provisioning when there is no representative yet" do
      allow(nx.resource).to receive(:representative_server).and_return(nil)
      expect { nx.update_primary }.to hop("create_slot")
      expect(listener.reload.connection_status).to eq("provisioning")
    end

    it "stays connected when already streaming from the new primary and hops to create_slot" do
      allow(rep).to receive(:_run_query).and_return("streaming")
      expect { nx.update_primary }.to hop("create_slot")
      expect(listener.reload.connection_status).to eq("connected")
      expect(listener.reload.update_primary_set?).to be false
    end
  end

  describe "#destroy" do
    it "deletes the EKS CR and Secret, then waits for the pod" do
      eks = instance_double(WalListener::ClusterClient)
      allow(nx).to receive_messages(operator_configured?: true, cluster_client: eks)
      expect(eks).to receive(:delete_wal_listener).with(listener.name)
      expect(eks).to receive(:delete_secret).with("wal-listener-#{postgres_resource.ubid}-secrets")
      listener.incr_destroy
      expect { nx.destroy }.to hop("wait_pod_deleted")
    end

    it "waits for the pod without touching the cluster when the operator is not configured" do
      allow(nx).to receive(:operator_configured?).and_return(false)
      listener.incr_destroy
      expect { nx.destroy }.to hop("wait_pod_deleted")
    end

    it "revokes the listener's bucket access when the resource stays, e.g. dropped to non-HA" do
      timeline = instance_double(PostgresTimeline, blob_storage: true)
      allow(nx).to receive_messages(operator_configured?: false, resource: postgres_resource)
      allow(postgres_resource).to receive(:timeline).and_return(timeline)
      expect(timeline).to receive(:revoke_listener_s3_bucket_access)
      expect { nx.destroy }.to hop("wait_pod_deleted")
    end

    it "skips the revoke while the whole resource is being destroyed" do
      timeline = instance_double(PostgresTimeline, blob_storage: true)
      allow(nx).to receive_messages(operator_configured?: false, resource: postgres_resource)
      allow(postgres_resource).to receive(:timeline).and_return(timeline)
      postgres_resource.incr_destroying
      expect(timeline).not_to receive(:revoke_listener_s3_bucket_access)
      expect { nx.destroy }.to hop("wait_pod_deleted")
    end

    it "skips the revoke when the timeline has no blob storage" do
      timeline = instance_double(PostgresTimeline, blob_storage: nil)
      allow(nx).to receive_messages(operator_configured?: false, resource: postgres_resource)
      allow(postgres_resource).to receive(:timeline).and_return(timeline)
      expect(timeline).not_to receive(:revoke_listener_s3_bucket_access)
      expect { nx.destroy }.to hop("wait_pod_deleted")
    end
  end

  describe "#wait_pod_deleted" do
    # The slot cannot be dropped while the listener's walsender still holds it, so
    # the CR going away is the gate on attempting the drop at all.
    it "naps while the CR is still present" do
      eks = instance_double(WalListener::ClusterClient)
      allow(nx).to receive_messages(operator_configured?: true, cluster_client: eks)
      expect(eks).to receive(:get_wal_listener).with(listener.name).and_return(Kubeclient::Resource.new(status: {phase: "Terminating"}))
      expect { nx.wait_pod_deleted }.to nap(5)
    end

    it "hops to drop_slot once the CR is gone" do
      eks = instance_double(WalListener::ClusterClient)
      allow(nx).to receive_messages(operator_configured?: true, cluster_client: eks)
      expect(eks).to receive(:get_wal_listener).with(listener.name).and_return(nil)
      expect { nx.wait_pod_deleted }.to hop("drop_slot")
    end

    it "hops to drop_slot when the operator is not configured" do
      allow(nx).to receive(:operator_configured?).and_return(false)
      expect { nx.wait_pod_deleted }.to hop("drop_slot")
    end
  end

  describe "#drop_slot" do
    it "drops the reserved slot, clears the row and reconfigures every server" do
      srv = create_postgres_server(resource: postgres_resource)
      standby = create_postgres_server(resource: postgres_resource, is_representative: false)
      allow(nx.resource).to receive(:representative_server).and_return(srv)
      # drop, then the confirm probe comes back empty: the slot is really gone.
      expect(srv).to receive(:_run_query).twice.and_return("")
      expect { nx.drop_slot }.to exit({"msg" => "postgres wal listener is deleted"})
      expect(PostgresWalListener[listener.id]).to be_nil
      expect(srv.reload.configure_set?).to be true
      expect(standby.reload.configure_set?).to be true
    end

    # An active slot makes the drop match no row and report success, so the confirm
    # probe is what actually decides whether to retry.
    it "naps while the slot is still listed" do
      srv = create_postgres_server(resource: postgres_resource)
      allow(nx.resource).to receive(:representative_server).and_return(srv)
      expect(srv).to receive(:_run_query).twice.and_return("", "1\n")
      expect { nx.drop_slot }.to nap(2)
      expect(PostgresWalListener[listener.id]).not_to be_nil
    end

    it "naps and retries when the primary is unreachable" do
      srv = create_postgres_server(resource: postgres_resource)
      allow(nx.resource).to receive(:representative_server).and_return(srv)
      expect(srv).to receive(:_run_query).and_raise(Sshable::SshError.new("psql", "", "boom", 1, nil))
      expect { nx.drop_slot }.to nap(2)
      expect(PostgresWalListener[listener.id]).not_to be_nil
    end

    it "naps and retries when the primary's SSH connection fails" do
      srv = create_postgres_server(resource: postgres_resource)
      allow(nx.resource).to receive(:representative_server).and_return(srv)
      expect(srv).to receive(:_run_query).and_raise(Sshable::SSH_CONNECTION_ERRORS.first)
      expect { nx.drop_slot }.to nap(2)
      expect(PostgresWalListener[listener.id]).not_to be_nil
    end

    # The primary is being torn down with the resource, so there is nothing to
    # reconfigure and no slot worth dropping.
    it "skips the drop when the whole resource is going away" do
      postgres_resource.incr_destroying
      expect { nx.drop_slot }.to exit({"msg" => "postgres wal listener is deleted"})
      expect(PostgresWalListener[listener.id]).to be_nil
    end

    it "clears the row without reconfiguring when there is no representative server" do
      allow(nx.resource).to receive(:representative_server).and_return(nil)
      expect { nx.drop_slot }.to exit({"msg" => "postgres wal listener is deleted"})
      expect(PostgresWalListener[listener.id]).to be_nil
    end
  end

  describe "#cr_spec" do
    # cr_spec is only rendered once the operator is configured.
    let(:cluster) { PostgresWalListenerCluster.create(cluster_name: "cell-cluster") { it.id = location_id } }

    before { cluster }

    it "renders the WalListener spec with public IPs and identifiers" do
      primary_vm = instance_double(Vm, ip4_string: "1.1.1.1")
      primary = instance_double(PostgresServer, vm: primary_vm, timeline: nil)
      allow(nx).to receive_messages(postgres_wal_listener: listener, resource: postgres_resource)
      allow(postgres_resource).to receive(:representative_server).and_return(primary)
      listener.update(control_client_common_name: "cp-cn")

      spec = nx.cr_spec
      expect(spec[:postgresUbid]).to eq(postgres_resource.ubid)
      # tenantName/primaryTier are NOT in the CRD; the operator would prune them
      expect(spec).not_to have_key(:tenantName)
      expect(spec).not_to have_key(:primaryTier)
      # size.writerVCpu replaced the primaryTier string
      expect(spec[:size][:writerVCpu]).to be_a(Integer)
      expect(spec[:primary][:host]).to eq("1.1.1.1")
      expect(spec[:primary][:user]).to eq("ubi_wal_listener")
      expect(spec[:primary][:slotName]).to eq(listener.slot_name)
      # applicationName maps to WAL_LISTENER_APPLICATION_NAME (decoupled from slotName).
      expect(spec[:primary][:applicationName]).to eq(listener.application_name)
      expect(spec[:control][:port]).to eq(WalListener::ControlClient::DEFAULT_CONTROL_PORT)
      expect(spec[:control][:clientCN]).to eq("cp-cn")
      expect(spec[:credentialsSecretRef]).to eq("wal-listener-#{postgres_resource.ubid}-secrets")
      # The operator's --listener-service-account names the pods' ServiceAccount.
      expect(spec).not_to have_key(:serviceAccountName)
    end

    it "carries no standby target (the upload target is supplied at push-time)" do
      primary_vm = instance_double(Vm, ip4_string: "1.1.1.1")
      primary = instance_double(PostgresServer, vm: primary_vm, timeline: nil)
      allow(nx).to receive_messages(postgres_wal_listener: listener, resource: postgres_resource)
      allow(postgres_resource).to receive(:representative_server).and_return(primary)

      expect(nx.cr_spec).not_to have_key(:standby)
    end

    it "includes the objectStore dr-tail destination when the primary timeline has blob storage" do
      tl = instance_double(PostgresTimeline, blob_storage: Object.new, ubid: "tl123", location: instance_double(Location, name: "us-west-2", gcp?: false), blob_storage_endpoint: "https://s3.example.com")
      primary = instance_double(PostgresServer, vm: instance_double(Vm, ip4_string: "1.1.1.1"), timeline: tl)
      allow(nx).to receive_messages(postgres_wal_listener: listener, resource: postgres_resource)
      allow(postgres_resource).to receive(:representative_server).and_return(primary)

      # Key must be objectStore (not s3) or the CRD silently prunes it, leaving the
      # receiver with no WALG_S3_PREFIX. prefix carries NO scheme.
      os = nx.cr_spec[:objectStore]
      expect(os[:provider]).to eq("s3")
      expect(os[:prefix]).to eq("tl123")
      expect(os[:region]).to eq("us-west-2")
      expect(os[:endpoint]).to eq("https://s3.example.com")
      expect(os[:forcePathStyle]).to be(true)
      expect(nx.cr_spec).not_to have_key(:s3)
    end

    it "points a GCP timeline's dr-tail at GCS, with no endpoint" do
      tl = instance_double(PostgresTimeline, blob_storage: Object.new, ubid: "tl123", location: instance_double(Location, gcp?: true))
      primary = instance_double(PostgresServer, vm: instance_double(Vm, ip4_string: "1.1.1.1"), timeline: tl)
      allow(nx).to receive_messages(postgres_wal_listener: listener, resource: postgres_resource)
      allow(postgres_resource).to receive(:representative_server).and_return(primary)

      # Any endpoint would put the listener's GCS client in unauthenticated
      # emulator mode.
      expect(nx.cr_spec[:objectStore]).to eq({provider: "gcs", prefix: "tl123"})
    end

    it "raises for an unrecognised target_vm_size rather than guessing an envelope" do
      primary = instance_double(PostgresServer, vm: instance_double(Vm, ip4_string: "1.1.1.1"), timeline: nil)
      allow(nx).to receive_messages(postgres_wal_listener: listener, resource: postgres_resource)
      allow(postgres_resource).to receive_messages(representative_server: primary, target_vm_size: "retired-size")

      expect { nx.cr_spec }.to raise_error(KeyError, /retired-size/)
    end
  end

  describe "#listener_zone_deny_list" do
    # A real Location with real LocationAz rows: the deny list is only correct if
    # the AZ letter is resolved through this table to a PHYSICAL zone ID, so
    # stubbing the lookup would test nothing. Note the mapping is deliberately
    # NOT alphabetical (a -> usw2-az2) -- that is what AWS actually does per
    # account, and it is the whole reason logical names can't be used.
    let(:aws_location) {
      loc = Location.create(name: "us-west-2", provider: "aws", project_id: project.id, display_name: "aws-us-west-2", ui_name: "aws-us-west-2", visible: true)
      LocationAz.create(location_id: loc.id, az: "a", zone_id: "usw2-az2")
      LocationAz.create(location_id: loc.id, az: "b", zone_id: "usw2-az1")
      LocationAz.create(location_id: loc.id, az: "c", zone_id: "usw2-az3")
      LocationAz.create(location_id: loc.id, az: "z", zone_id: "")
      loc
    }

    # Standby doubles carry what the quorum-standby selection reads: only a
    # `ready` standby is in synchronous_standby_names, and created_at breaks the
    # tie while two standbys briefly coexist during a scale or a recycle.
    def aws_server(az, display_state: "running", synchronization_status: "ready", created_at: Time.now)
      instance_double(PostgresServer, ubid: "pgxxxxxxxxxxxxxxxxxxxxxxxx", display_state:, standby?: true, synchronization_status:, created_at:,
        vm: instance_double(Vm, nics: [instance_double(Nic, nic_aws_resource: instance_double(NicAwsResource, subnet_az: az))]))
    end

    def server_without_nic
      instance_double(PostgresServer, display_state: "running", standby?: true, synchronization_status: "ready", created_at: Time.now, vm: instance_double(Vm, nics: []))
    end

    def server_without_aws_resource
      instance_double(PostgresServer, display_state: "running", standby?: true, synchronization_status: "ready", created_at: Time.now, vm: instance_double(Vm, nics: [instance_double(Nic, nic_aws_resource: nil)]))
    end

    # `standbys` is what the resource reports as its non-representative servers;
    # the primary is supplied separately as representative_server and is not in
    # the list, matching how the selection filters on standby?.
    def resource_double(representative_server:, zones:, standbys: [], location: aws_location, ongoing_failover: false)
      instance_double(PostgresResource, ubid: "pgrrrrrrrrrrrrrrrrrrrrrrrr", location:, representative_server:, servers: standbys, ongoing_failover?: ongoing_failover, wal_listener_cluster: instance_double(PostgresWalListenerCluster, zones:))
    end

    it "returns [] for metal locations" do
      allow(nx).to receive(:resource).and_return(instance_double(PostgresResource, location: instance_double(Location, metal?: true)))
      expect(nx.listener_zone_deny_list).to eq([])
    end

    context "when gcp" do
      let(:gcp_location) {
        Location.create(name: "gcp-us-east1", provider: "gcp", project_id: project.id, display_name: "gcp-us-east1", ui_name: "gcp-us-east1", visible: true)
      }

      def gcp_server(az)
        instance_double(PostgresServer, ubid: "pgxxxxxxxxxxxxxxxxxxxxxxxx", display_state: "running", standby?: true, synchronization_status: "ready", created_at: Time.now,
          vm: instance_double(Vm, vm_gcp_resource: instance_double(VmGcpResource, location_az: instance_double(LocationAz, az:))))
      end

      it "denies the primary's and standby's zones by the names GKE labels nodes with" do
        allow(nx).to receive(:resource).and_return(resource_double(location: gcp_location, standbys: [gcp_server("c")], representative_server: gcp_server("b"), zones: "us-east1-b,us-east1-c,us-east1-d"))
        expect(nx.listener_zone_deny_list).to eq(["us-east1-b", "us-east1-c"])
      end

      it "ignores a server whose VM has no GCP resource yet" do
        pending_vm = instance_double(PostgresServer, display_state: "running", standby?: true, synchronization_status: "ready", created_at: Time.now, vm: instance_double(Vm, vm_gcp_resource: nil))
        allow(nx).to receive(:resource).and_return(resource_double(location: gcp_location, standbys: [pending_vm], representative_server: gcp_server("b"), zones: "us-east1-b,us-east1-c,us-east1-d"))
        expect(nx.listener_zone_deny_list).to eq(["us-east1-b"])
      end

      it "naps rather than writing an empty deny list when the GKE lookup fails" do
        res = resource_double(location: gcp_location, representative_server: nil, zones: "us-east1-b")
        allow(res).to receive(:representative_server).and_raise(Google::Apis::ServerError.new("boom"))
        allow(nx).to receive(:resource).and_return(res)
        expect { nx.listener_zone_deny_list }.to nap(5)
      end

      it "naps when minting the GKE token fails, e.g. on an expired impersonation grant" do
        res = resource_double(location: gcp_location, representative_server: nil, zones: "us-east1-b")
        allow(res).to receive(:representative_server).and_raise(Google::Auth::AuthorizationError.new("invalid_grant: reauth related error"))
        allow(nx).to receive(:resource).and_return(res)
        expect { nx.listener_zone_deny_list }.to nap(5)
      end
    end

    it "denies the primary's and standby's AZs as physical zone IDs, not logical names" do
      allow(nx).to receive(:resource).and_return(resource_double(standbys: [aws_server("b")], representative_server: aws_server("a"), zones: "usw2-az1, usw2-az2, usw2-az3"))
      expect(nx.listener_zone_deny_list).to contain_exactly("usw2-az2", "usw2-az1")
    end

    # With no cluster row the node-pool AZs are unknown, so the "would deny every
    # eligible AZ" guard cannot be evaluated and must not fire: an unknown pool is
    # not an exhausted one. Anti-affinity still applies.
    it "still denies both AZs when the location has no cluster row" do
      resource = instance_double(PostgresResource, ubid: "pgrrrrrrrrrrrrrrrrrrrrrrrr", location: aws_location,
        representative_server: aws_server("a"), servers: [aws_server("b")], ongoing_failover?: false, wal_listener_cluster: nil)
      allow(nx).to receive(:resource).and_return(resource)

      expect(nx.listener_zone_deny_list).to contain_exactly("usw2-az1", "usw2-az2")
    end

    # Only a `ready` standby is in synchronous_standby_names, so only a `ready` one
    # shares the listener's quorum. Denying the AZ of a standby that is still
    # catching up would push the listener out of an AZ on account of a server that
    # is not yet acking anything.
    it "ignores a standby that is not in the quorum yet" do
      allow(nx).to receive(:resource).and_return(resource_double(
        representative_server: aws_server("a"),
        standbys: [aws_server("b"), aws_server("c", synchronization_status: "catching_up")],
        zones: "usw2-az1,usw2-az2,usw2-az3",
      ))
      # usw2-az3 is "c"'s AZ and must survive.
      expect(nx.listener_zone_deny_list).to contain_exactly("usw2-az1", "usw2-az2")
    end

    # Scaling and recycling both make two ready standbys coexist briefly. Pinning to
    # the newcomer would re-render the CR, and so roll the pod, before the swap that
    # makes it the acker has happened.
    it "picks the incumbent when two ready standbys coexist" do
      now = Time.now
      allow(nx).to receive(:resource).and_return(resource_double(
        representative_server: aws_server("a"),
        standbys: [aws_server("c", created_at: now), aws_server("b", created_at: now - 3600)],
        zones: "usw2-az1,usw2-az2,usw2-az3",
      ))
      # "b" is older, so its AZ (usw2-az1) is denied and the newcomer's (usw2-az3) is not.
      expect(nx.listener_zone_deny_list).to contain_exactly("usw2-az1", "usw2-az2")
    end

    # A promote swaps the roles, so the same two AZs render in the opposite order.
    # The operator diffs the CR array, so an unsorted list would roll the pod for a
    # constraint that did not change.
    it "renders a stable order so swapped roles produce an identical array" do
      allow(nx).to receive(:resource).and_return(resource_double(standbys: [aws_server("b")], representative_server: aws_server("a"), zones: "usw2-az1,usw2-az2,usw2-az3"))
      before = nx.listener_zone_deny_list

      # Same pair, roles reversed.
      allow(nx).to receive(:resource).and_return(resource_double(standbys: [aws_server("a")], representative_server: aws_server("b"), zones: "usw2-az1,usw2-az2,usw2-az3"))
      expect(nx.listener_zone_deny_list).to eq(before)
    end

    it "ignores servers whose subnet AZ cannot be resolved (no nic / no aws resource)" do
      allow(nx).to receive(:resource).and_return(resource_double(standbys: [server_without_aws_resource], representative_server: server_without_nic, zones: "usw2-az1,usw2-az2"))
      expect(nx.listener_zone_deny_list).to eq([])
    end

    # A PostgresServer can outlive its VM row during recycling and failover, so the
    # AZ is unresolvable rather than wrong: deny nothing for that server instead of
    # raising out of the label.
    it "ignores a server whose VM row is already gone" do
      gone = instance_double(PostgresServer, display_state: "running", standby?: true, synchronization_status: "ready", created_at: Time.now, vm: nil)
      allow(nx).to receive(:resource).and_return(resource_double(standbys: [aws_server("b")], representative_server: gone, zones: "usw2-az1,usw2-az2"))
      expect(nx.listener_zone_deny_list).to eq(["usw2-az1"])
    end

    # Dropping the AZ loses anti-affinity for that server, but emitting the
    # logical name instead would make the operator's NotIn match no node at all,
    # silently disabling the deny list for BOTH servers.
    it "drops an AZ with a blank zone_id rather than falling back to a logical name" do
      allow(nx).to receive(:resource).and_return(resource_double(standbys: [aws_server("b")], representative_server: aws_server("z"), zones: "usw2-az1,usw2-az2"))
      expect(nx.listener_zone_deny_list).to eq(["usw2-az1"])
    end

    # Exercises the pure computation: with no standby the guard below pins placement
    # instead, so these AZ-resolution cases address computed_zone_deny_list directly.
    it "drops an AZ that has no LocationAz row at all" do
      allow(nx).to receive(:resource).and_return(resource_double(representative_server: nil, zones: "usw2-az1,usw2-az2"))
      expect(nx.computed_zone_deny_list(aws_server("d"), nil)).to eq([])
    end

    it "never denies every cluster AZ (that would make the pod unschedulable)" do
      allow(nx).to receive(:resource).and_return(resource_double(representative_server: nil, zones: "usw2-az2"))
      expect(nx.computed_zone_deny_list(aws_server("a"), nil)).to eq([])
    end

    # Denying both is only affordable when a third AZ survives. When it does not,
    # the primary's AZ is the one worth spending the deny on: sharing an AZ with
    # the standby still leaves the primary separate, whereas sharing with the
    # primary means one AZ loss takes the primary and its durable acker together.
    it "drops only the primary's AZ when denying the standby's too would leave one AZ" do
      allow(nx).to receive(:resource).and_return(resource_double(representative_server: nil, zones: "usw2-az1,usw2-az2"))
      # primary in usw2-az2 (letter a), standby in usw2-az1 (letter b).
      expect(nx.computed_zone_deny_list(aws_server("a"), aws_server("b"))).to eq(["usw2-az2"])
    end

    it "denies both AZs once a third remains schedulable" do
      allow(nx).to receive(:resource).and_return(resource_double(representative_server: nil, zones: "usw2-az1,usw2-az2,usw2-az3"))
      expect(nx.computed_zone_deny_list(aws_server("a"), aws_server("b"))).to eq(["usw2-az1", "usw2-az2"])
    end

    it "denies both when the pool is unknown, having nothing to measure against" do
      allow(nx).to receive(:resource).and_return(resource_double(representative_server: nil, zones: ""))
      expect(nx.computed_zone_deny_list(aws_server("a"), aws_server("b"))).to eq(["usw2-az1", "usw2-az2"])
    end

    # [] would tell the operator the pod may go anywhere, including the primary's
    # AZ, and write_cr would then hop on and leave that placement in place. Retry
    # instead, so the CR keeps whatever it already carries.
    it "naps rather than writing an empty deny list when zone derivation raises" do
      res = resource_double(representative_server: nil, zones: "usw2-az2")
      # A cloud-side failure is the only kind worth retrying here: a Sequel error
      # would have aborted the label's transaction, so the nap could not be written.
      allow(res).to receive(:representative_server).and_raise(Aws::Errors::ServiceError.new(nil, "boom"))
      allow(nx).to receive(:resource).and_return(res)
      expect { nx.listener_zone_deny_list }.to nap(5)
    end

    # Placement is a hard anti-affinity, so changing it reschedules the pod. The
    # listener only binds its control API AFTER connecting to its primary, so a pod
    # rolled while no primary is live never answers /v1/status -- the control plane
    # then reads a nil frontier and can promote past acked WAL. A failover replaces
    # the standby (new AZ), so a naive recompute rolls the pod at exactly that
    # moment. These pin it instead.
    describe "placement is pinned unless both servers are healthy" do
      let(:eks) { instance_double(WalListener::ClusterClient) }
      let(:applied) { {spec: {placement: {zoneDenyList: ["usw2-az1", "usw2-az3"]}}} }

      def cr(hash)
        instance_double(Kubeclient::Resource, to_h: hash)
      end

      it "re-applies the CR's existing list while a failover is in flight" do
        allow(nx).to receive_messages(resource: resource_double(standbys: [aws_server("b")], representative_server: aws_server("a"), zones: "usw2-az1,usw2-az2,usw2-az3", ongoing_failover: true), cluster_client: eks)
        allow(eks).to receive(:get_wal_listener).and_return(cr(applied))
        expect(nx.listener_zone_deny_list).to eq(["usw2-az1", "usw2-az3"])
      end

      it "re-applies the CR's existing list when a server is not running" do
        allow(nx).to receive_messages(resource: resource_double(standbys: [aws_server("b", display_state: "unavailable")], representative_server: aws_server("a"), zones: "usw2-az1,usw2-az2,usw2-az3"), cluster_client: eks)
        allow(eks).to receive(:get_wal_listener).and_return(cr(applied))
        expect(nx.listener_zone_deny_list).to eq(["usw2-az1", "usw2-az3"])
      end

      it "pins placement when the standby is missing entirely" do
        allow(nx).to receive_messages(resource: resource_double(standbys: [], representative_server: aws_server("a"), zones: "usw2-az1,usw2-az2,usw2-az3"), cluster_client: eks)
        allow(eks).to receive(:get_wal_listener).and_return(cr(applied))
        expect(nx.listener_zone_deny_list).to eq(["usw2-az1", "usw2-az3"])
      end

      it "denies the primary's AZ when the CR does not exist yet" do
        allow(nx).to receive_messages(resource: resource_double(standbys: [], representative_server: aws_server("a"), zones: "usw2-az1,usw2-az2,usw2-az3"), cluster_client: eks)
        expect(eks).to receive(:get_wal_listener).with(listener.name).once.and_return(nil)
        expect(nx.listener_zone_deny_list).to eq(["usw2-az2"])
      end

      it "treats a CR with no placement key as an empty list" do
        allow(nx).to receive_messages(resource: resource_double(standbys: [], representative_server: aws_server("a"), zones: "usw2-az1,usw2-az2,usw2-az3"), cluster_client: eks)
        allow(eks).to receive(:get_wal_listener).and_return(cr({spec: {}}))
        expect(nx.listener_zone_deny_list).to eq([])
      end

      # An unreadable CR must NOT collapse to [], which would drop anti-affinity AND
      # roll the pod -- both of the things the guard exists to prevent.
      it "falls back to the computed list when the CR cannot be read" do
        allow(nx).to receive_messages(resource: resource_double(standbys: [aws_server("b", display_state: "unavailable")], representative_server: aws_server("a"), zones: "usw2-az1,usw2-az2,usw2-az3"), cluster_client: eks)
        allow(eks).to receive(:get_wal_listener).and_raise(Kubeclient::HttpError.new(500, "unreachable", nil))
        expect(nx.listener_zone_deny_list).to contain_exactly("usw2-az1", "usw2-az2")
      end

      # A standby joining the quorum is what makes the primary re-configure, so the
      # reconcile it triggers lands while a server reports "updating". Pinning on that
      # would defeat the trigger and leave the deny list empty for good.
      it "recomputes while a server is mid-configure, since replication never stops" do
        allow(nx).to receive_messages(resource: resource_double(standbys: [aws_server("b")], representative_server: aws_server("a", display_state: "updating"), zones: "usw2-az1,usw2-az2,usw2-az3"), cluster_client: eks)
        expect(eks).not_to receive(:get_wal_listener)
        expect(nx.listener_zone_deny_list).to contain_exactly("usw2-az1", "usw2-az2")
      end

      it "pins when the standby is present but not yet in the quorum" do
        allow(nx).to receive_messages(resource: resource_double(standbys: [aws_server("b", synchronization_status: "catching_up")], representative_server: aws_server("a"), zones: "usw2-az1,usw2-az2,usw2-az3"), cluster_client: eks)
        allow(eks).to receive(:get_wal_listener).and_return(cr(applied))
        expect(nx.listener_zone_deny_list).to eq(["usw2-az1", "usw2-az3"])
      end

      it "recomputes normally once both servers are running" do
        allow(nx).to receive_messages(resource: resource_double(standbys: [aws_server("b")], representative_server: aws_server("a"), zones: "usw2-az1,usw2-az2,usw2-az3"), cluster_client: eks)
        expect(eks).not_to receive(:get_wal_listener)
        expect(nx.listener_zone_deny_list).to contain_exactly("usw2-az1", "usw2-az2")
      end
    end
  end

  # The bucket policy is granted when the timeline creates the bucket, which
  # misses a resource converted to sync_wal_listener later: its bucket predates its
  # listener. Re-granting on the provisioning path covers that, and the dr-tail
  # upload it protects is only exercised during a failover, so a missing grant
  # would otherwise surface at the worst possible moment.
  describe "#grant_timeline_s3_access" do
    it "grants the listener principal on the timeline bucket" do
      timeline = instance_double(PostgresTimeline, blob_storage: Object.new)
      allow(nx.resource).to receive(:timeline).and_return(timeline)
      expect(timeline).to receive(:grant_listener_s3_bucket_access)
      nx.grant_timeline_s3_access
    end

    it "is a no-op when the timeline has no blob storage" do
      timeline = instance_double(PostgresTimeline, blob_storage: nil)
      allow(nx.resource).to receive(:timeline).and_return(timeline)
      expect(timeline).not_to receive(:grant_listener_s3_bucket_access)
      nx.grant_timeline_s3_access
    end

    it "is a no-op when the resource has no timeline" do
      allow(nx.resource).to receive(:timeline).and_return(nil)
      expect { nx.grant_timeline_s3_access }.not_to raise_error
    end
  end

  describe "#cluster_client" do
    # Construction lives on PostgresWalListenerCluster#client; this only proves the region's
    # cluster is the one asked. Unmemoized on purpose -- presigning the token is a
    # local HMAC, so a fresh client per call is cheap and never stale.
    it "delegates to the region's wal_listener_cluster" do
      client = instance_double(WalListener::ClusterClient)
      allow(nx.resource).to receive(:wal_listener_cluster).and_return(instance_double(PostgresWalListenerCluster, client:))
      expect(nx.cluster_client).to be(client)
    end
  end

  describe "#create_client_certificate" do
    it "mints a clientAuth cert under the listener's own CN, not the standbys' identity" do
      root, root_key = Util.create_root_certificate(common_name: "Client CA", duration: 60 * 60 * 24 * 365 * 5)
      postgres_resource.update(client_root_cert_1: root, client_root_cert_key_1: root_key, client_root_cert_2: root, client_root_cert_key_2: root_key)
      cert_pem, key_pem = nx.create_client_certificate
      expect(OpenSSL::X509::Certificate.new(cert_pem).subject.to_s).to include("CN=#{postgres_resource.ubid}-listener")
      expect(OpenSSL::X509::Certificate.new(cert_pem).subject.to_s).not_to include(postgres_resource.identity)
      expect(key_pem).to include("BEGIN")
    end
  end
end
