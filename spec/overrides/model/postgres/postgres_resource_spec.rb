# frozen_string_literal: true

require_relative "../../../model/spec_helper"

RSpec.describe PostgresResource::PrependMethods do # rubocop:disable RSpec/SpecFilePathFormat
  let(:project) { Project.create(name: "postgres-resource") }
  let(:location_id) { Location::HETZNER_FSN1_ID }
  let(:resource) { create_postgres_resource(project:, location_id:) }

  describe "storage configuration" do
    let(:gp3) { PostgresResource.build_storage_configuration("gp3", 4096, 16_000, 500, cache: "bcache", vm_size: "m8gd.large") }

    it "reads the local offering out of an absent configuration" do
      expect(resource.target_storage_configuration).to be_nil
      expect(resource.storage_type).to eq(NetworkStorage::LOCAL_NVME)
      expect(resource).not_to be_network_backed
      expect(resource.network_volume_size_gib).to be_nil
      expect(resource.network_volume_iops).to be_nil
      expect(resource.network_volume_throughput_mibps).to be_nil
      expect(resource.storage_configuration_id).to be_nil
    end

    it "reads each setting back out of the object" do
      resource.update(target_storage_configuration: gp3)

      expect(resource.storage_type).to eq("gp3")
      expect(resource).to be_network_backed
      expect(resource.network_volume_size_gib).to eq(4096)
      expect(resource.network_volume_iops).to eq(16_000)
      expect(resource.network_volume_throughput_mibps).to eq(500)
      expect(resource.storage_configuration_id).to eq(gp3["id"])
    end

    it "reads a configuration of another kind as local storage" do
      resource.update(target_storage_configuration: {"volumes" => [{"id" => "data-0", "kind" => "network_volume", "volume_type" => "gp3", "size_gib" => 64}]})

      expect(resource).not_to be_network_backed
      expect(resource.storage_type).to eq(NetworkStorage::LOCAL_NVME)
      expect(resource.network_volume_size_gib).to be_nil
      expect(PostgresResource.network_backed.all).to be_empty
      expect(PostgresStorageConfiguration.where(owner_id: resource.id).count).to eq(0)
    end

    it "selects only network-backed resources" do
      network = create_postgres_resource(project:, location_id:).update(target_storage_configuration: gp3)
      resource

      expect(PostgresResource.network_backed.select_map(:id)).to eq([network.id])
    end

    it "fronts the network volume with bcache over the instance's local disk" do
      expect(gp3["logical_volumes"]).to eq([{"id" => "dat", "kind" => "bcache", "profile" => "writethrough", "cache" => "cache-dev", "backing" => "data-0"}])
      expect(PostgresStorageConfiguration.network_volume_specs(gp3)).to eq([{
        "id" => "data-0", "kind" => "network_volume", "volume_type" => "gp3", "size_gib" => 4096, "iops" => 16_000, "throughput_mibps" => 500,
      }])
    end

    describe "configuration history" do
      it "records each configuration written, once" do
        resource.update(target_storage_configuration: gp3)
        resource.update(target_vm_size: "standard-4")
        expect(PostgresStorageConfiguration.where(owner_id: resource.id).select_map(:id)).to eq([gp3["id"]])
        expect(PostgresStorageConfiguration[gp3["id"]].configuration["volumes"]).to eq(gp3["volumes"])
      end

      it "keeps earlier configurations when the resource moves to a newer one" do
        resource.update(target_vm_size: "m8gd.large", target_storage_configuration: gp3)
        resource.update(target_storage_configuration: resource.copy_storage_configuration)
        expect(PostgresStorageConfiguration.where(owner_id: resource.id).count).to eq(2)
      end

      it "leaves local resources without history" do
        resource.update(target_vm_size: "standard-4")
        expect(PostgresStorageConfiguration.where(owner_id: resource.id).count).to eq(0)
      end

      it "goes with the resource" do
        resource.update(target_storage_configuration: gp3)
        resource.destroy
        expect(PostgresStorageConfiguration.where(owner_id: resource.id).count).to eq(0)
      end
    end

    describe "jolt cache" do
      let(:jolt) { PostgresResource.build_storage_configuration("gp3", 4096, 16_000, 500, cache: "jolt", vm_size: "m8gd.large") }

      it "fronts the network volume with jolt at /dat and reports the resource's cache" do
        expect(jolt["logical_volumes"].last).to eq("id" => "dat", "kind" => "jolt", "profile" => "unordered_writeback", "chunk_n" => 32, "cache" => "cache-dev", "volume_ids" => ["data-0"])
        resource.update(target_storage_configuration: gp3)
        expect(resource.storage_cache).to eq("bcache")
        resource.update(target_storage_configuration: jolt)
        expect(resource.storage_cache).to eq("jolt")
      end

      it "keeps the cache through copies" do
        resource.update(target_vm_size: "m8gd.large", target_storage_configuration: jolt)
        expect(PostgresStorageConfiguration.cache_kind(resource.copy_storage_configuration)).to eq("jolt")
      end

      it "keeps jolt's profile through copies, and copies onto another cache when asked" do
        ordered = PostgresResource.build_storage_configuration("gp3", 4096, 16_000, 500, cache: "jolt_ordered", vm_size: "m8gd.large")
        resource.update(target_vm_size: "m8gd.large", target_storage_configuration: ordered)
        expect(PostgresStorageConfiguration.cache_choice(resource.copy_storage_configuration)).to eq("jolt_ordered")

        resource.update_storage_configuration(resource.copy_storage_configuration(cache: "jolt"))
        expect(resource.reload.storage_cache).to eq("jolt")
      end
    end

    describe "#update_storage_configuration" do
      it "carries a new layout to read replicas with their own generation" do
        replica = create_postgres_resource(project:, location_id:).update(parent_id: resource.id, target_vm_size: "m8gd.large")
        resource.update_storage_configuration(gp3)
        expect(resource.reload.target_storage_configuration).to eq(gp3)
        expect(replica.reload.storage_type).to eq("gp3")
        expect(replica.storage_configuration_id).not_to eq(resource.storage_configuration_id)
      end

      it "moves read replicas back to local storage with the resource" do
        replica = create_postgres_resource(project:, location_id:).update(parent_id: resource.id, target_vm_size: "m8gd.large")
        resource.update_storage_configuration(gp3)
        resource.update_storage_configuration(nil)
        expect(resource.reload.network_backed?).to be false
        expect(replica.reload.network_backed?).to be false
      end

      it "leaves read replicas alone when the configuration is unchanged" do
        replica = create_postgres_resource(project:, location_id:).update(parent_id: resource.id, target_vm_size: "m8gd.large")
        resource.update_storage_configuration(gp3)
        configuration_id = replica.reload.storage_configuration_id
        resource.update_storage_configuration(resource.target_storage_configuration)
        expect(replica.reload.storage_configuration_id).to eq(configuration_id)
      end
    end

    describe "#jolt_chunk_n" do
      it "keeps the chunk size through copies, and defaults where the cache is not jolt" do
        expect(resource.jolt_chunk_n).to eq(32)
        resource.update(target_vm_size: "m8gd.large", target_storage_configuration: PostgresResource.build_storage_configuration("gp3", 4096, nil, nil, cache: "jolt", vm_size: "m8gd.large", chunk_n: 16))
        expect(resource.jolt_chunk_n).to eq(16)
        expect(PostgresStorageConfiguration.data_device_spec(resource.copy_storage_configuration)["chunk_n"]).to eq(16)
      end
    end

    describe "striped jolt" do
      let(:striped) { PostgresResource.build_storage_configuration("gp3", 4096, 16_000, 500, cache: "jolt", vm_size: "m8gd.large", stripes: 4) }

      it "reports totals across the striped volumes" do
        resource.update(target_vm_size: "m8gd.large", target_storage_configuration: striped)
        expect([resource.network_volume_count, resource.network_volume_size_gib, resource.network_volume_iops, resource.network_volume_throughput_mibps]).to eq([4, 4096, 16_000, 500])
      end

      it "keeps the stripe through copies, and stripes from the console when asked" do
        resource.update(target_vm_size: "m8gd.large", target_storage_configuration: striped)
        expect(PostgresStorageConfiguration.network_volume_specs(resource.copy_storage_configuration).size).to eq(4)

        resource.update_storage_configuration(resource.copy_storage_configuration(stripes: 1))
        expect(resource.reload.network_volume_count).to eq(1)
        expect(resource.network_volume_size_gib).to eq(4096)
      end

      it "refuses to stripe bcache" do
        expect { PostgresResource.build_storage_configuration("gp3", 4096, nil, nil, cache: "bcache", vm_size: "m8gd.large", stripes: 2) }
          .to raise_error(ArgumentError, "bcache fronts one network volume")
      end
    end

    describe "#copy_storage_configuration" do
      it "repeats the request as a generation of its own" do
        resource.update(target_vm_size: "m8gd.large", target_storage_configuration: gp3)
        copy = resource.copy_storage_configuration

        expect(PostgresStorageConfiguration.same_devices?(copy, gp3)).to be true
        expect(copy["id"]).not_to eq(resource.storage_configuration_id)
      end

      it "copies nothing from a local resource" do
        expect(resource.copy_storage_configuration).to be_nil
      end
    end

    describe "#data_volume_size_gib" do
      it "is the local storage target when nothing fronts it" do
        expect(resource.data_volume_size_gib).to eq(resource.target_storage_size_gib)
      end

      it "is the network volume's size when one holds the data" do
        resource.update(target_storage_configuration: gp3)
        expect(resource.data_volume_size_gib).to eq(4096)
      end
    end

    describe "#target_storage_capacity_gib" do
      it "measures a network-backed resource by its data volume, not its cache" do
        resource.update(target_storage_configuration: gp3)
        expect(resource.target_storage_capacity_gib).to eq(4096.0)
      end
    end

    describe "#local_storage_capacity_gib" do
      it "reads instance storage outside AWS as binary GiB already" do
        expect(resource.local_storage_capacity_gib(118)).to eq(118.0)
      end
    end

    describe "#latest_backup_too_large_for_target?" do
      let(:aws_location) {
        Location.create(name: "us-east-1", provider: "aws", display_name: "aws-us-east-1", ui_name: "aws-us-east-1", visible: true)
          .tap {
            LocationCredentialAws.create_with_id(it, access_key: "k", secret_key: "s")
            LocationAz.create(location_id: it.id, az: "a", zone_id: "use1-az1")
          }
      }
      let(:timeline) { create_postgres_timeline(location_id: aws_location.id) }
      let(:aws_resource) { create_postgres_resource(project:, location_id: aws_location.id) }
      let(:small_gp3) { PostgresResource.build_storage_configuration("gp3", 112, 3000, 125, cache: "bcache", vm_size: "m8gd.large") }

      def server_with_storage(size_gib, network:)
        aws_resource.update(target_storage_size_gib: size_gib)
        server = create_postgres_server(resource: aws_resource, timeline:)
        server.vm.vm_storage_volumes_dataset.exclude(boot: true).update(network_volume_id: NetworkVolume.create(location_id: aws_location.id, size_gib:).id) if network
      end

      it "does not treat moving 118 GB of instance storage to a 112 GiB volume as a shrink" do
        server_with_storage(118, network: false)
        aws_resource.update(target_storage_configuration: small_gp3)

        # 100 fits 112 but not the 112 * 0.8 = 89.6 a shrink would allow.
        timeline.update(latest_backup_size_in_gib: 100)
        expect(PostgresResource[aws_resource.id].latest_backup_too_large_for_target?).to be(false)
      end

      it "treats moving a 115 GiB volume to 118 GB of instance storage as a shrink" do
        server_with_storage(115, network: true)
        aws_resource.update(target_storage_size_gib: 118)

        # 90 fits the converted 109.9 but not 109.9 * 0.8 = 87.9.
        timeline.update(latest_backup_size_in_gib: 90)
        expect(PostgresResource[aws_resource.id].latest_backup_too_large_for_target?).to be(true)
      end
    end

    describe "#next_storage_auto_scale_option" do
      it "offers nothing for network storage, so upstream alerts without resizing" do
        resource.update(target_storage_configuration: gp3)
        expect(resource.next_storage_auto_scale_option).to be_nil
      end

      it "consults the option tree for local storage" do
        create_postgres_server(resource:)

        expect(resource.next_storage_auto_scale_option).to include("storage_size")
      end
    end

    describe "#can_cancel_storage_auto_scale?" do
      it "has nothing to restore for network storage" do
        resource.update(target_storage_configuration: gp3)
        expect(resource.can_cancel_storage_auto_scale?).to be false
      end

      it "defers to upstream for local storage" do
        expect(resource.can_cancel_storage_auto_scale?).to be false
        expect(resource).not_to be_network_backed
      end
    end
  end

  # A wrong accept over-bills a customer, a wrong reject stops their billing.
  describe "billing eligibility" do
    def eligible?(res)
      PostgresResource.billing_eligible.where(id: res.id).count == 1
    end

    before { resource.strand.update(label: "wait") }

    it "accepts a running resource" do
      expect(eligible?(resource)).to be(true)
    end

    it "rejects a resource outside a running label" do
      resource.strand.update(label: "destroy")
      expect(eligible?(resource)).to be(false)
    end

    it "rejects a resource with no strand" do
      resource.strand.destroy
      expect(eligible?(resource)).to be(false)
    end

    it "rejects a resource still provisioning" do
      resource.incr_initial_provisioning
      expect(eligible?(resource)).to be(false)
    end

    it "rejects a deactivated resource" do
      resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_state", "value" => "deactivated"}]))
      expect(eligible?(resource)).to be(false)
    end

    it "rejects a deactivated resource whose tag carries extra keys" do
      resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_state", "value" => "deactivated", "note" => "x"}]))
      expect(eligible?(resource)).to be(false)
    end

    it "accepts a resource whose chc_state tag has no value" do
      resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_state"}]))
      expect(eligible?(resource)).to be(true)
    end

    it "ignores unrelated tags" do
      resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_org_id", "value" => "org"}]))
      expect(eligible?(resource)).to be(true)
    end

    it "rejects a resource being destroyed" do
      resource.incr_destroy
      expect(eligible?(resource)).to be(false)
    end

    it "rejects a resource already destroying" do
      resource.incr_destroying
      expect(eligible?(resource)).to be(false)
    end
  end

  describe "network_backed" do
    def network_backed?(res)
      by_dataset = PostgresResource.network_backed.where(id: res.id).count == 1
      expect(by_dataset).to eq(res.reload.network_backed?)
      by_dataset
    end

    it "rejects a resource with no storage configuration" do
      expect(network_backed?(resource)).to be(false)
    end

    it "accepts a resource with a volume type" do
      resource.update(target_storage_configuration: PostgresResource.build_storage_configuration("gp3", 4096, nil, nil, cache: "bcache", vm_size: "m8gd.large"))
      expect(network_backed?(resource)).to be(true)
    end
  end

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
      expect(Util).to receive(:send_email).with(anything, "PostgreSQL Planned Maintenance: #{resource.name}", hash_including(greeting: "Hello,"))
      resource.send_failover_notification(mode: "planned")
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

  describe "#blocking_queries_enabled?" do
    it "returns true when the opt-in tag is true" do
      resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_postgres_blocking_queries_enabled", "value" => "true"}]))
      expect(resource.blocking_queries_enabled?).to be(true)
    end

    it "returns false when the opt-in tag is absent" do
      resource.update(tags: Sequel.pg_jsonb([{"key" => "env", "value" => "true"}]))
      expect(resource.blocking_queries_enabled?).to be(false)
    end

    it "returns false when the opt-in tag has another value" do
      resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_postgres_blocking_queries_enabled", "value" => "on"}]))
      expect(resource.blocking_queries_enabled?).to be(false)
    end
  end

  describe "#performance_advisor_enabled?" do
    it "returns true when the advisor tag is true" do
      resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_postgres_performance_advisor_enabled", "value" => "true"}]))
      expect(resource.performance_advisor_enabled?).to be(true)
    end

    it "returns false when the advisor tag is absent" do
      resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_postgres_blocking_queries_enabled", "value" => "true"}]))
      expect(resource.performance_advisor_enabled?).to be(false)
    end

    it "returns false when the advisor tag has another value" do
      resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_postgres_performance_advisor_enabled", "value" => "TRUE"}]))
      expect(resource.performance_advisor_enabled?).to be(false)
    end
  end

  describe "#pgbouncer_metrics_enabled?" do
    it "returns true when the opt-in tag is true" do
      resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_postgres_pgbouncer_metrics_enabled", "value" => "true"}]))
      expect(resource.pgbouncer_metrics_enabled?).to be(true)
    end

    it "returns false when the opt-in tag is absent" do
      resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_postgres_blocking_queries_enabled", "value" => "true"}]))
      expect(resource.pgbouncer_metrics_enabled?).to be(false)
    end

    it "returns false when the opt-in tag has another value" do
      resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_postgres_pgbouncer_metrics_enabled", "value" => "yes"}]))
      expect(resource.pgbouncer_metrics_enabled?).to be(false)
    end
  end

  describe "#around_update" do
    let(:opt_in) { {"key" => "chc_postgres_blocking_queries_enabled", "value" => "true"} }
    let(:servers) { [create_postgres_server(resource:), create_postgres_server(resource:, is_representative: false)] }

    def configure_metrics_count
      Semaphore.where(strand_id: servers.map(&:id), name: "configure_metrics").count
    end

    def configure_count
      Semaphore.where(strand_id: servers.map(&:id), name: "configure").count
    end

    before { servers }

    it "reruns configure_metrics on every server when the opt-in tag is added" do
      resource.update(tags: Sequel.pg_jsonb([opt_in]))
      expect(configure_metrics_count).to eq(2)
      expect(configure_count).to eq(0)
    end

    it "reruns configure_metrics on every server when the opt-in tag is removed" do
      PostgresResource.where(id: resource.id).update(tags: Sequel.pg_jsonb([opt_in]))
      resource.reload.update(tags: Sequel.pg_jsonb([]))
      expect(configure_metrics_count).to eq(2)
    end

    it "reruns configure_metrics when the instance update route flips the opt-in tag" do
      resource.update_target_sizes_with_replicas(target_vm_size: resource.target_vm_size, target_storage_size_gib: resource.target_storage_size_gib, tags: [opt_in])
      expect(configure_metrics_count).to eq(2)
    end

    it "does not rerun configure_metrics when only other tags change" do
      PostgresResource.where(id: resource.id).update(tags: Sequel.pg_jsonb([opt_in]))
      resource.reload.update(tags: Sequel.pg_jsonb([opt_in, {"key" => "env", "value" => "prod"}]))
      expect(resource.reload.tags).to include({"key" => "env", "value" => "prod"})
      expect(configure_metrics_count).to eq(0)
    end

    it "does not rerun configure_metrics for an update without tags" do
      resource.update(target_storage_size_gib: 128)
      expect(resource.reload.target_storage_size_gib).to eq(128)
      expect(configure_metrics_count).to eq(0)
    end

    it "keeps a concurrent opt-in when a request resends the tags it read earlier" do
      stale_tags = resource.tags
      PostgresResource.where(id: resource.id).update(tags: Sequel.pg_jsonb([opt_in]))
      resource.update(target_storage_size_gib: 128, tags: stale_tags)
      expect(resource.reload.tags).to eq([opt_in])
      expect(configure_metrics_count).to eq(0)
    end

    it "reruns configure, not configure_metrics, when the vercel tag is added" do
      resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_integration", "value" => "vercel"}]))
      expect(configure_count).to eq(2)
      expect(configure_metrics_count).to eq(0)
    end

    it "reruns configure when the vercel tag is removed" do
      PostgresResource.where(id: resource.id).update(tags: Sequel.pg_jsonb([{"key" => "chc_integration", "value" => "vercel"}]))
      resource.reload.update(tags: Sequel.pg_jsonb([]))
      expect(configure_count).to eq(2)
    end

    it "does not rerun configure for a non-vercel chc_integration value" do
      resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_integration", "value" => "nope"}]))
      expect(configure_count).to eq(0)
    end

    it "reruns configure_metrics when a stale tag list drops a concurrent opt-in" do
      stale_tags = resource.tags
      PostgresResource.where(id: resource.id).update(tags: Sequel.pg_jsonb([opt_in]))
      resource.update(tags: Sequel.pg_jsonb(stale_tags + [{"key" => "env", "value" => "prod"}]))
      expect(resource.reload.blocking_queries_enabled?).to be(false)
      expect(configure_metrics_count).to eq(2)
    end

    describe "with the performance advisor tag" do
      let(:advisor) { {"key" => "chc_postgres_performance_advisor_enabled", "value" => "true"} }

      it "reruns configure_metrics on every server when the advisor tag is added" do
        resource.update(tags: Sequel.pg_jsonb([advisor]))
        expect(configure_metrics_count).to eq(2)
      end

      it "reruns configure_metrics on every server when the advisor tag is removed" do
        PostgresResource.where(id: resource.id).update(tags: Sequel.pg_jsonb([advisor]))
        resource.reload.update(tags: Sequel.pg_jsonb([]))
        expect(configure_metrics_count).to eq(2)
      end

      it "reruns configure_metrics when the advisor tag changes to another value" do
        PostgresResource.where(id: resource.id).update(tags: Sequel.pg_jsonb([advisor]))
        resource.reload.update(tags: Sequel.pg_jsonb([advisor.merge("value" => "false")]))
        expect(configure_metrics_count).to eq(2)
      end

      it "reruns configure_metrics once when the advisor tag and the opt-in flip together" do
        resource.update(tags: Sequel.pg_jsonb([advisor, opt_in]))
        expect(configure_metrics_count).to eq(2)
      end

      it "reruns configure_metrics when a stale tag list drops a concurrent advisor tag" do
        stale_tags = resource.tags
        PostgresResource.where(id: resource.id).update(tags: Sequel.pg_jsonb([advisor]))
        resource.update(tags: Sequel.pg_jsonb(stale_tags + [{"key" => "env", "value" => "prod"}]))
        expect(resource.reload.performance_advisor_enabled?).to be(false)
        expect(configure_metrics_count).to eq(2)
      end
    end

    describe "with the pgbouncer metrics tag" do
      let(:pgbouncer) { {"key" => "chc_postgres_pgbouncer_metrics_enabled", "value" => "true"} }

      it "reruns configure and configure_metrics on every server when the tag is added" do
        resource.update(tags: Sequel.pg_jsonb([pgbouncer]))
        expect(configure_count).to eq(2)
        expect(configure_metrics_count).to eq(2)
      end

      it "reruns only configure_metrics on every server when the tag is removed" do
        PostgresResource.where(id: resource.id).update(tags: Sequel.pg_jsonb([pgbouncer]))
        resource.reload.update(tags: Sequel.pg_jsonb([]))
        expect(configure_count).to eq(0)
        expect(configure_metrics_count).to eq(2)
      end
    end

    describe "with a read replica" do
      let(:env_tag) { {"key" => "env", "value" => "replica"} }
      let(:replica) { create_postgres_resource(project:, location_id:).update(parent_id: resource.id, tags: Sequel.pg_jsonb([env_tag])) }
      let(:replica_server) { create_postgres_server(resource: replica) }

      def replica_configure_metrics_count
        Semaphore.where(strand_id: replica_server.id, name: "configure_metrics").count
      end

      before { replica_server }

      it "gives the replica the opt-in and reruns configure_metrics on its servers" do
        resource.update(tags: Sequel.pg_jsonb([opt_in]))
        expect(replica.reload.tags).to contain_exactly(env_tag, opt_in)
        expect(replica_configure_metrics_count).to eq(1)
      end

      it "removes the opt-in from the replica and keeps its other tags" do
        PostgresResource.where(id: [resource.id, replica.id]).update(tags: Sequel.pg_jsonb([env_tag, opt_in]))
        resource.reload.update(tags: Sequel.pg_jsonb([env_tag]))
        expect(replica.reload.tags).to eq([env_tag])
        expect(replica_configure_metrics_count).to eq(1)
      end

      it "leaves a replica that already has the opt-in alone" do
        PostgresResource.where(id: replica.id).update(tags: Sequel.pg_jsonb([env_tag, opt_in]))
        resource.update(tags: Sequel.pg_jsonb([opt_in]))
        expect(replica.reload.tags).to eq([env_tag, opt_in])
        expect(replica_configure_metrics_count).to eq(0)
      end

      it "keeps tags another writer saved after the replica was loaded" do
        stale_replica = PostgresResource[replica.id]
        deactivated = {"key" => "chc_state", "value" => "deactivated"}
        PostgresResource.where(id: replica.id).update(tags: Sequel.pg_jsonb([env_tag, deactivated]))
        stale_replica.set_opt_in_tags("chc_postgres_blocking_queries_enabled" => true)
        expect(replica.reload.tags).to contain_exactly(env_tag, deactivated, opt_in)
      end

      it "leaves a promoted replica alone" do
        replica.update(restore_target: Time.now)
        resource.update(tags: Sequel.pg_jsonb([opt_in]))
        expect(replica.reload.blocking_queries_enabled?).to be(false)
        expect(replica_configure_metrics_count).to eq(0)
      end

      it "gives the replica the pgbouncer metrics tag and reruns configure_metrics on its servers" do
        pgbouncer = {"key" => "chc_postgres_pgbouncer_metrics_enabled", "value" => "true"}
        resource.update(tags: Sequel.pg_jsonb([pgbouncer]))
        expect(replica.reload.tags).to contain_exactly(env_tag, pgbouncer)
        expect(replica_configure_metrics_count).to eq(1)
      end

      it "removes the pgbouncer metrics tag from the replica and keeps its other tags" do
        pgbouncer = {"key" => "chc_postgres_pgbouncer_metrics_enabled", "value" => "true"}
        PostgresResource.where(id: [resource.id, replica.id]).update(tags: Sequel.pg_jsonb([env_tag, pgbouncer]))
        resource.reload.update(tags: Sequel.pg_jsonb([env_tag]))
        expect(replica.reload.tags).to eq([env_tag])
        expect(replica_configure_metrics_count).to eq(1)
      end

      it "applies both opt-ins to the replica in one update" do
        pgbouncer = {"key" => "chc_postgres_pgbouncer_metrics_enabled", "value" => "true"}
        resource.update(tags: Sequel.pg_jsonb([opt_in, pgbouncer]))
        expect(replica.reload.tags).to contain_exactly(env_tag, opt_in, pgbouncer)
        expect(replica_configure_metrics_count).to eq(1)
        expect(Semaphore.where(strand_id: replica_server.id, name: "configure").count).to eq(1)
      end

      it "keeps the advisor tag off the replica" do
        resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_postgres_performance_advisor_enabled", "value" => "true"}]))
        expect(replica.reload.tags).to eq([env_tag])
        expect(replica_configure_metrics_count).to eq(0)
        expect(configure_metrics_count).to eq(2)
      end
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

  describe "#vercel_pamjwt_config" do
    before do
      allow(Config).to receive_messages(vercel_jwt_issuer: "https://issuer.example", vercel_jwt_jwks_url: "https://issuer.example/jwks.json")
      resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_integration", "value" => "vercel"}]))
    end

    it "is nil for an untagged resource" do
      resource.update(tags: Sequel.pg_jsonb([]))
      expect(resource.vercel_pamjwt_config).to be_nil
    end

    it "is nil when the integration is not configured in this environment" do
      allow(Config).to receive(:vercel_jwt_issuer).and_return(nil)
      expect(resource.vercel_pamjwt_config).to be_nil
    end

    it "is nil when the jwks url is unset" do
      allow(Config).to receive(:vercel_jwt_jwks_url).and_return(nil)
      expect(resource.vercel_pamjwt_config).to be_nil
    end

    it "builds a validator with the resource UUID as audience" do
      expect(resource.vercel_pamjwt_config).to eq([{
        "issuer" => "https://issuer.example",
        "jwks_url" => "https://issuer.example/jwks.json",
        "algs" => ["RS256"],
        "audience" => resource.id,
      }])
    end
  end
end
