# frozen_string_literal: true

require "uri"
require "open3"
require_relative "../../../prog/postgres/spec_helper"

RSpec.describe Prog::Postgres::PostgresServerNexus::PrependMethods do # rubocop:disable RSpec/SpecFilePathFormat
  subject(:nx) { Prog::Postgres::PostgresServerNexus.new(st) }

  let(:project) { Project.create(name: "test-project") }
  let(:postgres_resource) { create_postgres_resource(project:, location_id:) }
  let(:postgres_timeline) { create_postgres_timeline(location_id:) }
  let(:postgres_server) { create_postgres_server(resource: postgres_resource, timeline: postgres_timeline) }
  let(:st) { postgres_server.strand }
  let(:server) { nx.postgres_server }
  let(:sshable) { server.vm.sshable }
  let(:service_project) { Project.create(name: "postgres-service-project") }
  let(:location_id) { Location::HETZNER_FSN1_ID }

  before do
    allow(Config).to receive(:postgres_service_project_id).and_return(service_project.id)
  end

  describe "network-backed storage" do
    let(:gp3) { PostgresResource.build_storage_configuration("gp3", 4096, 16_000, 500, cache: "bcache", vm_size: "m8gd.large") }
    let(:jolt) { PostgresResource.build_storage_configuration("gp3", 4096, 16_000, 500, cache: "jolt", vm_size: "m8gd.large") }

    # Network storage lays out the local disks of an AWS size.
    before { postgres_resource.update(target_vm_size: "m8gd.large") }

    def attach_jolt_volume
      postgres_resource.update(target_storage_configuration: jolt)
      nv = NetworkVolume.create(location_id: server.vm.location_id, size_gib: 4096, storage_configuration_id: jolt["id"], storage_configuration_volume: "data-0")
      server.vm.vm_storage_volumes_dataset.exclude(boot: true).update(network_volume_id: nv.id)
      server.vm.associations.delete(:vm_storage_volumes)
      nv
    end

    # Mounting follows the server's own volumes rather than the resource's target.
    def attach_network_volume
      nv = NetworkVolume.create(location_id: server.vm.location_id, size_gib: 4096)
      server.vm.vm_storage_volumes_dataset.exclude(boot: true).update(network_volume_id: nv.id)
      server.vm.associations.delete(:vm_storage_volumes)
    end

    describe ".storage_volumes" do
      it "leaves a local request alone" do
        volumes = Prog::Postgres::PostgresServerNexus.storage_volumes(postgres_resource)

        expect(volumes.length).to eq 2
        expect(volumes.last).not_to include(:network_volume_type)
        expect(volumes.last[:size_gib]).to eq postgres_resource.target_storage_size_gib
      end

      it "puts the network volume request on the data volume" do
        postgres_resource.update(target_storage_configuration: gp3)
        volumes = Prog::Postgres::PostgresServerNexus.storage_volumes(postgres_resource)

        expect(volumes.first).not_to include(:network_volume_type)
        expect(volumes.last).to include(
          size_gib: 4096, network_volume_type: "gp3",
          provisioned_iops: 16_000, provisioned_throughput_mibps: 500,
          storage_configuration_id: gp3["id"], storage_configuration_volume: "data-0",
        )
      end

      it "requests every striped volume in slot order, each with its share" do
        striped = PostgresResource.build_storage_configuration("gp3", 4096, 16_000, 500, cache: "jolt", vm_size: "m8gd.large", stripes: 4)
        postgres_resource.update(target_storage_configuration: striped)
        volumes = Prog::Postgres::PostgresServerNexus.storage_volumes(postgres_resource)

        expect(volumes.length).to eq 5
        expect(volumes.drop(1).map { it.slice(:size_gib, :provisioned_iops, :provisioned_throughput_mibps, :storage_configuration_volume) }).to eq(
          %w[data-0 data-1 data-2 data-3].map { {size_gib: 1024, provisioned_iops: 4000, provisioned_throughput_mibps: 125, storage_configuration_volume: it} },
        )
      end
    end

    describe "#data_mount_options" do
      it "adds nofail so fstab does not block boot on an unassembled cache" do
        attach_network_volume
        expect(nx.data_mount_options).to eq("defaults,noatime,nofail")
      end

      it "ties the mount to the unit that creates the jolt device" do
        attach_jolt_volume
        expect(nx.data_mount_options).to eq("defaults,noatime,nofail,x-systemd.requires=ubicloud-jolt.service")
      end

      it "leaves local storage with upstream's options" do
        expect(nx.data_mount_options).to eq("defaults,noatime")
      end
    end

    describe "#setup_bcache" do
      it "moves strands persisted at the old label to setup_cache" do
        expect { nx.setup_bcache }.to hop("setup_cache")
      end
    end

    describe "#mount_data_disk" do
      it "diverts to cache assembly when a network volume holds the data" do
        attach_network_volume
        expect { nx.mount_data_disk }.to hop("setup_cache")
      end

      it "runs upstream for local storage" do
        expect(sshable).to receive(:d_check).with("format_disk").and_return("NotStarted")
        expect(server).to receive(:storage_device_paths).and_return(["/dev/nvme1n1"]).at_least(:once)
        expect(sshable).to receive(:d_run).with("format_disk", "sudo", "mkfs", "--type", "ext4", "/dev/nvme1n1")
        expect { nx.mount_data_disk }.to nap(5)
      end

      it "runs upstream for a local server while the resource moves to a network volume" do
        postgres_resource.update(target_storage_configuration: gp3)
        expect(sshable).to receive(:d_check).with("format_disk").and_return("NotStarted")
        data_device = server.vm.vm_storage_volumes.find { !it.boot }.device_path
        expect(sshable).to receive(:d_run).with("format_disk", "sudo", "mkfs", "--type", "ext4", data_device)
        expect { nx.mount_data_disk }.to nap(5)
      end
    end

    describe "#setup_cache with jolt" do
      let(:aws_location) {
        Location.create(name: "us-west-2", provider: "aws", project_id: project.id,
          display_name: "aws-us-west-2", ui_name: "aws-us-west-2", visible: true)
      }

      before do
        volume = attach_jolt_volume
        AwsVolume.create_with_id(volume, volume_type: "gp3", provisioned_iops: 16_000)
        server.vm.update(location_id: aws_location.id)
        volume.update(location_id: aws_location.id, provider_id: "vol-0abc123")
      end

      it "runs the assembler over the network volume and the instance store" do
        expect(sshable).to receive(:d_check).with("setup_jolt").and_return("NotStarted")
        expect(sshable).to receive(:d_run).with(
          "setup_jolt", "sudo", "postgres/bin/setup-jolt",
          "/dev/disk/by-id/nvme-Amazon_EC2_NVMe_Instance_Storage*", "unordered_writeback", "32",
          "/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_vol0abc123",
        )
        expect { nx.setup_cache }.to nap(5)
      end

      it "passes striped volumes in slot order, whatever their disk order" do
        striped = PostgresResource.build_storage_configuration("gp3", 4096, 16_000, 500, cache: "jolt", vm_size: "m8gd.large", stripes: 4)
        postgres_resource.update(target_storage_configuration: striped)
        first = server.vm.vm_storage_volumes_dataset.exclude(boot: true).first.network_volume
        first.update(storage_configuration_id: striped["id"], storage_configuration_volume: "data-3")
        {2 => "data-2", 3 => "data-1", 4 => "data-0"}.each do |disk_index, slot|
          nv = NetworkVolume.create(location_id: aws_location.id, size_gib: 1024, storage_configuration_id: striped["id"], storage_configuration_volume: slot, provider_id: "vol-0#{slot.delete("-")}")
          AwsVolume.create_with_id(nv, volume_type: "gp3")
          VmStorageVolume.create(vm_id: server.vm.id, boot: false, size_gib: 1024, disk_index:, network_volume_id: nv.id)
        end
        server.vm.associations.delete(:vm_storage_volumes)

        expect(sshable).to receive(:d_check).with("setup_jolt").and_return("NotStarted")
        expect(sshable).to receive(:d_run).with(
          "setup_jolt", "sudo", "postgres/bin/setup-jolt",
          "/dev/disk/by-id/nvme-Amazon_EC2_NVMe_Instance_Storage*", "unordered_writeback", "32",
          "/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_vol0data0",
          "/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_vol0data1",
          "/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_vol0data2",
          "/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_vol0abc123",
        )
        expect { nx.setup_cache }.to nap(5)
      end

      it "waits while the assembler is still running" do
        expect(sshable).to receive(:d_check).with("setup_jolt").and_return("InProgress")
        expect(sshable).not_to receive(:d_run)
        expect { nx.setup_cache }.to nap(5)
      end

      it "formats the mapped device" do
        expect(sshable).to receive(:d_check).with("setup_jolt").and_return("Succeeded")
        expect(sshable).to receive(:d_check).with("format_disk").and_return("NotStarted")
        expect(sshable).to receive(:d_run).with("format_disk", "sudo", "mkfs", "--type", "ext4", "/dev/mapper/jolt-dat")
        expect { nx.setup_cache }.to nap(5)
      end

      it "waits while the format is still running" do
        expect(sshable).to receive(:d_check).with("setup_jolt").and_return("Succeeded")
        expect(sshable).to receive(:d_check).with("format_disk").and_return("InProgress")
        expect(sshable).not_to receive(:d_run)
        expect { nx.setup_cache }.to nap(5)
      end

      it "mounts the mapped device by path, records the WAL filesystem size, and moves on" do
        expect(sshable).to receive(:d_check).with("setup_jolt").and_return("Succeeded")
        expect(sshable).to receive(:d_check).with("format_disk").and_return("Succeeded")
        expect(sshable).to receive(:_cmd).with("sudo postgres/bin/mount-dat-by-path /dev/mapper/jolt-dat 838860 defaults,noatime,nofail,x-systemd.requires\\=ubicloud-jolt.service")
        expect(sshable).to receive(:_cmd).with("findmnt -bno SIZE /wal").and_return((64 * 1024**3).to_s)

        expect { nx.setup_cache }.to hop("run_init_script")
        expect(nx.strand.stack.first["wal_mount_size_gib"]).to eq 64
      end
    end

    describe "#setup_cache with bcache" do
      let(:network_volume) {
        NetworkVolume.create(location_id: server.vm.location_id, size_gib: 4096).tap {
          AwsVolume.create_with_id(it, volume_type: "gp3", provisioned_iops: 16_000)
        }
      }

      # Provider device-path dispatch requires an AWS location.
      let(:aws_location) {
        Location.create(name: "us-west-2", provider: "aws", project_id: project.id,
          display_name: "aws-us-west-2", ui_name: "aws-us-west-2", visible: true)
      }

      before do
        postgres_resource.update(target_storage_configuration: gp3)
        server.vm.update(location_id: aws_location.id)
        network_volume.update(location_id: aws_location.id, provider_id: "vol-0abc123")
        server.vm.vm_storage_volumes_dataset.exclude(boot: true).update(network_volume_id: network_volume.id)
      end

      it "runs the assembler over the network volume and the instance store" do
        expect(sshable).to receive(:d_check).with("setup_bcache").and_return("NotStarted")
        expect(sshable).to receive(:d_run).with(
          "setup_bcache", "sudo", "postgres/bin/setup-bcache",
          "/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_vol0abc123",
          "/dev/disk/by-id/nvme-Amazon_EC2_NVMe_Instance_Storage*",
        )
        expect { nx.setup_cache }.to nap(5)
      end

      it "formats the assembled cache device" do
        expect(sshable).to receive(:d_check).with("setup_bcache").and_return("Succeeded")
        expect(sshable).to receive(:d_check).with("format_disk").and_return("NotStarted")
        expect(sshable).to receive(:d_run).with("format_disk", "sudo", "mkfs", "--type", "ext4", "/dev/bcache0")
        expect { nx.setup_cache }.to nap(5)
      end

      it "waits while the assembler is still running" do
        expect(sshable).to receive(:d_check).with("setup_bcache").and_return("InProgress")
        expect(sshable).not_to receive(:d_run)
        expect { nx.setup_cache }.to nap(5)
      end

      it "waits while the format is still running" do
        expect(sshable).to receive(:d_check).with("setup_bcache").and_return("Succeeded")
        expect(sshable).to receive(:d_check).with("format_disk").and_return("InProgress")
        expect(sshable).not_to receive(:d_run)
        expect { nx.setup_cache }.to nap(5)
      end

      it "mounts the cache device, records the WAL filesystem size, and moves on" do
        expect(sshable).to receive(:d_check).with("setup_bcache").and_return("Succeeded")
        expect(sshable).to receive(:d_check).with("format_disk").and_return("Succeeded")
        expect(sshable).to receive(:_cmd).with("sudo tune2fs /dev/bcache0 -r 838860")
        expect(sshable).to receive(:_cmd).with("sudo mkdir -p /dat")
        expect(sshable).to receive(:_cmd).with("sudo blkid -s UUID -o value /dev/bcache0").and_return("11111111-2222-3333-4444-555555555555\n")
        expect(sshable).to receive(:_cmd).with("sudo common/bin/add_to_fstab UUID=11111111-2222-3333-4444-555555555555 /dat ext4 defaults,noatime,nofail 0 0")
        expect(sshable).to receive(:_cmd).with("mountpoint -q /dat || sudo mount /dat")
        expect(sshable).to receive(:_cmd).with("findmnt -bno SIZE /wal").and_return((64 * 1024**3).to_s)

        expect { nx.setup_cache }.to hop("run_init_script")
        expect(nx.strand.stack.first["wal_mount_size_gib"]).to eq 64
      end
    end
  end

  describe "#setup_otel_collector" do
    it "writes otel config, enables and reloads otelcol-contrib, then hops to bootstrap_rhizome" do
      OtelOtlpDestination.create_with_id(postgres_server.resource.location, otlp_data_endpoint: "https://otel.example.com:4317", otlp_arrow_endpoint: "https://otel.example.com:4317", logs_endpoint: "https://otel.example.com:4317", metrics_endpoint: "https://otel.example.com:4317", auth_audience: "https://otel.example.com:4317")
      expect(sshable).to receive(:write_file).with("/home/otelcol/otel-config-override.yaml", anything, user: "otelcol")
      expect(sshable).to receive(:write_file).with("/home/otelcol/otel-config.yaml", anything, user: "otelcol")
      expect(sshable).to receive(:write_file).with("/var/lib/node_exporter/vm_sku.prom", include("node_memory_sku_total_bytes"))
      expect(sshable).to receive(:_cmd).with("sudo systemctl enable --now otelcol-contrib")
      expect(sshable).to receive(:_cmd).with("sudo systemctl reload otelcol-contrib || sudo systemctl restart otelcol-contrib")
      expect { nx.setup_otel_collector }.to hop("bootstrap_rhizome")
    end
  end

  describe "#setup_override_metrics" do
    let(:pgbouncer_metrics) { false }
    let(:jolt_metrics) { false }

    before do
      server.vm.update(vcpus: 4)
      expect(sshable).to receive(:write_file).with("/etc/systemd/system/pg-write-availability.service", include("User=ubi_monitoring", "collect-pg-write-availability"))
      expect(sshable).to receive(:write_file).with("/etc/systemd/system/pg-write-availability.timer", include("OnUnitActiveSec"))
      expect(sshable).to receive(:write_file).with("/etc/systemd/system/pgbouncer-metrics.service", include("User=ubi_monitoring", "AmbientCapabilities=CAP_DAC_READ_SEARCH", "TimeoutStartSec=15s", "collect-pgbouncer-metrics 2\n"))
      expect(sshable).to receive(:write_file).with("/etc/systemd/system/pgbouncer-metrics.timer", include("OnUnitActiveSec=30s"))
      expect(sshable).to receive(:write_file).with("/etc/systemd/system/jolt-metrics.service", include("StateDirectory=jolt-metrics", "jolt-status-prom jolt-dat > /var/lib/jolt-metrics/jolt.prom && mv -fT /var/lib/jolt-metrics/jolt.prom /var/lib/node_exporter/jolt.prom"))
      expect(sshable).to receive(:write_file).with("/etc/systemd/system/jolt-metrics.timer", include("OnUnitActiveSec=30s"))
      expect(sshable).to receive(:write_file).with("/etc/systemd/system/pg-sample@.service", include("User=ubi_monitoring", "Group=otelcol", "StateDirectory=pg-samples/%i", "statement_timeout=3000", "pg-sample %i"))
      expect(sshable).to receive(:write_file).with("/etc/systemd/system/pg-sample@.timer", include("OnUnitActiveSec=30s"))
      expect(sshable).to receive(:_cmd).with("sudo mkdir -p /etc/systemd/system/pg-sample@pg_advisor.timer.d /etc/systemd/system/pg-sample@pg_advisor.service.d").ordered
      expect(sshable).to receive(:write_file).with("/etc/systemd/system/pg-sample@pg_advisor.timer.d/override.conf", "[Timer]\nOnUnitActiveSec=\nOnBootSec=30s\nOnUnitActiveSec=1h\n").ordered
      expect(sshable).to receive(:write_file).with("/etc/systemd/system/pg-sample@pg_advisor.service.d/override.conf", <<~SERVICE).ordered
        [Service]
        Environment="PGOPTIONS=-c statement_timeout=10000 -c lock_timeout=2000 -c default_transaction_read_only=on -c search_path=pg_catalog -c DateStyle=ISO -c TimeZone=UTC"
        Environment="PGCONNECT_TIMEOUT=10"
        TimeoutStartSec=10min
      SERVICE
      expect(sshable).to receive(:_cmd).with("sudo systemctl daemon-reload").ordered
      expect(sshable).to receive(:_cmd).with("sudo systemctl enable --now pg-write-availability.timer")
      if pgbouncer_metrics
        expect(sshable).to receive(:_cmd).with("sudo systemctl enable --now pgbouncer-metrics.timer").ordered
      else
        expect(sshable).to receive(:_cmd).with("sudo systemctl disable --now pgbouncer-metrics.timer").ordered
        expect(sshable).to receive(:_cmd).with("sudo systemctl stop pgbouncer-metrics.service").ordered
        expect(sshable).to receive(:_cmd).with("sudo rm -f /var/lib/node_exporter/pgbouncer.prom").ordered
      end
      if jolt_metrics
        expect(sshable).to receive(:_cmd).with("sudo systemctl enable --now jolt-metrics.timer").ordered
      else
        expect(sshable).to receive(:_cmd).with("sudo systemctl disable --now jolt-metrics.timer").ordered
        expect(sshable).to receive(:_cmd).with("sudo systemctl stop jolt-metrics.service").ordered
        expect(sshable).to receive(:_cmd).with("sudo rm -f /var/lib/node_exporter/jolt.prom").ordered
      end
    end

    def expect_sampling_off(sample)
      expect(sshable).to receive(:_cmd).with("sudo systemctl disable --now pg-sample@#{sample}.timer").ordered
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop pg-sample@#{sample}.service").ordered
      expect(sshable).to receive(:_cmd).with("sudo rm -f /var/lib/node_exporter/pg_sample_#{sample}.prom").ordered
    end

    def expect_sampling_on(sample)
      expect(sshable).to receive(:_cmd).with("sudo systemctl enable --now pg-sample@#{sample}.timer")
    end

    def enable_sampling(otlp_export: true, blocking: true, advisor: true)
      allow(Config).to receive_messages(postgres_otel_otlp_export_enabled: otlp_export, postgres_pg_blocking_sampling_enabled: blocking, postgres_pg_advisor_sampling_enabled: advisor)
    end

    def tag(*keys)
      postgres_resource.update(tags: Sequel.pg_jsonb(keys.map { {"key" => it, "value" => "true"} }))
    end

    it "writes the probe and sample units, enables the write-availability timer, and keeps sampling off" do
      enable_sampling(blocking: false, advisor: false)
      tag("chc_postgres_blocking_queries_enabled", "chc_postgres_performance_advisor_enabled")
      expect_sampling_off("pg_blocking")
      expect_sampling_off("pg_advisor")
      nx.setup_override_metrics
    end

    it "keeps sampling off without OTLP export" do
      enable_sampling(otlp_export: false)
      tag("chc_postgres_blocking_queries_enabled", "chc_postgres_performance_advisor_enabled")
      expect_sampling_off("pg_blocking")
      expect_sampling_off("pg_advisor")
      nx.setup_override_metrics
    end

    it "keeps sampling off when the instance has opted in to neither" do
      enable_sampling
      expect_sampling_off("pg_blocking")
      expect_sampling_off("pg_advisor")
      nx.setup_override_metrics
    end

    it "enables the pg_blocking sample timer when sampling is enabled and the instance opted in" do
      enable_sampling
      tag("chc_postgres_blocking_queries_enabled")
      expect_sampling_on("pg_blocking")
      expect_sampling_off("pg_advisor")
      nx.setup_override_metrics
    end

    it "enables the pg_advisor sample timer when sampling is enabled and the instance has the advisor tag" do
      enable_sampling
      tag("chc_postgres_performance_advisor_enabled")
      expect_sampling_off("pg_blocking")
      expect_sampling_on("pg_advisor")
      nx.setup_override_metrics
    end

    it "keeps pg_advisor sampling off while only pg_blocking sampling is enabled" do
      enable_sampling(advisor: false)
      tag("chc_postgres_blocking_queries_enabled", "chc_postgres_performance_advisor_enabled")
      expect_sampling_on("pg_blocking")
      expect_sampling_off("pg_advisor")
      nx.setup_override_metrics
    end

    it "enables only the pg_blocking sample timer on a read replica" do
      enable_sampling
      tag("chc_postgres_blocking_queries_enabled", "chc_postgres_performance_advisor_enabled")
      postgres_resource.update(parent_id: create_postgres_resource(project:, location_id:).id)
      expect_sampling_on("pg_blocking")
      expect_sampling_off("pg_advisor")
      nx.setup_override_metrics
    end

    it "keeps pgbouncer metrics off when the instance opted in but the environment switch is off" do
      tag("chc_postgres_pgbouncer_metrics_enabled")
      expect_sampling_off("pg_blocking")
      expect_sampling_off("pg_advisor")
      nx.setup_override_metrics
    end

    it "keeps pgbouncer metrics off when the environment switch is on but the instance has not opted in" do
      allow(Config).to receive(:postgres_pgbouncer_metrics_enabled).and_return(true)
      expect_sampling_off("pg_blocking")
      expect_sampling_off("pg_advisor")
      nx.setup_override_metrics
    end

    describe "with pgbouncer metrics on" do
      let(:pgbouncer_metrics) { true }

      it "enables the pgbouncer metrics timer when the switch is on and the instance opted in" do
        allow(Config).to receive(:postgres_pgbouncer_metrics_enabled).and_return(true)
        tag("chc_postgres_pgbouncer_metrics_enabled")
        expect_sampling_off("pg_blocking")
        expect_sampling_off("pg_advisor")
        nx.setup_override_metrics
      end
    end

    describe "on a jolt-cached server" do
      let(:jolt_metrics) { true }

      it "enables the jolt status export" do
        postgres_resource.update(target_vm_size: "m8gd.large")
        jolt = PostgresResource.build_storage_configuration("gp3", 4096, 16_000, 500, cache: "jolt", vm_size: "m8gd.large")
        postgres_resource.update(target_storage_configuration: jolt)
        nv = NetworkVolume.create(location_id: server.vm.location_id, size_gib: 4096, storage_configuration_id: jolt["id"], storage_configuration_volume: "data-0")
        server.vm.vm_storage_volumes_dataset.exclude(boot: true).update(network_volume_id: nv.id)
        server.vm.associations.delete(:vm_storage_volumes)
        expect_sampling_off("pg_blocking")
        expect_sampling_off("pg_advisor")
        nx.setup_override_metrics
      end
    end
  end

  describe "#setup_otel" do
    before do
      allow(sshable).to receive(:write_file).with("/home/otelcol/otel-config.yaml", anything, user: "otelcol")
      allow(sshable).to receive(:write_file).with("/var/lib/node_exporter/vm_sku.prom", include("node_memory_sku_total_bytes"))
    end

    it "writes the SKU memory as a node exporter prom file" do
      OtelOtlpDestination.create_with_id(postgres_server.resource.location, otlp_data_endpoint: "https://otel.example.com:4317", otlp_arrow_endpoint: "https://otel.example.com:4317", logs_endpoint: "https://otel.example.com:4317", metrics_endpoint: "https://otel.example.com:4317", auth_audience: "https://otel.example.com:4317")
      expect(sshable).to receive(:write_file).with("/home/otelcol/otel-config-override.yaml", anything, user: "otelcol")
      expect(sshable).to receive(:write_file).with(
        "/var/lib/node_exporter/vm_sku.prom",
        match(/node_memory_sku_total_bytes #{postgres_server.sku_memory_bytes}/),
      )

      nx.setup_otel
    end

    it "writes otelcol config with metadata and export endpoint" do
      OtelOtlpDestination.create_with_id(postgres_server.resource.location, otlp_data_endpoint: "https://otel.example.com:4317", otlp_arrow_endpoint: "https://otel.example.com:4317", logs_endpoint: "https://otel.example.com:4317", metrics_endpoint: "https://otel.example.com:4317", auth_audience: "https://otel.example.com:4317")

      expect(sshable).to receive(:write_file).with("/home/otelcol/otel-config-override.yaml", anything, user: "otelcol") do |_, content, _|
        expect(content).to include("exporters:")
        expect(content).to include("endpoint: https://otel.example.com:4317")
        expect(content).to include("processors:")
        expect(content).to include("ubi.postgres_server_ubid")
        expect(content).to include("ubi.postgres_resource_ubid")
        expect(content).to include("ubi.postgres_resource_uuid")
        expect(content).to include("ubi.postgres_server_role")
        expect(content).to include("ubi.postgres_resource_read_replica_type")
        expect(content).to include("ubi.postgres_resource_ha_type")
        expect(content).to include("ubi.postgres_resource_target_standby_count")
        expect(content).to include("ubi.postgres_resource_target_server_count")
      end

      nx.setup_otel
    end

    it "stamps read_replica_type=regional for a read replica" do
      postgres_resource.update(parent_id: create_postgres_resource(project:, location_id:).id)
      OtelOtlpDestination.create_with_id(postgres_server.resource.location, otlp_data_endpoint: "https://otel.example.com:4317", otlp_arrow_endpoint: "https://otel.example.com:4317", logs_endpoint: "https://otel.example.com:4317", metrics_endpoint: "https://otel.example.com:4317", auth_audience: "https://otel.example.com:4317")
      expect(sshable).to receive(:write_file).with("/home/otelcol/otel-config-override.yaml", anything, user: "otelcol") do |_, content, _|
        expect(content).to include("ubi.postgres_resource_read_replica_type")
        expect(content).to include("value: 'regional'")
      end

      nx.setup_otel
    end

    it "writes otelcol config with empty endpoint when not configured" do
      expect(sshable).to receive(:write_file).with("/home/otelcol/otel-config-override.yaml", anything, user: "otelcol") do |_, content, _|
        expect(content).to include("exporters:")
        expect(content).to include("endpoint:")
        expect(content).to include("processors:")
        expect(content).to include("ubi.postgres_server_ubid")
        expect(content).to include("ubi.postgres_resource_ubid")
        expect(content).to include("ubi.postgres_resource_uuid")
        expect(content).to include("ubi.postgres_resource_ha_type")
        expect(content).to include("ubi.postgres_resource_target_standby_count")
        expect(content).to include("ubi.postgres_resource_target_server_count")
      end

      nx.setup_otel
    end

    it "writes otelcol config with dynamic tag attributes" do
      OtelOtlpDestination.create_with_id(postgres_server.resource.location, otlp_data_endpoint: "https://otel.example.com:4317", otlp_arrow_endpoint: "https://otel.example.com:4317", logs_endpoint: "https://otel.example.com:4317", metrics_endpoint: "https://otel.example.com:4317", auth_audience: "https://otel.example.com:4317")

      postgres_server.resource.update(tags: [
        {"key" => "chc_environment", "value" => "production"},
        {"key" => "chc_team.name", "value" => "backend"},
        {"key" => "chc_region-id", "value" => "us-west-2"},
        {"key" => "owner", "value" => "should-be-filtered"},
      ])

      expect(sshable).to receive(:write_file).with("/home/otelcol/otel-config-override.yaml", anything, user: "otelcol") do |_, content, _|
        expect(content).to include("ubi.postgres_resource_tags_label_chc_environment")
        expect(content).to include("value: 'production'")
        expect(content).to include("ubi.postgres_resource_tags_label_chc_team_name")
        expect(content).to include("value: 'backend'")
        expect(content).to include("ubi.postgres_resource_tags_label_chc_region_id")
        expect(content).to include("value: 'us-west-2'")
        expect(content).not_to include("ubi.postgres_resource_tags_label_chc_team.name")
        expect(content).not_to include("ubi.postgres_resource_tags_label_chc_region-id")
        expect(content).not_to include("ubi.postgres_resource_tags_label_owner")
        expect(content).not_to include("should-be-filtered")

        parsed = YAML.safe_load(content)
        attrs = parsed.dig("processors", "resource/ubiMetadata", "attributes")
        tag_keys = attrs.map { |a| a["key"] }
        expect(tag_keys).to include("ubi.postgres_resource_tags_label_chc_environment")
        expect(tag_keys).to include("ubi.postgres_resource_tags_label_chc_team_name")
        expect(tag_keys).to include("ubi.postgres_resource_tags_label_chc_region_id")
        expect(tag_keys).not_to include("ubi.postgres_resource_tags_label_owner")
      end

      nx.setup_otel
    end

    context "with OIDC authentication enabled" do
      let(:oidc_provider) {
        OidcProvider.create(
          display_name: "test-provider",
          url: "https://test-auth.example.com/",
          authorization_endpoint: "/authorize",
          token_endpoint: "/oauth/token",
          userinfo_endpoint: "/userinfo",
          jwks_uri: "https://test-auth.example.com/.well-known/jwks.json",
          client_id: "test-client-id",
          client_secret: "test-client-secret",
        )
      }

      before do
        allow(Config).to receive(:postgres_otel_otlp_export_jwt_oidc_provider_id).and_return(oidc_provider.id)
      end

      it "includes auth configuration in otel config" do
        OtelOtlpDestination.create_with_id(postgres_server.resource.location, otlp_data_endpoint: "https://otel.example.com:4317", otlp_arrow_endpoint: "https://otel.example.com:4317", logs_endpoint: "https://otel.example.com:4317", metrics_endpoint: "https://otel.example.com:4317", auth_audience: "https://otel.example.com:4317")

        expect(sshable).to receive(:write_file).with("/home/otelcol/otel-config-override.yaml", anything, user: "otelcol") do |_, content, _|
          expect(content).to include("auth:")
          expect(content).to include("authenticator: bearertokenauth/otlp-export")
        end
        expect(nx).to receive(:write_otel_token)

        nx.setup_otel
      end

      it "includes standby role in otel config for non-representative server" do
        server
        standby = create_postgres_server(resource: postgres_resource, timeline: postgres_timeline, is_representative: false)
        standby_nx = Prog::Postgres::PostgresServerNexus.new(standby.strand)
        standby_sshable = standby_nx.postgres_server.vm.sshable
        OtelOtlpDestination.create_with_id(postgres_server.resource.location, otlp_data_endpoint: "https://otel.example.com:4317", otlp_arrow_endpoint: "https://otel.example.com:4317", logs_endpoint: "https://otel.example.com:4317", metrics_endpoint: "https://otel.example.com:4317", auth_audience: "https://otel.example.com:4317")

        expect(standby_sshable).to receive(:write_file).with("/home/otelcol/otel-config-override.yaml", anything, user: "otelcol") do |_, content, _|
          expect(content).to include("value: 'standby'")
        end
        expect(standby_sshable).to receive(:write_file).with("/home/otelcol/otel-config.yaml", anything, user: "otelcol")
        expect(standby_sshable).to receive(:write_file).with("/var/lib/node_exporter/vm_sku.prom", include("node_memory_sku_total_bytes"))
        expect(standby_nx).to receive(:write_otel_token)

        standby_nx.setup_otel
      end

      it "always calls write_otel_token" do
        OtelOtlpDestination.create_with_id(postgres_server.resource.location, otlp_data_endpoint: "https://otel.example.com:4317", otlp_arrow_endpoint: "https://otel.example.com:4317", logs_endpoint: "https://otel.example.com:4317", metrics_endpoint: "https://otel.example.com:4317", auth_audience: "https://otel.example.com:4317")

        expect(sshable).to receive(:write_file).with("/home/otelcol/otel-config-override.yaml", anything, user: "otelcol")
        expect(nx).to receive(:write_otel_token)

        nx.setup_otel
      end

      it "does not include auth configuration when OIDC provider is not configured" do
        allow(Config).to receive(:postgres_otel_otlp_export_jwt_oidc_provider_id).and_return(nil)
        OtelOtlpDestination.create_with_id(postgres_server.resource.location, otlp_data_endpoint: "https://otel.example.com:4317", otlp_arrow_endpoint: "https://otel.example.com:4317", logs_endpoint: "https://otel.example.com:4317", metrics_endpoint: "https://otel.example.com:4317", auth_audience: "https://otel.example.com:4317")

        expect(sshable).to receive(:write_file).with("/home/otelcol/otel-config-override.yaml", anything, user: "otelcol") do |_, content, _|
          expect(content).not_to include("auth:")
          expect(content).not_to include("authenticator: bearertokenauth/otlp-export")
        end

        nx.setup_otel
      end
    end

    it "ships pg sample files through the node logs pipeline when pg_blocking sampling is enabled" do
      expect(Config).to receive(:postgres_pg_blocking_sampling_enabled).and_return(true)
      OtelOtlpDestination.create_with_id(postgres_server.resource.location, otlp_data_endpoint: "https://otel.example.com:4317", otlp_arrow_endpoint: "https://otel.example.com:4317", logs_endpoint: "https://otel.example.com:4317", metrics_endpoint: "https://otel.example.com:4317", auth_audience: "https://otel.example.com:4317")

      expect(sshable).to receive(:write_file).with("/home/otelcol/otel-config-override.yaml", anything, user: "otelcol") do |_, content, _|
        config = YAML.safe_load(content)
        receiver = config.dig("receivers", "filelog/pg_samples")
        expect(receiver["include"]).to eq(["/var/lib/pg-samples/*/*.json"])
        expect(receiver["retry_on_failure"]).to eq("enabled" => true, "max_elapsed_time" => "30m")
        expect(receiver.dig("operators", 0, "parse_to")).to eq("resource")
        expect(config.dig("service", "pipelines", "logs/from_node_logs", "receivers")).to eq(["filelog/postgresql_json", "journald", "filelog/pg_samples"])
      end

      nx.setup_otel
    end

    it "ships pg sample files when only pg_advisor sampling is enabled" do
      expect(Config).to receive_messages(postgres_pg_blocking_sampling_enabled: false, postgres_pg_advisor_sampling_enabled: true)
      OtelOtlpDestination.create_with_id(postgres_server.resource.location, otlp_data_endpoint: "https://otel.example.com:4317", otlp_arrow_endpoint: "https://otel.example.com:4317", logs_endpoint: "https://otel.example.com:4317", metrics_endpoint: "https://otel.example.com:4317", auth_audience: "https://otel.example.com:4317")

      expect(sshable).to receive(:write_file).with("/home/otelcol/otel-config-override.yaml", anything, user: "otelcol") do |_, content, _|
        config = YAML.safe_load(content)
        expect(config.dig("receivers", "filelog/pg_samples", "include")).to eq(["/var/lib/pg-samples/*/*.json"])
        expect(config.dig("service", "pipelines", "logs/from_node_logs", "receivers")).to eq(["filelog/postgresql_json", "journald", "filelog/pg_samples"])
      end

      nx.setup_otel
    end

    it "leaves pg sample files unread when no sampling is enabled" do
      expect(Config).to receive_messages(postgres_pg_blocking_sampling_enabled: false, postgres_pg_advisor_sampling_enabled: false)
      OtelOtlpDestination.create_with_id(postgres_server.resource.location, otlp_data_endpoint: "https://otel.example.com:4317", otlp_arrow_endpoint: "https://otel.example.com:4317", logs_endpoint: "https://otel.example.com:4317", metrics_endpoint: "https://otel.example.com:4317", auth_audience: "https://otel.example.com:4317")

      expect(sshable).to receive(:write_file).with("/home/otelcol/otel-config-override.yaml", anything, user: "otelcol") do |_, content, _|
        config = YAML.safe_load(content)
        expect(config["receivers"]).not_to have_key("filelog/pg_samples")
        expect(config.dig("service", "pipelines", "logs/from_node_logs", "receivers")).to eq(["filelog/postgresql_json", "journald"])
      end

      nx.setup_otel
    end

    # The advisor flag is read only while blocking sampling is off.
    [[false, false], [true, false], [false, true]].each do |blocking, advisor|
      it "generates a valid otelcol-contrib config with pg_blocking sampling #{blocking ? "enabled" : "disabled"} and pg_advisor sampling #{advisor ? "enabled" : "disabled"}", no_otel_binary: false do
        allow(Config).to receive_messages(postgres_pg_blocking_sampling_enabled: blocking, postgres_pg_advisor_sampling_enabled: advisor)
        OtelOtlpDestination.create_with_id(postgres_server.resource.location, otlp_data_endpoint: "https://otel.example.com:4317", otlp_arrow_endpoint: "https://otel.example.com:4317", logs_endpoint: "https://otel.example.com:4317", metrics_endpoint: "https://otel.example.com:4317", auth_audience: "https://otel.example.com:4317")

        configs = {}
        filenames = ["otel-config.yaml", "otel-config-override.yaml"]
        filenames.each do |filename|
          expect(sshable).to receive(:write_file).with("/home/otelcol/#{filename}", anything, user: "otelcol") do |_, content, **|
            configs[filename] = content
          end
        end

        nx.setup_otel

        Dir.mktmpdir("otel-config-validate") do |tmpdir|
          config_flags = filenames.map do |filename|
            path = File.join(tmpdir, filename)
            File.write(path, configs.fetch(filename))
            "--config=#{path}"
          end

          stdout, stderr, status = Open3.capture3("otelcol-contrib", "validate", *config_flags)
          expect(status.success?).to be(true), "otelcol-contrib validate failed:\nstdout: #{stdout}\nstderr: #{stderr}"
        end
      end
    end
  end

  describe "#write_otel_token" do
    let(:oidc_provider) {
      OidcProvider.create(
        display_name: "test-provider",
        url: "https://test-auth.example.com/",
        authorization_endpoint: "/authorize",
        token_endpoint: "/oauth/token",
        userinfo_endpoint: "/userinfo",
        jwks_uri: "https://test-auth.example.com/.well-known/jwks.json",
        client_id: "test-client-id",
        client_secret: "test-client-secret",
      )
    }

    before do
      allow(Config).to receive(:postgres_otel_otlp_export_jwt_oidc_provider_id).and_return(oidc_provider.id)
      OtelOtlpDestination.create_with_id(postgres_server.resource.location, otlp_data_endpoint: "https://otel.example.com:4317", otlp_arrow_endpoint: "https://otel.example.com:4317", logs_endpoint: "https://otel.example.com:4317", metrics_endpoint: "https://otel.example.com:4317", auth_audience: "https://otel.example.com:4317")
    end

    it "returns early when OIDC provider is not configured" do
      allow(Config).to receive(:postgres_otel_otlp_export_jwt_oidc_provider_id).and_return(nil)

      expect(Excon).not_to receive(:post)
      nx.write_otel_token(postgres_server)
    end

    it "makes token request with correct parameters" do
      stub_request(:post, "https://test-auth.example.com/oauth/token")
        .with(
          body: hash_including(
            "grant_type" => "client_credentials",
            "audience" => "https://otel.example.com:4317",
          ),
        )
        .to_return(
          status: 200,
          body: JSON.generate({"access_token" => "test-token", "token_type" => "Bearer", "expires_in" => 3600}),
        )

      expect(sshable).to receive(:write_file).with("/home/otelcol/otlp-export.token", "test-token", user: "otelcol")
      expect(sshable).to receive(:_cmd).with("sudo chmod 600 /home/otelcol/otlp-export.token")
      expect(sshable).to receive(:_cmd).with("sudo systemctl reload otelcol-contrib || sudo systemctl restart otelcol-contrib")

      nx.write_otel_token(postgres_server)
    end

    it "reloads otelcol-contrib after writing the token" do
      stub_request(:post, "https://test-auth.example.com/oauth/token")
        .to_return(
          status: 200,
          body: JSON.generate({"access_token" => "test-token", "token_type" => "Bearer", "expires_in" => 3600}),
        )

      expect(sshable).to receive(:write_file).with("/home/otelcol/otlp-export.token", "test-token", user: "otelcol").ordered
      expect(sshable).to receive(:_cmd).with("sudo chmod 600 /home/otelcol/otlp-export.token").ordered
      expect(sshable).to receive(:_cmd).with("sudo systemctl reload otelcol-contrib || sudo systemctl restart otelcol-contrib").ordered

      nx.write_otel_token(postgres_server)
    end

    context "with additional metadata field configured" do
      before do
        allow(Config).to receive(:postgres_otel_otlp_export_additional_metadata_field).and_return("aws_client_metadata")
      end

      it "includes metadata in token request" do
        stub_request(:post, "https://test-auth.example.com/oauth/token")
          .with(
            body: hash_including("aws_client_metadata"),
          )
          .to_return(
            status: 200,
            body: JSON.generate({"access_token" => "test-token", "token_type" => "Bearer", "expires_in" => 3600}),
          )

        expect(sshable).to receive(:write_file).with("/home/otelcol/otlp-export.token", "test-token", user: "otelcol")
        expect(sshable).to receive(:_cmd).with("sudo chmod 600 /home/otelcol/otlp-export.token")
        expect(sshable).to receive(:_cmd).with("sudo systemctl reload otelcol-contrib || sudo systemctl restart otelcol-contrib")

        nx.write_otel_token(postgres_server)
      end

      it "includes correct metadata with server ubid, resource ubid, and role" do
        metadata_json = nil

        stub_request(:post, "https://test-auth.example.com/oauth/token")
          .with { |request|
            body_params = URI.decode_www_form(request.body).to_h
            metadata_json = JSON.parse(body_params["aws_client_metadata"]) if body_params["aws_client_metadata"]
            true
          }
          .to_return(
            status: 200,
            body: JSON.generate({"access_token" => "test-token", "token_type" => "Bearer", "expires_in" => 3600}),
          )

        expect(sshable).to receive(:write_file).with("/home/otelcol/otlp-export.token", "test-token", user: "otelcol")
        expect(sshable).to receive(:_cmd).with("sudo chmod 600 /home/otelcol/otlp-export.token")
        expect(sshable).to receive(:_cmd).with("sudo systemctl reload otelcol-contrib || sudo systemctl restart otelcol-contrib")

        nx.write_otel_token(postgres_server)

        expect(metadata_json).not_to be_nil
        expect(metadata_json["postgres_server_id"]).to eq(postgres_server.ubid)
        expect(metadata_json["postgres_resource_id"]).to eq(postgres_server.resource.ubid)
        expect(metadata_json["postgres_resource_uuid"]).to eq(postgres_server.resource.id)
        expect(metadata_json["postgres_server_role"]).to eq("primary")
      end

      it "includes standby role when server is not representative" do
        standby = create_postgres_server(resource: postgres_resource, timeline: postgres_timeline, is_representative: false)
        standby_nx = Prog::Postgres::PostgresServerNexus.new(standby.strand)
        standby_sshable = standby_nx.postgres_server.vm.sshable

        metadata_json = nil

        stub_request(:post, "https://test-auth.example.com/oauth/token")
          .with { |request|
            body_params = URI.decode_www_form(request.body).to_h
            metadata_json = JSON.parse(body_params["aws_client_metadata"]) if body_params["aws_client_metadata"]
            true
          }
          .to_return(
            status: 200,
            body: JSON.generate({"access_token" => "test-token", "token_type" => "Bearer", "expires_in" => 3600}),
          )

        expect(standby_sshable).to receive(:write_file).with("/home/otelcol/otlp-export.token", "test-token", user: "otelcol")
        expect(standby_sshable).to receive(:_cmd).with("sudo chmod 600 /home/otelcol/otlp-export.token")
        expect(standby_sshable).to receive(:_cmd).with("sudo systemctl reload otelcol-contrib || sudo systemctl restart otelcol-contrib")

        standby_nx.write_otel_token(standby)

        expect(metadata_json).not_to be_nil
        expect(metadata_json["postgres_server_role"]).to eq("standby")
      end
    end

    it "raises error when OIDC provider ID is configured but provider does not exist" do
      non_existent_uuid = SecureRandom.uuid
      allow(Config).to receive(:postgres_otel_otlp_export_jwt_oidc_provider_id).and_return(non_existent_uuid)

      expect {
        nx.write_otel_token(postgres_server)
      }.to raise_error(/does not correspond to an existing OidcProvider/)
    end

    it "raises error when OAuth response is missing access_token" do
      stub_request(:post, "https://test-auth.example.com/oauth/token")
        .to_return(
          status: 200,
          body: JSON.generate({"token_type" => "Bearer", "expires_in" => 3600}),
        )

      expect {
        nx.write_otel_token(postgres_server)
      }.to raise_error(/missing access_token/)
    end

    it "makes token request without audience when endpoint is not set" do
      postgres_server.resource.location.otel_otlp_destination.destroy

      stub_request(:post, "https://test-auth.example.com/oauth/token")
        .with { |request|
          params = URI.decode_www_form(request.body).to_h
          params["grant_type"] == "client_credentials" && !params.key?("audience")
        }
        .to_return(
          status: 200,
          body: JSON.generate({"access_token" => "test-token", "token_type" => "Bearer"}),
        )

      expect(sshable).to receive(:write_file).with("/home/otelcol/otlp-export.token", "test-token", user: "otelcol")
      expect(sshable).to receive(:_cmd).with("sudo chmod 600 /home/otelcol/otlp-export.token")
      expect(sshable).to receive(:_cmd).with("sudo systemctl reload otelcol-contrib || sudo systemctl restart otelcol-contrib")

      nx.write_otel_token(nx.postgres_server)
    end
  end

  describe "#otel_token_needs_refresh?" do
    it "returns false when OIDC provider is not configured" do
      allow(Config).to receive(:postgres_otel_otlp_export_jwt_oidc_provider_id).and_return(nil)
      expect(nx.otel_token_needs_refresh?).to be false
    end

    context "when OIDC provider is configured" do
      before do
        allow(Config).to receive(:postgres_otel_otlp_export_jwt_oidc_provider_id).and_return(SecureRandom.uuid)
      end

      it "returns true and does not cache when token file is missing or empty" do
        expect(sshable).to receive(:_cmd).with(anything, log: false).and_return("")
        expect(nx.otel_token_needs_refresh?).to be true
        expect(st.stack.first).not_to have_key("otel_token_jwt")
      end

      it "returns true and skips cache when JWT is missing iat" do
        now = Time.now.to_i
        token = JWT.encode({"exp" => now + 3600}, nil, "none")
        expect(sshable).to receive(:_cmd).with(anything, log: false).and_return(token)
        expect(nx.otel_token_needs_refresh?).to be true
        expect(st.stack.first).not_to have_key("otel_token_jwt")
      end

      it "returns true and skips cache when JWT is missing exp" do
        now = Time.now.to_i
        token = JWT.encode({"iat" => now}, nil, "none")
        expect(sshable).to receive(:_cmd).with(anything, log: false).and_return(token)
        expect(nx.otel_token_needs_refresh?).to be true
        expect(st.stack.first).not_to have_key("otel_token_jwt")
      end

      it "returns false when token is still fresh" do
        now = Time.now.to_i
        token = JWT.encode({"iat" => now, "exp" => now + 3600}, nil, "none")
        expect(sshable).to receive(:_cmd).with(anything, log: false).and_return(token)
        expect(nx.otel_token_needs_refresh?).to be false
        expect(st.stack.first["otel_token_jwt"]).to eq({"iat" => now, "exp" => now + 3600})
      end

      it "returns true when 2/3 of token validity has passed" do
        now = Time.now.to_i
        iat = now - 3000
        exp = now - 3000 + 3600
        token = JWT.encode({"iat" => iat, "exp" => exp}, nil, "none")
        expect(sshable).to receive(:_cmd).with(anything, log: false).and_return(token)
        expect(nx.otel_token_needs_refresh?).to be true
        expect(st.stack.first["otel_token_jwt"]).to eq({"iat" => iat, "exp" => exp})
      end

      it "emits Clog and returns true on JWT decode error, leaving cache untouched" do
        expect(sshable).to receive(:_cmd).with(anything, log: false).and_return("not-a-valid-jwt")
        expect(Clog).to receive(:emit).with("OTel token JWT decode failed", hash_including(otel_token_jwt_decode_error: hash_including(:error)))
        expect(nx.otel_token_needs_refresh?).to be true
        expect(st.stack.first).not_to have_key("otel_token_jwt")
      end

      it "returns false without SSH when cache shows token is within 2/3 lifetime" do
        now = Time.now.to_i
        st.stack.first["otel_token_jwt"] = {"iat" => now - 100, "exp" => now + 3500}
        expect(sshable).not_to receive(:_cmd)
        expect(nx.otel_token_needs_refresh?).to be false
      end

      it "refreshes cache when cached iat/exp is past 2/3 and SSH finds a newer token" do
        now = Time.now.to_i
        st.stack.first["otel_token_jwt"] = {"iat" => now - 3500, "exp" => now - 100}
        new_token = JWT.encode({"iat" => now, "exp" => now + 3600}, nil, "none")
        expect(sshable).to receive(:_cmd).with(anything, log: false).and_return(new_token)
        expect(nx.otel_token_needs_refresh?).to be false
        expect(st.stack.first["otel_token_jwt"]).to eq({"iat" => now, "exp" => now + 3600})
      end

      it "does not write otel_token_jwt when SSH returns iat/exp identical to the cache" do
        now = Time.now.to_i
        stale = {"iat" => now - 3500, "exp" => now - 100}
        st.stack.first["otel_token_jwt"] = stale
        stale_token = JWT.encode(stale, nil, "none")
        expect(sshable).to receive(:_cmd).with(anything, log: false).and_return(stale_token)
        expect(nx).not_to receive(:otel_token_jwt=)
        expect(nx.otel_token_needs_refresh?).to be true
      end
    end
  end

  describe "#postgres_exporter_queries_yaml" do
    # Verify the merge contract by stubbing override content per case rather than
    # re-running `base.merge(override).compact` against the live override file
    # (which would tautologically agree with the implementation). The base file
    # is the real OSS file; override content is controlled per example.
    before do
      allow(YAML).to receive(:safe_load_file).and_call_original
    end

    it "adds override-only top-level keys to the result" do
      allow(YAML).to receive(:safe_load_file).with("override/config/postgres_exporter_queries.yml")
        .and_return({"override_only_query" => {"query" => "SELECT 1", "metrics" => []}})

      parsed = YAML.safe_load(nx.send(:postgres_exporter_queries_yaml))

      expect(parsed["override_only_query"]).to eq({"query" => "SELECT 1", "metrics" => []})
      expect(parsed).to have_key("pg_stat_activity")  # base preserved
    end

    it "replaces the base block when the override reuses a base key" do
      allow(YAML).to receive(:safe_load_file).with("override/config/postgres_exporter_queries.yml")
        .and_return({"pg_stat_activity" => {"query" => "FORK SQL", "metrics" => [{"x" => {"usage" => "GAUGE"}}]}})

      parsed = YAML.safe_load(nx.send(:postgres_exporter_queries_yaml))

      expect(parsed["pg_stat_activity"]).to eq({"query" => "FORK SQL", "metrics" => [{"x" => {"usage" => "GAUGE"}}]})
    end

    it "drops a base key when the override sets that key to nil" do
      allow(YAML).to receive(:safe_load_file).with("override/config/postgres_exporter_queries.yml")
        .and_return({"pg_stat_activity" => nil})

      parsed = YAML.safe_load(nx.send(:postgres_exporter_queries_yaml))

      expect(parsed).not_to have_key("pg_stat_activity")
      expect(parsed).to have_key("pg_stat_database")  # other base keys untouched
    end

    it "treats a nil/empty override file as no deltas (result equals base)" do
      allow(YAML).to receive(:safe_load_file).with("override/config/postgres_exporter_queries.yml")
        .and_return(nil)

      parsed = YAML.safe_load(nx.send(:postgres_exporter_queries_yaml))

      expect(parsed).to eq(YAML.safe_load_file("config/postgres_exporter_queries.yml"))
    end
  end

  describe "#configure_metrics override end-to-end" do
    let(:metrics_config) { {interval: "30s", endpoints: ["https://localhost:9100/metrics"], metrics_dir: "/home/ubi/postgres/metrics"} }

    it "writes content carrying both base and override queries to the canonical postgres_exporter queries path" do
      nx.incr_initial_provisioning
      allow(Config).to receive_messages(postgres_otel_otlp_export_enabled: false, postgres_otel_otlp_export_jwt_oidc_provider_id: nil)
      allow(nx.postgres_server).to receive(:metrics_config).and_return(metrics_config)
      allow(nx.postgres_server.resource).to receive(:metric_destinations).and_return([])
      allow(sshable).to receive(:_cmd)

      # `pg_replica` is from override/config/postgres_exporter_queries.yml;
      # `pg_stat_database` is from config/postgres_exporter_queries.yml. Both being
      # present in the tee'd content proves the override file was read and merged
      # on top of the base before write_file ran.
      expect(sshable).to receive(:_cmd).with(
        "sudo tee /usr/local/share/postgresql/postgres_exporter_queries.yaml > /dev/null",
        stdin: a_string_including("pg_replica", "pg_stat_database"),
      )

      expect { nx.configure_metrics }.to hop("configure_logs")
    end
  end

  describe "#configure_logs" do
    before do
      allow(sshable).to receive(:d_check).with("configure_logs").and_return("Succeeded")
      allow(sshable).to receive(:d_clean).with("configure_logs")
    end

    it "emits a Clog, stamps the daemonizer with a no-op, and hops via super to wait" do
      expect(Clog).to receive(:emit).with("configure_logs skipped; logs handled by configure_metrics")
      expect(sshable).to receive(:d_run).with("configure_logs", "true")
      expect(sshable).not_to receive(:d_run).with("configure_logs", "/home/ubi/postgres/bin/configure-logs", anything)
      expect(sshable).to receive(:d_clean).with("configure_logs")
      expect { nx.configure_logs }.to hop("wait")
    end

    it "routes through the initial-provisioning hop chain in super" do
      nx.incr_initial_provisioning
      expect(Clog).to receive(:emit).with("configure_logs skipped; logs handled by configure_metrics")
      expect(sshable).to receive(:d_run).with("configure_logs", "true")
      expect { nx.configure_logs }.to hop("configure")
    end
  end

  describe "#reapply_lockout_if_still_deactivated" do
    before do
      allow(nx).to receive(:postgres_server).and_return(postgres_server)
      project.set_ff_chc_postgres_deactivate_lockout(true)
    end

    it "refreshes the resource before reading tags (race: activate clears tags during configure)" do
      postgres_resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_state", "value" => "deactivated"}]))
      # Read the association to populate the cached `tags` column.
      cached = postgres_server.resource
      expect(cached.deactivate_requested?).to be(true)
      # Concurrent activate clears tags directly in the DB (resource strand
      # on another thread).
      PostgresResource.where(id: postgres_resource.id).update(tags: Sequel.pg_jsonb([]))

      expect(postgres_server).not_to receive(:apply_lockout)
      nx.reapply_lockout_if_still_deactivated
    end

    it "re-applies lockout when the refreshed row is still deactivated and no activate is in-flight" do
      postgres_resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_state", "value" => "deactivated"}]))
      expect(postgres_server).to receive(:apply_lockout)
      nx.reapply_lockout_if_still_deactivated
    end

    it "skips lockout when activate is in-flight (semaphore set)" do
      postgres_resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_state", "value" => "deactivated"}]))
      postgres_resource.incr_mark_billing_activated
      expect(postgres_server).not_to receive(:apply_lockout)
      nx.reapply_lockout_if_still_deactivated
    end

    it "skips lockout when not deactivated" do
      expect(postgres_server).not_to receive(:apply_lockout)
      nx.reapply_lockout_if_still_deactivated
    end

    it "skips lockout when chc_postgres_deactivate_lockout flag is OFF" do
      project.set_ff_chc_postgres_deactivate_lockout(false)
      postgres_resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_state", "value" => "deactivated"}]))
      expect(postgres_server).not_to receive(:apply_lockout)
      nx.reapply_lockout_if_still_deactivated
    end
  end

  describe "#configure" do
    before do
      # Drive super through its "Succeeded → hop_wait" path.
      allow(nx).to receive(:postgres_server).and_return(postgres_server)
      allow(sshable).to receive(:d_check).with("configure_postgres").and_return("Succeeded")
      allow(sshable).to receive(:d_clean).with("configure_postgres")
      project.set_ff_chc_postgres_deactivate_lockout(true)
    end

    it "re-locks on super's success hop, then re-throws the hop" do
      postgres_resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_state", "value" => "deactivated"}]))
      expect(postgres_server).to receive(:apply_lockout)
      expect { nx.configure }.to hop("wait")
    end

    it "passes through when not deactivated (no extra lockout)" do
      expect(postgres_server).not_to receive(:apply_lockout)
      expect { nx.configure }.to hop("wait")
    end

    it "does not re-lock when super naps instead of hopping" do
      postgres_resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_state", "value" => "deactivated"}]))
      allow(sshable).to receive(:d_check).with("configure_postgres").and_return("InProgress")
      expect(postgres_server).not_to receive(:apply_lockout)
      expect { nx.configure }.to nap(5)
    end
  end

  describe "#wait_synchronization" do
    let(:listener) { Prog::Postgres::PostgresWalListenerNexus.assemble(postgres_resource_id: postgres_resource.id).subject }

    def sync_state(state)
      allow(nx.resource.representative_server.vm.sshable).to receive(:_cmd).and_return("#{state}\n")
    end

    it "asks the listener to reconcile its CR when the standby joins the quorum" do
      listener
      sync_state("quorum")
      expect { nx.wait_synchronization }.to hop("wait")
      expect(listener.reload.reconcile_cr_set?).to be true
    end

    it "does not reconcile when the standby falls back to async" do
      listener
      sync_state("async")
      expect { nx.wait_synchronization }.to nap(5)
      expect(listener.reload.reconcile_cr_set?).to be false
    end

    it "does not reconcile while super is still waiting for a sync state" do
      listener
      sync_state("potential")
      expect { nx.wait_synchronization }.to nap(30)
      expect(listener.reload.reconcile_cr_set?).to be false
    end

    it "is a no-op when the resource has no listener" do
      postgres_server
      expect(postgres_resource.wal_listener).to be_nil
      sync_state("quorum")
      expect { nx.wait_synchronization }.to hop("wait")
    end
  end

  describe "walshadow switchover" do
    let(:standby_nx) {
      server
      Prog::Postgres::PostgresServerNexus.new(create_postgres_server(resource: postgres_resource, timeline: postgres_timeline, is_representative: false).strand)
    }

    def add_wal_shadow(label: "wait")
      ws = Prog::Postgres::PostgresWalShadowNexus.assemble(postgres_resource.id, ch_config: "[ch]\n").subject
      ws.strand.update(label:)
      ws.update(vm_id: Prog::Vm::Nexus.assemble_with_sshable(project.id, sshable_unix_user: "ubi", location_id:).id)
      standby_nx.resource.reload.postgres_wal_shadow.vm.sshable
    end

    describe "#prepare_for_unplanned_take_over" do
      before { standby_nx.incr_unplanned_take_over }

      it "locks out without switchover when there is no walshadow" do
        expect { standby_nx.prepare_for_unplanned_take_over }.to hop("wait_representative_lockout")
        expect(standby_nx.wal_shadow_switchover).to be_nil
      end

      it "marks walshadow for restart" do
        add_wal_shadow
        expect { standby_nx.prepare_for_unplanned_take_over }.to hop("wait_representative_lockout")
        expect(standby_nx.wal_shadow_switchover).to eq("restart")
      end
    end

    describe "#prepare_for_planned_take_over" do
      before { standby_nx.incr_planned_take_over }

      it "fences without switchover when there is no walshadow" do
        expect { standby_nx.prepare_for_planned_take_over }.to hop("wait_fencing_of_old_primary")
        expect(standby_nx.wal_shadow_switchover).to be_nil
      end

      it "pauses a running walshadow before fencing" do
        ws_sshable = add_wal_shadow
        expect(ws_sshable).to receive(:_cmd).with("sudo -u postgres walshadow-stream ctl pause")
        expect { standby_nx.prepare_for_planned_take_over }.to hop("wait_fencing_of_old_primary")
        expect(Semaphore.where(strand_id: postgres_server.id, name: "fence").count).to eq(1)
        expect(standby_nx.wal_shadow_switchover).to eq("paused")
      end

      it "marks a walshadow that is still provisioning for restart" do
        add_wal_shadow(label: "start_daemon")
        expect { standby_nx.prepare_for_planned_take_over }.to hop("wait_fencing_of_old_primary")
        expect(standby_nx.wal_shadow_switchover).to eq("restart")
      end

      it "leaves walshadow alone for an in-place major upgrade" do
        add_wal_shadow
        standby_nx.postgres_server.update(version: "17")
        expect { standby_nx.prepare_for_planned_take_over }.to hop("wait_fencing_of_old_primary")
        expect(standby_nx.wal_shadow_switchover).to be_nil
      end

      it "marks walshadow for restart when it cannot be paused" do
        ws_sshable = add_wal_shadow
        expect(ws_sshable).to receive(:_cmd).with("sudo -u postgres walshadow-stream ctl pause").and_raise(Sshable::SshError.new("ctl pause", "", "control socket missing", 1, nil))
        expect(Clog).to receive(:emit).with("walshadow pause failed, rebuilding after promotion", anything).and_call_original
        expect { standby_nx.prepare_for_planned_take_over }.to hop("wait_fencing_of_old_primary")
        expect(Semaphore.where(strand_id: postgres_server.id, name: "fence").count).to eq(1)
        expect(standby_nx.wal_shadow_switchover).to eq("restart")
      end
    end

    describe "#prepare_taking_over" do
      let(:repoint_cmd) { "sudo -u postgres walshadow-stream ctl apply" }
      let(:ctl_status_cmd) { "sudo -u postgres walshadow-stream ctl status" }

      it "skips promotion gate for a walshadow marked for restart" do
        add_wal_shadow(label: "start_daemon")
        refresh_frame(standby_nx, new_values: {"wal_shadow_switchover" => "restart"})
        expect { standby_nx.prepare_taking_over }.to hop("taking_over")
      end

      context "with walshadow paused for switchover" do
        before do
          refresh_frame(standby_nx, new_values: {"wal_shadow_switchover" => "paused"})
        end

        it "hops to taking_over when walshadow is gone" do
          expect { standby_nx.prepare_taking_over }.to hop("taking_over")
        end

        it "repoints walshadow at the target and promotes once the gate opens" do
          ws_sshable = add_wal_shadow
          expect(ws_sshable).to receive(:_cmd).with(repoint_cmd, stdin: "[source]\nhost = \"#{standby_nx.postgres_server.vm.private_ipv4_string}\"\n")
          expect(ws_sshable).to receive(:_cmd).with(ctl_status_cmd).and_return("promotion_ready = true\ntarget_in_recovery = true\n")
          expect { standby_nx.prepare_taking_over }.to hop("taking_over")
          expect(standby_nx.wal_shadow_switchover).to eq("gate_open")
        end

        it "leaves an opened gate open when a later pass re-enters past the deadline" do
          ws_sshable = add_wal_shadow
          ws = standby_nx.postgres_server.resource.postgres_wal_shadow
          refresh_frame(standby_nx, new_values: {"wal_shadow_switchover" => "gate_open", "wal_shadow_deadline" => Time.now.to_i - 1})
          expect(ws_sshable).not_to receive(:_cmd)

          expect { standby_nx.prepare_taking_over }.to hop("taking_over")

          expect(standby_nx.wal_shadow_switchover).to eq("gate_open")
          expect(Page.from_tag_parts("WalShadowSwitchoverGateTimeout", ws.id)).to be_nil
        end

        it "waits on the gate without repointing again" do
          ws_sshable = add_wal_shadow
          refresh_frame(standby_nx, new_values: {"wal_shadow_switchover" => "repointed", "wal_shadow_deadline" => Time.now.to_i + 60})
          expect(ws_sshable).to receive(:_cmd).with(ctl_status_cmd).and_return("promotion_ready = false\npromotion_blocked_on = \"target_replay_behind\"\ntarget_in_recovery = true\n")
          expect { standby_nx.prepare_taking_over }.to nap(1)
        end

        it "keeps waiting when walshadow is unreachable" do
          ws_sshable = add_wal_shadow
          expect(ws_sshable).to receive(:_cmd).with(repoint_cmd, stdin: anything).and_raise(Sshable::SshError.new("ctl reload", "", "control socket missing", 1, nil))
          expect(Clog).to receive(:emit).with("walshadow promotion gate unreadable", anything).and_call_original
          expect { standby_nx.prepare_taking_over }.to nap(1)
          expect(standby_nx.wal_shadow_switchover).to eq("paused")
          expect(standby_nx.wal_shadow_deadline).to be_within(5).of(Time.now.to_i + Prog::Postgres::PostgresServerNexus::WAL_SHADOW_PROMOTION_GATE_TIMEOUT)
          expect(standby_nx.strand.stack.first["deadline_target"]).to eq("backfill_wal_archive")
          expect(Time.new(standby_nx.strand.stack.first["deadline_at"])).to be_within(5).of(Time.now + Prog::Postgres::PostgresServerNexus::WAL_SHADOW_PROMOTION_GATE_TIMEOUT + 5 * 60)
        end

        it "pages, marks walshadow for restart and promotes once the gate deadline passes" do
          ws_sshable = add_wal_shadow
          ws = standby_nx.postgres_server.resource.postgres_wal_shadow
          refresh_frame(standby_nx, new_values: {"wal_shadow_switchover" => "repointed", "wal_shadow_deadline" => Time.now.to_i - 1})
          expect(ws_sshable).to receive(:_cmd).with(ctl_status_cmd).and_return("promotion_ready = true\ntarget_in_recovery = false\n")
          expect { standby_nx.prepare_taking_over }.to hop("taking_over")
          expect(Page.from_tag_parts("WalShadowSwitchoverGateTimeout", ws.id).resource_id).to eq(ws.id)
          expect(standby_nx.wal_shadow_switchover).to eq("restart")
        end
      end
    end

    describe "#taking_over" do
      before do
        allow(standby_nx.postgres_server.vm.sshable).to receive(:d_check).with("promote_postgres").and_return("Succeeded")
      end

      it "resumes walshadow once promote succeeds" do
        add_wal_shadow
        ws = standby_nx.postgres_server.resource.postgres_wal_shadow
        refresh_frame(standby_nx, new_values: {"take_over_mode" => "planned", "wal_shadow_switchover" => "gate_open", "wal_shadow_deadline" => Time.now.to_i})

        expect { standby_nx.taking_over }.to hop("backfill_wal_archive")

        expect(Semaphore.where(strand_id: ws.id, name: "resume").count).to eq(1)
        expect(standby_nx.strand.stack.first.keys).not_to include("wal_shadow_switchover", "wal_shadow_deadline")
      end

      it "refreshes the walshadow otel config, which pins the ubid of the server just replaced" do
        add_wal_shadow
        ws = standby_nx.postgres_server.resource.postgres_wal_shadow
        refresh_frame(standby_nx, new_values: {"take_over_mode" => "planned", "wal_shadow_switchover" => "gate_open", "wal_shadow_deadline" => Time.now.to_i})

        expect { standby_nx.taking_over }.to hop("backfill_wal_archive")

        expect(Semaphore.where(strand_id: ws.id, name: "configure_otel").count).to eq(1)
      end

      it "resumes a switchover that was mid-gate across a deploy" do
        add_wal_shadow
        ws = standby_nx.postgres_server.resource.postgres_wal_shadow
        refresh_frame(standby_nx, new_values: {"take_over_mode" => "planned", "wal_shadow_switchover" => "repointed", "wal_shadow_deadline" => Time.now.to_i})

        expect { standby_nx.taking_over }.to hop("backfill_wal_archive")

        expect(Semaphore.where(strand_id: ws.id, name: "resume").count).to eq(1)
      end

      it "restarts a walshadow that was provisioning once promote succeeds" do
        add_wal_shadow(label: "start_daemon")
        ws = standby_nx.postgres_server.resource.postgres_wal_shadow
        refresh_frame(standby_nx, new_values: {"take_over_mode" => "planned", "wal_shadow_switchover" => "restart"})

        expect { standby_nx.taking_over }.to hop("backfill_wal_archive")

        expect(Semaphore.where(strand_id: ws.id, name: "restart").count).to eq(1)
        expect(Semaphore.where(strand_id: ws.id, name: "resume").count).to eq(0)
        expect(Semaphore.where(strand_id: ws.id, name: "configure_otel").count).to eq(1)
      end

      it "finishes promotion when walshadow went away mid switchover" do
        refresh_frame(standby_nx, new_values: {"take_over_mode" => "planned", "wal_shadow_switchover" => "repointed", "wal_shadow_deadline" => Time.now.to_i})

        expect { standby_nx.taking_over }.to hop("backfill_wal_archive")
        expect(standby_nx.strand.stack.first.keys).not_to include("wal_shadow_switchover")
      end

      it "finishes promotion when walshadow marked for restart went away" do
        refresh_frame(standby_nx, new_values: {"take_over_mode" => "planned", "wal_shadow_switchover" => "restart"})

        expect { standby_nx.taking_over }.to hop("backfill_wal_archive")
        expect(standby_nx.strand.stack.first.keys).not_to include("wal_shadow_switchover")
      end

      it "hops to connect_listener once promote succeeds, remembering where it was going" do
        Prog::Postgres::PostgresWalListenerNexus.assemble(postgres_resource_id: postgres_resource.id)
        expect(standby_nx.resource.wal_listener).not_to receive(:connect)

        expect { standby_nx.taking_over }.to hop("connect_listener")
        expect(standby_nx.listener_next_label).to eq("backfill_wal_archive")
      end

      it "does not re-point the listener while promote is still running" do
        Prog::Postgres::PostgresWalListenerNexus.assemble(postgres_resource_id: postgres_resource.id)
        allow(standby_nx.postgres_server.vm.sshable).to receive(:d_check).with("promote_postgres").and_return("InProgress")
        expect(standby_nx.resource.wal_listener).not_to receive(:connect)

        expect { standby_nx.taking_over }.to nap(5)
      end

      describe "#connect_listener" do
        before { Prog::Postgres::PostgresWalListenerNexus.assemble(postgres_resource_id: postgres_resource.id) }

        it "re-points the listener at the promoted server and carries on to the backfill" do
          refresh_frame(standby_nx, new_values: {"listener_next_label" => "backfill_wal_archive"})
          expect(standby_nx.resource.wal_listener).to receive(:connect).with(host: standby_nx.postgres_server.vm.ip4_string)

          expect { standby_nx.connect_listener }.to hop("backfill_wal_archive")
          expect(standby_nx.strand.stack.first.keys).not_to include("listener_next_label")
        end

        it "carries on to finalize_taking_over when taking_over skipped the backfill" do
          refresh_frame(standby_nx, new_values: {"listener_next_label" => "finalize_taking_over"})
          expect(standby_nx.resource.wal_listener).to receive(:connect)

          expect { standby_nx.connect_listener }.to hop("finalize_taking_over")
        end

        it "carries on when the listener was deleted after promote" do
          refresh_frame(standby_nx, new_values: {"listener_next_label" => "backfill_wal_archive"})
          # Delete through a separate object, so the nexus's resource doesn't keep a cached copy.
          PostgresWalListener.first(postgres_resource_id: postgres_resource.id).destroy
          expect(standby_nx.resource.wal_listener).to be_nil

          expect { standby_nx.connect_listener }.to hop("backfill_wal_archive")
        end

        it "raises a failed connect so only this step is retried" do
          refresh_frame(standby_nx, new_values: {"listener_next_label" => "backfill_wal_archive"})
          expect(standby_nx.resource.wal_listener).to receive(:connect).and_raise(Errno::ECONNREFUSED)

          expect { standby_nx.connect_listener }.to raise_error(Errno::ECONNREFUSED)
          expect(standby_nx.listener_next_label).to eq("backfill_wal_archive")
        end
      end

      it "keeps switchover state while promote is still running" do
        add_wal_shadow
        refresh_frame(standby_nx, new_values: {"take_over_mode" => "planned", "wal_shadow_switchover" => "repointed"})
        expect(standby_nx.postgres_server.vm.sshable).to receive(:d_check).with("promote_postgres").and_return("InProgress")

        expect { standby_nx.taking_over }.to nap(5)
        expect(standby_nx.wal_shadow_switchover).to eq("repointed")
      end
    end
  end
end
