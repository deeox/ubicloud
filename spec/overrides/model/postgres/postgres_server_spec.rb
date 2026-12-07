# frozen_string_literal: true

require_relative "../../../model/spec_helper"

RSpec.describe PostgresServer::PrependMethods do # rubocop:disable RSpec/SpecFilePathFormat
  subject(:postgres_server) {
    PostgresServer.create(
      timeline:, resource:, vm_id: vm.id, is_representative: true,
      synchronization_status: "ready", timeline_access: "push", version: "16",
    )
  }

  let(:project) { Project.create(name: "postgres-server") }
  let(:project_service) { Project.create(name: "postgres-service") }
  let(:timeline) { create_postgres_timeline(location_id: location.id) }
  let(:resource) { create_postgres_resource(project:, location_id: location.id) }
  let(:private_subnet) {
    PrivateSubnet.create(
      name: "postgres-subnet", project:, location:,
      net4: NetAddr::IPv4Net.parse("172.0.0.0/26"),
      net6: NetAddr::IPv6Net.parse("fdfa:b5aa:14a3:4a3d::/64"),
    )
  }
  let(:vm) { create_hosted_vm(project, private_subnet, "dummy-vm") }
  let(:location) {
    Location.create(
      name: "us-west-2", project:, display_name: "us-west-2", ui_name: "us-west-2",
      provider: "ubicloud", visible: true,
    )
  }

  before do
    allow(Config).to receive(:postgres_service_project_id).and_return(project_service.id)
    resource.update(cert_auth_users: [])
    MinioCluster.create(
      project_id: Config.postgres_service_project_id, location:, name: "pgminio",
      admin_user: "root", admin_password: "root",
    )
  end

  describe "network-backed storage" do
    let(:gp3) { PostgresResource.build_storage_configuration("gp3", 4096, nil, nil, cache: "bcache", vm_size: "m8gd.large") }

    let(:aws_location) {
      Location.create(name: "us-east-1", project:, display_name: "aws-us-east-1", ui_name: "aws-us-east-1", provider: "aws", visible: true)
    }

    def attach_volume(volume_type, size_gib, configuration_id: nil)
      nv = NetworkVolume.create(location_id: aws_location.id, size_gib:, storage_configuration_id: configuration_id, storage_configuration_volume: configuration_id && "data-0")
      AwsVolume.create_with_id(nv, volume_type:)
      VmStorageVolume.create(vm_id: vm.id, boot: false, size_gib:, disk_index: 1, network_volume_id: nv.id)
      vm.associations.delete(:vm_storage_volumes)
    end

    def network_backed!(frame = {})
      resource.update(target_storage_configuration: gp3)
      attach_volume("gp3", 4096, configuration_id: gp3["id"])
      postgres_server.resource.refresh
      Strand.create_with_id(postgres_server, prog: "Postgres::PostgresServerNexus", label: "wait", stack: [frame])
      postgres_server.associations.delete(:strand)
    end

    def wal_filesystem_of(size_gib)
      network_backed!("wal_mount_size_gib" => size_gib)
    end

    describe "#network_backed?" do
      it "follows the server's own volumes rather than the resource's target" do
        attach_volume("gp3", 4096)
        expect(postgres_server.network_backed?).to be true
        expect(postgres_server.resource.network_backed?).to be false
      end
    end

    describe "#needs_recycling?" do
      it "recycles a server whose only mismatch is a newer storage configuration" do
        network_backed!
        postgres_server.update(version: resource.target_version, image_family: resource.target_image_family)
        resource.update(target_vm_size: vm.display_size)
        postgres_server.resource.refresh
        expect(postgres_server.needs_recycling?).to be false

        resource.update(target_storage_configuration: PostgresResource.build_storage_configuration("io2", 4096, 16_000, nil, cache: "bcache", vm_size: "m8gd.large"))
        postgres_server.resource.refresh
        expect(postgres_server.needs_recycling?).to be true
      end
    end

    describe "#jolt_chunk_n" do
      it "reads the chunk size of the server's own volume" do
        configuration = PostgresResource.build_storage_configuration("gp3", 4096, nil, nil, cache: "jolt", vm_size: "m8gd.large", chunk_n: 16)
        resource.update(target_storage_configuration: configuration)
        attach_volume("gp3", 4096, configuration_id: configuration["id"])
        expect(postgres_server.jolt_chunk_n).to eq(16)
      end
    end

    describe "#jolt_profile" do
      it "reads the profile of the server's own volume" do
        ordered = PostgresResource.build_storage_configuration("gp3", 4096, nil, nil, cache: "jolt_ordered", vm_size: "m8gd.large")
        resource.update(target_storage_configuration: ordered)
        attach_volume("gp3", 4096, configuration_id: ordered["id"])
        expect(postgres_server.jolt_profile).to eq("ordered_writeback")
      end

      it "reads unordered jolt's profile" do
        unordered = PostgresResource.build_storage_configuration("gp3", 4096, nil, nil, cache: "jolt", vm_size: "m8gd.large")
        resource.update(target_storage_configuration: unordered)
        attach_volume("gp3", 4096, configuration_id: unordered["id"])
        expect(postgres_server.jolt_profile).to eq("unordered_writeback")
      end
    end

    describe "jolt pages" do
      let(:session) { {ssh_session: Net::SSH::Connection::Session.allocate, export_count: 0} }
      let(:cat) { "sudo dmsetup status jolt-dat 2>/dev/null || true" }

      def jolt!
        jolt = PostgresResource.build_storage_configuration("gp3", 4096, nil, nil, cache: "jolt", vm_size: "m8gd.large")
        resource.update(target_storage_configuration: jolt)
        attach_volume("gp3", 4096, configuration_id: jolt["id"])
      end

      def status(journal_broken:, failed:) = "0 2097152000 jolt integrity_fault=0 journal_broken=#{journal_broken} journal_broken_err=0 failed=#{failed} failed_cause=0 sn_io_ops_s[c_rd/c_wr]=2414:706\n"

      it "pages each field that reads 1 and resolves it once it reads 0" do
        expect(session[:ssh_session]).to receive(:_exec!).with(cat).and_return(status(journal_broken: 1, failed: 0), status(journal_broken: 0, failed: 1))
        postgres_server.observe_jolt(session)
        page = Page.from_tag_parts("PGJoltJournalBroken", postgres_server.id)
        expect([page.summary, page.severity]).to eq(["#{postgres_server.ubid} jolt journal_broken", "warning"])
        expect(Page.from_tag_parts("PGJoltDeviceFailed", postgres_server.id)).to be_nil

        postgres_server.observe_jolt(session)
        expect(Semaphore.where(strand_id: page.id, name: "resolve").count).to eq(1)
        failed = Page.from_tag_parts("PGJoltDeviceFailed", postgres_server.id)
        expect([failed.summary, failed.severity]).to eq(["#{postgres_server.ubid} jolt failed", "warning"])
      end

      it "pages nothing when the status cannot be read" do
        expect(session[:ssh_session]).to receive(:_exec!).with(cat).and_return("")
        postgres_server.observe_jolt(session)
        expect(Page.count).to eq(0)
      end

      it "keeps a page open while the status cannot be read" do
        expect(session[:ssh_session]).to receive(:_exec!).with(cat).and_return(status(journal_broken: 1, failed: 0), "")
        2.times { postgres_server.observe_jolt(session) }
        page = Page.from_tag_parts("PGJoltJournalBroken", postgres_server.id)
        expect(Semaphore.where(strand_id: page.id, name: "resolve").count).to eq(0)
      end

      def export_twice
        tsdb_client = instance_double(VictoriaMetrics::Client)
        allow(postgres_server).to receive_messages(scrape_endpoints: [], observe_data_disk_usage: nil, observe_root_disk_usage: nil, observe_archival_backlog: nil,
          observe_io_throttle: nil, observe_metrics_backlog: nil, observe_replica_lag: nil)
        session[:export_count] = 12
        2.times { postgres_server.export_metrics(session:, tsdb_client:) }
      end

      it "observes jolt once on the export cadence" do
        jolt!
        expect(session[:ssh_session]).to receive(:_exec!).with(cat).once.and_return(status(journal_broken: 1, failed: 0))
        export_twice
        expect(Page.from_tag_parts("PGJoltJournalBroken", postgres_server.id)).not_to be_nil
      end

      it "leaves a failed export's error for the monitor to classify" do
        jolt!
        expect(postgres_server).to receive(:scrape_endpoints).and_raise(IOError, "closed stream")
        expect(session[:ssh_session]).not_to receive(:_exec!)
        session[:export_count] = 12
        expect { postgres_server.export_metrics(session:, tsdb_client: instance_double(VictoriaMetrics::Client)) }.to raise_error(IOError, "closed stream")
      end

      it "does not observe jolt on another server" do
        expect(session[:ssh_session]).not_to receive(:_exec!)
        export_twice
        expect(Page.count).to eq(0)
      end
    end

    describe "#jolt_cache?" do
      it "is false for a local-storage server" do
        expect(postgres_server.jolt_cache?).to be false
      end

      it "is false for a volume linked to no configuration" do
        attach_volume("gp3", 4096)
        expect(postgres_server.jolt_cache?).to be false
      end

      it "reads the server's own configuration, not the resource's target" do
        jolt = PostgresResource.build_storage_configuration("gp3", 4096, nil, nil, cache: "jolt", vm_size: "m8gd.large")
        resource.update(target_storage_configuration: jolt)
        attach_volume("gp3", 4096, configuration_id: jolt["id"])
        expect(postgres_server.jolt_cache?).to be true
        resource.update(target_storage_configuration: PostgresResource.build_storage_configuration("gp3", 4096, nil, nil, cache: "bcache", vm_size: "m8gd.large"))
        expect(postgres_server.jolt_cache?).to be true
      end
    end

    describe "#storage_layout_mismatch?" do
      it "keeps a local server on local storage" do
        expect(postgres_server.storage_layout_mismatch?).to be false
      end

      it "replaces a local server once the resource asks for a network volume" do
        resource.update(target_storage_configuration: gp3)
        postgres_server.resource.refresh
        expect(postgres_server.storage_layout_mismatch?).to be true
        expect(postgres_server.needs_recycling?).to be true
      end

      it "replaces a network-backed server once the resource asks for local storage" do
        attach_volume("gp3", 4096)
        expect(postgres_server.storage_layout_mismatch?).to be true
      end

      it "keeps a server whose volume matches the request" do
        network_backed!
        expect(postgres_server.storage_layout_mismatch?).to be false
      end

      it "replaces a server once the resource moves to a newer configuration" do
        network_backed!
        postgres_server.resource.update(target_storage_configuration: PostgresResource.build_storage_configuration("io2", 4096, 16_000, nil, cache: "bcache", vm_size: "m8gd.large"))
        expect(postgres_server.storage_layout_mismatch?).to be true
      end
    end

    describe "#data_volumes" do
      it "lists the non-boot volumes in guest order" do
        expect(postgres_server.data_volumes.map(&:boot)).to all(be false)
      end
    end

    describe "#wal_mount_size_gib" do
      it "is nil when nothing fronts the data volume" do
        expect(postgres_server.wal_mount_size_gib).to be_nil
      end

      it "prefers the size the strand frame recorded" do
        wal_filesystem_of(64)
        expect(postgres_server.wal_mount_size_gib).to eq(64)
      end

      it "measures the guest when the frame has no size" do
        network_backed!
        expect(postgres_server.vm.sshable).to receive(:_cmd).with("findmnt -bno SIZE /wal").and_return("68719476736\n")
        expect(postgres_server.wal_mount_size_gib).to eq(64)
      end

      it "reports nothing when the guest cannot be measured" do
        network_backed!
        expect(postgres_server.vm.sshable).to receive(:_cmd).and_raise(Sshable::SshError.new("boom", "", "", nil, nil))
        expect(Clog).to receive(:emit).with("Failed to measure WAL partition size", anything)
        expect(postgres_server.wal_mount_size_gib).to be_nil
      end

      it "reports nothing when the guest answers with something unparseable" do
        network_backed!
        expect(postgres_server.vm.sshable).to receive(:_cmd).and_return("not a size")
        expect(Clog).to receive(:emit).with("Failed to measure WAL partition size", anything)
        expect(postgres_server.wal_mount_size_gib).to be_nil
      end
    end

    describe "#max_wal_size_gib" do
      it "is a share of the data volume for local storage" do
        expect(postgres_server.max_wal_size_gib).to eq((postgres_server.storage_size_gib * 4 / 100).clamp(5, 256))
      end

      it "keeps the checkpoint trigger under the WAL filesystem's capacity" do
        wal_filesystem_of(16)
        expect(postgres_server.max_wal_size_gib).to eq(2)
      end

      it "assumes a small WAL filesystem when the size is unknown" do
        network_backed!
        expect(postgres_server.vm.sshable).to receive(:_cmd).with("findmnt -bno SIZE /wal")
          .and_raise(Sshable::SshError.new("findmnt", "", "not mounted", 1, nil))
        expect(Clog).to receive(:emit).with("Failed to measure WAL partition size", anything).and_call_original
        expect(postgres_server.max_wal_size_gib).to eq(2)
      end

      it "never exceeds what the data volume alone would allow" do
        wal_filesystem_of(100_000)
        expect(postgres_server.max_wal_size_gib).to eq((postgres_server.storage_size_gib * 4 / 100).clamp(5, 256))
      end
    end

    describe "#archival_backlog_threshold" do
      it "sizes the backlog from the data volume for local storage" do
        expect(postgres_server.archival_backlog_threshold)
          .to eq([(postgres_server.storage_size_gib * 1024 / (16 * 100)) * 5, 1000].min)
      end

      it "sizes the backlog from the WAL filesystem when there is one" do
        wal_filesystem_of(64)
        expect(postgres_server.archival_backlog_threshold).to eq((64 * 1024 / 1600) * 5)
      end
    end

    describe "#billed_storage_size_gib" do
      it "bills the data volume for local storage" do
        expect(postgres_server.billed_storage_size_gib).to eq(postgres_server.storage_size_gib)
      end

      it "bills the local cache when a network volume holds the data" do
        network_backed!
        expect(postgres_server.billed_storage_size_gib).to eq(resource.target_storage_size_gib)
      end
    end

    describe "#instance_store_device_glob" do
      it "names the EC2 instance store" do
        postgres_server.vm.update(location_id: Location.create(name: "isdg-aws", provider: "aws", project_id: project.id, display_name: "isdg-aws", ui_name: "isdg-aws", visible: true).id)
        expect(postgres_server.instance_store_device_glob).to include("Amazon_EC2_NVMe_Instance_Storage")
      end

      it "names the GCE local SSDs" do
        postgres_server.vm.update(location_id: Location[name: "gcp-us-central1"].id)
        expect(postgres_server.instance_store_device_glob).to include("google-local-nvme-ssd")
      end

      it "refuses on a provider with no instance store" do
        expect { postgres_server.instance_store_device_glob }.to raise_error(/no instance-store devices/)
      end
    end
  end

  describe "#pg_stat_ch_extra_attributes" do
    it "renders instance_ubid, server_ubid, server_role, region, host_id" do
      value = postgres_server.pg_stat_ch_extra_attributes
      pairs = value.split(";").to_h { it.split(":", 2) }
      expect(pairs).to include(
        "instance_ubid" => resource.ubid,
        "server_ubid" => postgres_server.ubid,
        "server_role" => "primary",
        "read_replica_type" => "none",
        "region" => location.name,
      )
      expect(pairs).to have_key("host_id")
    end

    it "marks server_role as standby when timeline_access is fetch" do
      postgres_server.timeline_access = "fetch"
      expect(postgres_server.pg_stat_ch_extra_attributes).to include("server_role:standby")
    end

    it "uses aws_instance.instance_id for host_id on AWS-backed VMs" do
      aws_instance = instance_double(AwsInstance, instance_id: "i-0abcd1234ef567890")
      expect(postgres_server.vm).to receive(:aws_instance).and_return(aws_instance).at_least(:once)
      expect(postgres_server.pg_stat_ch_extra_attributes).to include("host_id:i-0abcd1234ef567890")
    end

    it "marks read_replica_type regional when the resource has a parent" do
      parent = create_postgres_resource(project:, location_id: location.id)
      resource.update(parent_id: parent.id)
      expect(postgres_server.pg_stat_ch_extra_attributes).to include("read_replica_type:regional")
    end
  end

  describe "#checkpoint_timeout_minutes" do
    {1 => [5, 5], 2 => [10, 10], 3 => [10, 10], 4 => [15, 20], 7 => [15, 20], 8 => [15, 30], 12 => [15, 30], 15 => [15, 30], 16 => [20, 40], 24 => [20, 40], 64 => [20, 40]}.each do |vcpus, (non_ha, ha)|
      it "is #{non_ha} min without HA and #{ha} min with HA at #{vcpus} vCPUs" do
        vm.update(vcpus:)
        expect(postgres_server.checkpoint_timeout_minutes).to eq(non_ha)
        resource.update(ha_type: PostgresResource::HaType::ASYNC)
        expect(postgres_server.reload.checkpoint_timeout_minutes).to eq(ha)
      end
    end
  end

  describe "#configure_hash" do
    it "appends pg_stat_ch.extra_attributes to the base configs hash, single-quoted" do
      value = postgres_server.configure_hash[:configs]["pg_stat_ch.extra_attributes"]
      expect(value).to start_with("'").and end_with("'")
      expect(value[1..-2]).to eq(postgres_server.pg_stat_ch_extra_attributes)
    end

    it "appends pg_stat_ch.queue_capacity sized by vCPU tier" do
      value = postgres_server.configure_hash[:configs]["pg_stat_ch.queue_capacity"]
      expect(value).to eq(postgres_server.pg_stat_ch_queue_capacity.to_s)
    end

    it "appends pg_stat_ch.string_area_size sized by vCPU tier" do
      value = postgres_server.configure_hash[:configs]["pg_stat_ch.string_area_size"]
      expect(value).to eq(postgres_server.pg_stat_ch_string_area_size.to_s)
    end

    it "enables pg_stat_ch.otel_arrow_passthrough so the bgworker emits Arrow IPC batches" do
      expect(postgres_server.configure_hash[:configs]["pg_stat_ch.otel_arrow_passthrough"]).to eq("on")
    end

    it "does not set pg_stat_ch.otel_log_queue_size (kept at compile default)" do
      expect(postgres_server.configure_hash[:configs]).not_to have_key("pg_stat_ch.otel_log_queue_size")
    end

    it "does not set pg_stat_ch.track_labels by default" do
      expect(postgres_server.configure_hash[:configs]).not_to have_key("pg_stat_ch.track_labels")
    end

    context "when track labels is enabled" do
      before { allow(Config).to receive(:postgres_pg_stat_ch_track_labels).and_return(true) }

      it "sets pg_stat_ch.track_labels" do
        expect(postgres_server.configure_hash[:configs]["pg_stat_ch.track_labels"]).to eq("on")
      end
    end

    it "appends pg_stat_ch to shared_preload_libraries" do
      expect(postgres_server.configure_hash[:configs]["shared_preload_libraries"]).to eq("'pg_cron,pg_stat_statements,pg_stat_ch'")
    end

    it "leaves checkpoint_timeout at the PostgreSQL default without the tuning flag" do
      expect(postgres_server.configure_hash[:configs]).not_to have_key("checkpoint_timeout")
    end

    it "sets the scaled checkpoint_timeout with the tuning flag" do
      project.set_ff_postgres_checkpoint_timeout_tuning(true)
      vm.update(vcpus: 16)
      resource.update(ha_type: PostgresResource::HaType::SYNC)
      expect(postgres_server.configure_hash[:configs]["checkpoint_timeout"]).to eq("40min")
    end

    it "keeps a customer's checkpoint_timeout in the user config over the tuned default" do
      project.set_ff_postgres_checkpoint_timeout_tuning(true)
      vm.update(vcpus: 2)
      resource.update(user_config: {"checkpoint_timeout" => "30min"})
      configure_hash = postgres_server.configure_hash
      expect(configure_hash[:configs]["checkpoint_timeout"]).to eq("10min")
      expect(configure_hash[:user_config]["checkpoint_timeout"]).to eq("30min")
    end

    it "overrides the base configure_hash" do
      base_method = postgres_server.method(:configure_hash).super_method
      expect(base_method).not_to be_nil
      base_configs = base_method.call[:configs]
      expect(base_configs).not_to have_key("pg_stat_ch.extra_attributes")
    end

    it "adds a caught-up wal-g listener to synchronous_standby_names for SYNC_WAL_LISTENER" do
      resource.update(ha_type: PostgresResource::HaType::SYNC_WAL_LISTENER)
      standby = PostgresServer.create(
        timeline:, resource_id: resource.id, vm_id: create_hosted_vm(project, private_subnet, "standby1").id,
        synchronization_status: "ready", timeline_access: "fetch", version: "16",
      )
      listener = PostgresWalListener.create(
        postgres_resource_id: resource.id, name: "#{resource.ubid}-listener",
        connection_status: "connected",
      )

      configure_hash = postgres_server.configure_hash
      # The listener joins under its ubid, the same [a-z0-9]{26} shape as a standby's,
      # so the list needs no quoting.
      expect(configure_hash[:configs][:synchronous_standby_names]).to eq("'ANY 1 (#{standby.ubid},#{listener.ubid})'")
      expect(configure_hash[:configs][:synchronous_standby_names]).not_to include("\"")
      # The listener's slot is created out-of-band by the listener nexus
      # (immediately_reserve), so it is intentionally NOT in physical_slots.
      expect(configure_hash[:physical_slots]).to contain_exactly(standby.ubid)
    end

    it "keeps synchronous_standby_names to the standbys when the listener is not caught up" do
      resource.update(ha_type: PostgresResource::HaType::SYNC_WAL_LISTENER)
      standby = PostgresServer.create(
        timeline:, resource_id: resource.id, vm_id: create_hosted_vm(project, private_subnet, "standby1").id,
        synchronization_status: "ready", timeline_access: "fetch", version: "16",
      )
      PostgresWalListener.create(
        postgres_resource_id: resource.id, name: "#{resource.ubid}-listener",
        connection_status: "provisioning",
      )
      expect(postgres_server.configure_hash[:configs][:synchronous_standby_names]).to eq("'ANY 1 (#{standby.ubid})'")
    end

    it "gives a standby the connected listener alone as its quorum, plus its pg_hba identity" do
      resource.update(ha_type: PostgresResource::HaType::SYNC_WAL_LISTENER)
      # the representative primary, so the server below is a standby
      postgres_server
      standby = PostgresServer.create(
        timeline:, resource_id: resource.id, vm_id: create_hosted_vm(project, private_subnet, "standby1").id,
        synchronization_status: "ready", timeline_access: "fetch", version: "16",
      )
      listener = PostgresWalListener.create(
        postgres_resource_id: resource.id, name: "#{resource.ubid}-listener",
        connection_status: "connected",
      )

      configure_hash = standby.configure_hash
      expect(configure_hash[:configs][:synchronous_standby_names]).to eq("'ANY 1 (#{listener.ubid})'")
      expect(configure_hash[:wal_listener_identity]).to eq(listener.certificate_common_name)
      expect(configure_hash[:wal_listener_user]).to eq(PostgresWalListener::REPLICATION_USER)
    end

    it "leaves a standby without a quorum while the listener is not connected" do
      resource.update(ha_type: PostgresResource::HaType::SYNC_WAL_LISTENER)
      # the representative primary, so the server below is a standby
      postgres_server
      standby = PostgresServer.create(
        timeline:, resource_id: resource.id, vm_id: create_hosted_vm(project, private_subnet, "standby1").id,
        synchronization_status: "ready", timeline_access: "fetch", version: "16",
      )
      PostgresWalListener.create(
        postgres_resource_id: resource.id, name: "#{resource.ubid}-listener",
        connection_status: "provisioning",
      )
      expect(standby.configure_hash[:configs]).not_to have_key(:synchronous_standby_names)
    end

    it "keeps synchronous_standby_names to the standbys when there is no listener" do
      resource.update(ha_type: PostgresResource::HaType::SYNC_WAL_LISTENER)
      standby = PostgresServer.create(
        timeline:, resource_id: resource.id, vm_id: create_hosted_vm(project, private_subnet, "standby1").id,
        synchronization_status: "ready", timeline_access: "fetch", version: "16",
      )
      expect(postgres_server.configure_hash[:configs][:synchronous_standby_names]).to eq("'ANY 1 (#{standby.ubid})'")
    end
  end

  describe "#pg_stat_ch_queue_capacity" do
    {2 => 262_144, 4 => 524_288, 8 => 1_048_576, 16 => 2_097_152}.each do |vcpus, expected|
      it "returns #{expected} for a #{vcpus}-vCPU VM" do
        allow(postgres_server.vm).to receive(:vcpus).and_return(vcpus)
        expect(postgres_server.pg_stat_ch_queue_capacity).to eq(expected)
      end
    end
  end

  describe "#pg_stat_ch_string_area_size" do
    {2 => 64, 4 => 128, 8 => 256, 16 => 512}.each do |vcpus, expected|
      it "returns #{expected} MB for a #{vcpus}-vCPU VM" do
        allow(postgres_server.vm).to receive(:vcpus).and_return(vcpus)
        expect(postgres_server.pg_stat_ch_string_area_size).to eq(expected)
      end
    end
  end

  describe "#check_pulse" do
    let(:session) { {ssh_session: Net::SSH::Connection::Session.allocate, db_connection: DB} }

    def pulse_row
      DB[:postgres_int_metric_monitor].where(postgres_server_id: postgres_server.id).first
    end

    before { allow(Config).to receive(:postgres_cp_metrics_export_enabled).and_return(true) }

    it "records an up reading on the first pulse" do
      expect(postgres_server.check_pulse(session:, previous_pulse: {})[:reading]).to eq("up")
      expect(pulse_row).to include(value: 1)
    end

    it "records a down transition immediately" do
      allow(DB).to receive(:get).and_raise(Sequel::DatabaseConnectionError)
      previous_pulse = {reading: "up", reading_rpt: 7, reading_chg: Time.now - 35}
      expect(postgres_server.check_pulse(session:, previous_pulse:)[:reading]).to eq("down")
      expect(pulse_row).to include(value: 0)
    end

    it "does not write between heartbeats" do
      previous_pulse = {reading: "up", reading_rpt: 5, reading_chg: Time.now - 25}
      postgres_server.check_pulse(session:, previous_pulse:)
      expect(pulse_row).to be_nil
    end

    it "writes a heartbeat on every sixth reading" do
      previous_pulse = {reading: "up", reading_rpt: 6, reading_chg: Time.now - 30}
      postgres_server.check_pulse(session:, previous_pulse:)
      expect(pulse_row).to include(value: 1)
    end

    it "does not write while the kill switch is off" do
      allow(Config).to receive(:postgres_cp_metrics_export_enabled).and_return(false)
      postgres_server.check_pulse(session:, previous_pulse: {})
      expect(pulse_row).to be_nil
    end

    it "returns the pulse and logs when the metric write fails" do
      DB.rename_table(:postgres_int_metric_monitor, :postgres_int_metric_monitor_gone)
      expect(Clog).to receive(:emit).with("postgres cp metric write failed", hash_including(ubids: [postgres_server.ubid])).and_call_original
      expect(postgres_server.check_pulse(session:, previous_pulse: {})[:reading]).to eq("up")
    end
  end

  describe "#init_health_monitor_session" do
    def pulse_row
      DB[:postgres_int_metric_monitor].where(postgres_server_id: postgres_server.id).first
    end

    it "records a down reading and re-raises when the SSH session cannot be opened" do
      allow(Config).to receive(:postgres_cp_metrics_export_enabled).and_return(true)
      expect(postgres_server.vm.sshable).to receive(:start_fresh_session).and_raise(Errno::ECONNREFUSED)
      expect { postgres_server.init_health_monitor_session }.to raise_error(Errno::ECONNREFUSED)
      expect(pulse_row).to include(value: 0)
    end

    it "re-raises the SSH error, not the write error, when the metric write also fails" do
      allow(Config).to receive(:postgres_cp_metrics_export_enabled).and_return(true)
      expect(postgres_server.vm.sshable).to receive(:start_fresh_session).and_raise(Errno::ECONNREFUSED)
      DB.rename_table(:postgres_int_metric_monitor, :postgres_int_metric_monitor_gone)
      expect(Clog).to receive(:emit).with("postgres cp metric write failed", anything).and_call_original
      expect { postgres_server.init_health_monitor_session }.to raise_error(Errno::ECONNREFUSED)
    end

    it "does not write when the session opens" do
      allow(Config).to receive(:postgres_cp_metrics_export_enabled).and_return(true)
      ssh_session = Net::SSH::Connection::Session.allocate
      forward = instance_double(Net::SSH::Service::Forward)
      expect(forward).to receive(:local_socket)
      expect(ssh_session).to receive(:forward).and_return(forward)
      expect(postgres_server.vm.sshable).to receive(:start_fresh_session).and_return(ssh_session)
      expect(postgres_server.init_health_monitor_session[:ssh_session]).to eq(ssh_session)
      expect(pulse_row).to be_nil
    end
  end

  # Both directions, because a single-provider test passes under either constant.
  describe "#billed_storage_bytes" do
    before do
      VmStorageVolume.create(vm_id: vm.id, size_gib: 118, boot: false, disk_index: 1)
    end

    it "reads the disk figure as binary GiB off aws" do
      expect(postgres_server.billed_storage_bytes).to eq(126_701_535_232)
    end

    it "reads the disk figure as decimal GB on aws" do
      postgres_server.resource.location.update(provider: "aws")
      expect(postgres_server.billed_storage_bytes).to eq(118_000_000_000)
    end
  end

  describe "#record_cp_metrics" do
    def recorded
      DB[:postgres_int_metric_monitor]
        .where(postgres_server_id: postgres_server.id)
        .to_h { [it[:metric_name], it[:value]] }
    end

    context "with the export switch on" do
      before { allow(Config).to receive(:postgres_cp_metrics_export_enabled).and_return(true) }

      it "writes an arbitrary metric name and upserts on repeat" do
        postgres_server.record_cp_metrics({"pg_cp_backup_bucket_size_bytes" => 3_000_000_000})
        postgres_server.record_cp_metrics({"pg_cp_backup_bucket_size_bytes" => 4_000_000_000})

        expect(recorded).to eq("pg_cp_backup_bucket_size_bytes" => 4_000_000_000)
      end

      it "writes several metrics together" do
        postgres_server.record_cp_metrics({"pg_cp_backup_bucket_size_bytes" => 9, "pg_cp_billable_backup_storage_bytes" => 4})

        expect(recorded).to eq("pg_cp_backup_bucket_size_bytes" => 9, "pg_cp_billable_backup_storage_bytes" => 4)
      end
    end

    it "writes nothing while the export kill switch is off" do
      postgres_server.record_cp_metrics({"pg_cp_backup_bucket_size_bytes" => 1})
      expect(recorded).to be_empty
    end
  end

  describe ".bulk_record_cp_metrics" do
    let(:other) {
      PostgresServer.create(timeline:, resource:, vm_id: vm.id, version: "16",
        synchronization_status: "ready", timeline_access: "fetch")
    }

    def recorded_for(*servers)
      DB[:postgres_int_metric_monitor]
        .where(postgres_server_id: servers.map(&:id))
        .to_h { [[it[:postgres_server_id], it[:metric_name]], it[:value]] }
    end

    context "with the export switch on" do
      before { allow(Config).to receive(:postgres_cp_metrics_export_enabled).and_return(true) }

      it "writes every server's metrics in one statement and upserts on repeat" do
        PostgresServer.bulk_record_cp_metrics({
          postgres_server.id => {"pg_cp_backup_bucket_size_bytes" => 1, "pg_cp_billable_backup_storage_bytes" => 2},
          other.id => {"pg_cp_backup_bucket_size_bytes" => 3},
        })
        PostgresServer.bulk_record_cp_metrics({other.id => {"pg_cp_backup_bucket_size_bytes" => 9}})

        expect(recorded_for(postgres_server, other)).to eq(
          [postgres_server.id, "pg_cp_backup_bucket_size_bytes"] => 1,
          [postgres_server.id, "pg_cp_billable_backup_storage_bytes"] => 2,
          [other.id, "pg_cp_backup_bucket_size_bytes"] => 9,
        )
      end

      it "writes nothing for a batch with no metrics in it" do
        PostgresServer.bulk_record_cp_metrics({postgres_server.id => {}})
        expect(recorded_for(postgres_server)).to be_empty
      end

      # A failed write only costs the metric; the next wake measures again.
      it "reports a write failure rather than raising" do
        DB.rename_table(:postgres_int_metric_monitor, :postgres_int_metric_monitor_gone)
        expect(Clog).to receive(:emit).with("postgres cp metric write failed",
          hash_including(servers: 1, ubids: [postgres_server.ubid])).and_call_original

        expect { PostgresServer.bulk_record_cp_metrics({postgres_server.id => {"pg_cp_up" => 1}}) }.not_to raise_error
      end
    end

    it "writes nothing while the export kill switch is off" do
      PostgresServer.bulk_record_cp_metrics({postgres_server.id => {"pg_cp_up" => 1}})
      expect(recorded_for(postgres_server)).to be_empty
    end
  end

  describe "#switch_to_new_timeline" do
    # No blob storage skips the wal-g stop, so the switch needs no stubbing.
    it "drops the backup metrics but leaves the pulse alone" do
      [PostgresServer::BACKUP_BUCKET_SIZE_METRIC, PostgresServer::BACKUP_BILLABLE_METRIC, PostgresServer::BACKUP_LSN_METRIC, "pg_cp_up"].each do |name|
        DB[:postgres_int_metric_monitor].insert(
          postgres_server_id: postgres_server.id, metric_name: name, value: 1, observed_at: Time.now,
        )
      end
      postgres_server.resource.update(location_id: Location::HETZNER_HEL1_ID)
      postgres_server.timeline.update(location_id: Location::HETZNER_HEL1_ID)

      expect { postgres_server.switch_to_new_timeline }.to change(postgres_server, :timeline_id)

      expect(DB[:postgres_int_metric_monitor]
        .where(postgres_server_id: postgres_server.id).select_map(:metric_name)).to eq(["pg_cp_up"])
    end
  end

  describe "#after_destroy" do
    it "removes the server's pulse monitor row" do
      DB[:postgres_int_metric_monitor].insert(postgres_server_id: postgres_server.id, metric_name: "pg_cp_up", value: 1, observed_at: Time.now)
      postgres_server.destroy
      expect(DB[:postgres_int_metric_monitor].where(postgres_server_id: postgres_server.id).first).to be_nil
    end
  end

  describe "cross-region S3 access" do
    let(:replica_location) {
      loc = Location.create(name: "us-east-1", project:, display_name: "us-east-1", ui_name: "us-east-1", provider: "aws", visible: true)
      LocationCredentialAws.create_with_id(loc, access_key: "k", secret_key: "s")
      loc
    }
    let(:iam_client) { Aws::IAM::Client.new(stub_responses: true) }
    let(:s3_client) { Aws::S3::Client.new(stub_responses: true) }
    let(:policy_name) { "#{vm.name}-#{timeline.ubid}-xregion-read" }
    let(:policy_arn) { "arn:aws:iam::replica-account:policy/#{policy_name}" }

    def bucket_grants
      policy = JSON.parse(s3_client.api_requests.find { it[:operation_name] == :put_bucket_policy }[:params][:policy])
      policy["Statement"].select { it["Sid"].start_with?("CrossRegionReplicaRead") }.map { it["Condition"]["ArnEquals"]["aws:PrincipalArn"] }
    end

    before do
      location.update(provider: "aws")
      LocationCredentialAws.create_with_id(location, access_key: "k", secret_key: "s")
      resource.update(location_id: replica_location.id)
      vm.update(location_id: replica_location.id)
      AwsInstance.create_with_id(vm, iam_role: "role")
      allow(Aws::IAM::Client).to receive(:new).and_return(iam_client)
      allow(Aws::STS::Client).to receive(:new).and_return(Aws::STS::Client.new(stub_responses: {get_caller_identity: {account: "replica-account"}}))
      allow(Aws::S3::Client).to receive(:new).and_return(s3_client)
    end

    it "creates a read-only policy in the replica's account, attaches it, and grants it on the bucket" do
      expect(Config).to receive(:aws_postgres_iam_access).and_return(true)
      expect(iam_client).to receive(:create_policy).with(policy_name:, policy_document: timeline.download_blob_storage_policy.to_json, tags: Util.aws_tags(policy_name)).and_call_original
      expect(iam_client).to receive(:attach_role_policy).with(role_name: "role", policy_arn:)
      postgres_server.attach_s3_policy_if_needed
      expect(bucket_grants).to eq([["arn:aws:iam::replica-account:role/role"]] * 2)
    end

    it "reuses the policy an earlier attempt created" do
      expect(Config).to receive(:aws_postgres_iam_access).and_return(true)
      iam_client.stub_responses(:create_policy, "EntityAlreadyExists")
      expect(iam_client).to receive(:attach_role_policy).with(role_name: "role", policy_arn:)
      postgres_server.attach_s3_policy_if_needed
      expect(bucket_grants.size).to eq(2)
    end

    it "grants nothing without IAM access" do
      expect(Config).to receive(:aws_postgres_iam_access).and_return(false)
      expect(iam_client).not_to receive(:create_policy)
      postgres_server.attach_s3_policy_if_needed
    end

    it "deletes the policy and drops the bucket grant on detach" do
      expect(iam_client).to receive(:detach_role_policy).with(role_name: "role", policy_arn:).ordered.and_call_original
      expect(iam_client).to receive(:delete_policy).with(policy_arn:).ordered.and_call_original
      postgres_server.detach_s3_policy(timeline)
      expect(bucket_grants).to eq([])
    end

    it "still drops the bucket grant when the policy is already gone" do
      iam_client.stub_responses(:detach_role_policy, "NoSuchEntity")
      iam_client.stub_responses(:delete_policy, "NoSuchEntity")
      postgres_server.detach_s3_policy(timeline)
      expect(bucket_grants).to eq([])
    end

    it "leaves a same-region timeline's policy to die with the role" do
      expect(iam_client).not_to receive(:detach_role_policy)
      postgres_server.detach_s3_policy(create_postgres_timeline(location_id: replica_location.id))
    end

    it "does nothing on detach when the VM has no role" do
      vm.aws_instance.update(iam_role: nil)
      expect(iam_client).not_to receive(:detach_role_policy)
      postgres_server.detach_s3_policy(timeline)
    end

    it "does nothing on detach when the VM never got its instance" do
      vm.aws_instance.destroy
      expect(iam_client).not_to receive(:detach_role_policy)
      postgres_server.reload.detach_s3_policy(timeline)
    end
  end

  describe "cross-region GCS access" do
    let(:replica_location) {
      loc = Location.create(name: "gcp-us-east1", project:, display_name: "gcp-us-east1", ui_name: "gcp-us-east1", provider: "gcp", visible: true)
      LocationCredentialGcp.create_with_id(loc, project_id: "replica-project", service_account_email: "sa@replica-project.iam.gserviceaccount.com", credentials_json: "{}")
      loc
    }
    let(:vm_sa_email) { "vm-sa@replica-project.iam.gserviceaccount.com" }
    let(:member) { "serviceAccount:#{vm_sa_email}" }
    let(:storage_client) { instance_double(Google::Cloud::Storage::Project) }
    let(:bucket) { instance_double(Google::Cloud::Storage::Bucket) }
    let(:policy) { Google::Cloud::Storage::PolicyV3.new("etag", 1, []) }
    let(:bindings) { policy.bindings }

    def object_viewer_members
      bindings.find { it.role == "roles/storage.objectViewer" }.members
    end

    before do
      location.update(provider: "gcp")
      LocationCredentialGcp.create_with_id(location, project_id: "parent-project", service_account_email: "sa@parent-project.iam.gserviceaccount.com", credentials_json: "{}")
      resource.update(location_id: replica_location.id)
      vm.update(location_id: replica_location.id)
      VmGcpResource.create_with_id(vm, location_az_id: LocationAz.create(location_id: replica_location.id, az: "b").id, service_account_email: vm_sa_email)
      allow(Config).to receive(:gcp_postgres_iam_access).and_return(true)
      allow(Google::Auth::ServiceAccountCredentials).to receive(:make_creds).and_return(instance_double(Google::Auth::ServiceAccountCredentials))
      # Only the parent's credential gets a client.
      allow(Google::Cloud::Storage).to receive(:new).with(hash_including(project_id: "parent-project")).and_return(storage_client)
      allow(storage_client).to receive(:bucket).with(timeline.ubid).and_return(bucket)
      allow(bucket).to receive(:policy).with(requested_policy_version: 3).and_return(policy)
    end

    it "grants on the parent's bucket with the parent location's credential" do
      expect(bucket).to receive(:policy=).with(policy)
      postgres_server.attach_s3_policy_if_needed
      expect(object_viewer_members).to eq([member])
    end

    it "joins an existing objectViewer binding" do
      bindings.insert(role: "roles/storage.objectViewer", members: ["serviceAccount:parent@parent-project.iam.gserviceaccount.com"])
      expect(bucket).to receive(:policy=).with(policy)
      postgres_server.attach_s3_policy_if_needed
      expect(object_viewer_members).to contain_exactly("serviceAccount:parent@parent-project.iam.gserviceaccount.com", member)
    end

    it "does not rewrite the policy when the replica is already granted" do
      bindings.insert(role: "roles/storage.objectViewer", members: [member])
      expect(bucket).not_to receive(:policy=)
      postgres_server.attach_s3_policy_if_needed
    end

    it "leaves the timeline's own key to work across regions without IAM access" do
      allow(Config).to receive(:gcp_postgres_iam_access).and_return(false)
      expect(Google::Cloud::Storage).not_to receive(:new)
      postgres_server.attach_s3_policy_if_needed
    end

    it "leaves the timeline's own key to work across regions when the VM has no service account" do
      vm.vm_gcp_resource.update(service_account_email: nil)
      expect(Google::Cloud::Storage).not_to receive(:new)
      postgres_server.attach_s3_policy_if_needed
    end

    it "removes the replica's grant from the parent's bucket" do
      bindings.insert(role: "roles/storage.objectViewer", members: ["serviceAccount:other@parent-project.iam.gserviceaccount.com", member])
      expect(bucket).to receive(:policy=).with(policy)
      postgres_server.detach_s3_policy(timeline)
      expect(object_viewer_members).to eq(["serviceAccount:other@parent-project.iam.gserviceaccount.com"])
    end

    it "drops the binding when the replica was its last member" do
      bindings.insert(role: "roles/storage.objectViewer", members: [member])
      expect(bucket).to receive(:policy=).with(policy)
      postgres_server.detach_s3_policy(timeline)
      expect(bindings.to_a).to be_empty
    end

    it "leaves grants in other roles alone" do
      bindings.insert(role: "roles/storage.objectAdmin", members: [member])
      expect(bucket).not_to receive(:policy=)
      postgres_server.detach_s3_policy(timeline)
    end

    it "does not detach when the parent's bucket is gone" do
      allow(storage_client).to receive(:bucket).with(timeline.ubid).and_return(nil)
      expect(bucket).not_to receive(:policy)
      postgres_server.detach_s3_policy(timeline)
    end

    it "does not detach when the VM has no service account" do
      vm.vm_gcp_resource.update(service_account_email: nil)
      expect(Google::Cloud::Storage).not_to receive(:new)
      postgres_server.detach_s3_policy(timeline)
    end

    it "does not detach when the VM never got its GCP resource" do
      vm.vm_gcp_resource.destroy
      vm.reload
      expect(Google::Cloud::Storage).not_to receive(:new)
      postgres_server.detach_s3_policy(timeline)
    end
  end

  describe "#configure_hash vercel integration" do
    it "carries the pamjwt config when configured" do
      allow(Config).to receive_messages(vercel_jwt_issuer: "https://issuer.example", vercel_jwt_jwks_url: "https://issuer.example/jwks.json")
      resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_integration", "value" => "vercel"}]))
      expect(postgres_server.configure_hash[:pamjwt_config]).to eq([{
        "issuer" => "https://issuer.example",
        "jwks_url" => "https://issuer.example/jwks.json",
        "algs" => ["RS256"],
        "audience" => resource.id,
      }])
    end

    it "omits it when the pamjwt config is unavailable" do
      resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_integration", "value" => "vercel"}]))
      expect(postgres_server.configure_hash).not_to have_key(:pamjwt_config)
    end
  end
end
