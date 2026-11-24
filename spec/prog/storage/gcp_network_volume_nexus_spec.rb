# frozen_string_literal: true

require "aws-sdk-ec2"
require "google/cloud/compute/v1"

RSpec.describe Prog::Storage::GcpNetworkVolumeNexus do
  subject(:nx) { described_class.new(gcp_network_volume.strand) }

  let(:project) { Project.create(name: "test-prj") }

  let(:gcp_location) { Location[name: "gcp-us-central1"] }

  let(:gcp_credential) {
    LocationCredentialGcp.create_with_id(gcp_location,
      project_id: "test-gcp-project",
      service_account_email: "test@test-gcp-project.iam.gserviceaccount.com",
      credentials_json: "{}")
  }

  let(:gcp_vpc) {
    vpc = GcpVpc.create(project_id: project.id, location_id: gcp_location.id,
      name: "ubicloud-#{project.ubid}-#{gcp_location.ubid}",
      network_self_link: "https://www.googleapis.com/compute/v1/projects/test-gcp-project/global/networks/12345")
    Strand.create_with_id(vpc, prog: "Vnet::Gcp::VpcNexus", label: "wait")
    vpc
  }

  let(:gcp_vm) {
    gcp_credential
    gcp_vpc
    v = Prog::Vm::Nexus.assemble_with_sshable(project.id,
      location_id: gcp_location.id, unix_user: "test-user",
      boot_image: "projects/ubuntu-os-cloud/global/images/family/ubuntu-2404-lts-amd64",
      name: "testvm", size: "c4a-standard-lssd-8", arch: "arm64",
      storage_volumes: [{encrypted: true, size_gib: 30}, {encrypted: true, size_gib: 256, network_volume_type: "hyperdisk-balanced"}]).subject
    DB[:private_subnet_gcp_vpc].insert(private_subnet_id: v.user_nic.private_subnet.id, gcp_vpc_id: gcp_vpc.id)
    v
  }

  let(:gcp_attachment) { gcp_vm.vm_storage_volumes_dataset.first(disk_index: 1) }
  let(:gcp_network_volume) { gcp_attachment.network_volume }
  let(:disks_client) { instance_double(Google::Cloud::Compute::V1::Disks::Rest::Client) }
  let(:instances_client) { instance_double(Google::Cloud::Compute::V1::Instances::Rest::Client) }
  let(:zone_ops_client) { instance_double(Google::Cloud::Compute::V1::ZoneOperations::Rest::Client) }
  let(:location_az) { LocationAz.first(location_id: gcp_location.id, az: "a") }
  let(:failed_op) {
    Google::Cloud::Compute::V1::Operation.new(status: :DONE,
      error: Google::Cloud::Compute::V1::Error.new(errors: [Google::Cloud::Compute::V1::Errors.new(code: "QUOTA_EXCEEDED", message: "quota")]))
  }

  before do
    LocationAz.create(location_id: gcp_location.id, az: "a")
    allow(Google::Cloud::Compute::V1::Disks::Rest::Client).to receive(:new).and_return(disks_client)
    allow(Google::Cloud::Compute::V1::Instances::Rest::Client).to receive(:new).and_return(instances_client)
    allow(Google::Cloud::Compute::V1::ZoneOperations::Rest::Client).to receive(:new).and_return(zone_ops_client)
  end

  describe "#start" do
    before { VmGcpResource.create_with_id(gcp_vm, location_az_id: location_az.id) }

    it "waits for GCE to report the instance running, since a capacity retry can still move it" do
      expect { nx.start }.to nap(2)
    end

    it "creates the disk once the instance is running" do
      gcp_vm.update(allocated_at: Time.now)
      expect { nx.start }.to hop("create")
    end
  end

  context "with the instance running" do
    before do
      VmGcpResource.create_with_id(gcp_vm, location_az_id: location_az.id)
      gcp_vm.update(allocated_at: Time.now)
    end

    it "creates a disk of its own rather than one the instance owns" do
      expect(disks_client).to receive(:insert) do |args|
        expect(args[:zone]).to eq("us-central1-a")
        expect(args[:project]).to eq("test-gcp-project")
        disk = args[:disk_resource]
        expect(disk.name).to eq("testvm-1")
        expect(disk.size_gb).to eq(256)
        expect(disk.type).to end_with("diskTypes/hyperdisk-balanced")
        expect(disk.provisioned_iops).to eq(3000)
        expect(disk.provisioned_throughput).to eq(140)
        Google::Cloud::Compute::V1::Operation.new(name: "op-create")
      end
      expect { nx.create }.to hop("wait_create_op")
      expect(gcp_network_volume.reload.provider_id).to eq("testvm-1")
      expect(nx.strand.stack.first["create_disk"]).to eq({"name" => "op-create", "scope" => "zone", "scope_value" => "us-central1-a"})
    end

    it "leaves an already-created disk alone" do
      gcp_network_volume.update(provider_id: "testvm-1")
      expect(disks_client).not_to receive(:insert)
      expect { nx.create }.to hop("attach")
    end

    it "idles once attached, consistent or not" do
      expect { nx.wait_consistent }.to nap(30)
      expect { nx.wait_inconsistent }.to nap(30)
    end

    it "reuses the disk an earlier attempt of the label created" do
      expect(disks_client).to receive(:insert).and_raise(Google::Cloud::AlreadyExistsError.new("disk exists"))
      expect { nx.create }.to hop("attach")
      expect(gcp_network_volume.reload.provider_id).to eq("testvm-1")
    end

    it "records no disk when GCE refuses the insert, so the label retries the create" do
      expect(disks_client).to receive(:insert).and_raise(Google::Cloud::ResourceExhaustedError.new("quota"))
      expect { nx.create }.to raise_error(Google::Cloud::ResourceExhaustedError)
      expect(gcp_network_volume.reload.provider_id).to be_nil
    end

    describe "#wait_create_op" do
      before { refresh_frame(nx, new_values: {"create_disk" => {"name" => "op-create", "scope" => "zone", "scope_value" => "us-central1-a"}}) }

      it "waits while GCE is still creating the disk" do
        expect(zone_ops_client).to receive(:get).with(project: "test-gcp-project", zone: "us-central1-a", operation: "op-create")
          .and_return(Google::Cloud::Compute::V1::Operation.new(status: :RUNNING))
        expect { nx.wait_create_op }.to nap(5)
      end

      it "attaches once the disk exists" do
        expect(zone_ops_client).to receive(:get).and_return(Google::Cloud::Compute::V1::Operation.new(status: :DONE))
        expect { nx.wait_create_op }.to hop("attach")
      end

      it "raises rather than attaching a disk GCE failed to create" do
        expect(zone_ops_client).to receive(:get).and_return(failed_op)
        expect { nx.wait_create_op }.to raise_error(RuntimeError, /GCE disk creation failed: quota/)
      end
    end

    it "attaches the disk to the instance under its own name, without auto-delete" do
      gcp_network_volume.update(provider_id: "testvm-1")
      expect(disks_client).to receive(:get).and_return(Google::Cloud::Compute::V1::Disk.new(users: [], self_link: "https://example/disks/testvm-1"))
      expect(instances_client).to receive(:attach_disk) do |args|
        expect(args[:instance]).to eq("testvm")
        expect(args[:attached_disk_resource].auto_delete).to be false
        expect(args[:attached_disk_resource].device_name).to eq("testvm-1")
        expect(args[:attached_disk_resource].source).to eq("https://example/disks/testvm-1")
      end
      expect { nx.attach }.to nap(2)
    end

    it "proceeds once the disk reports a user" do
      gcp_network_volume.update(provider_id: "testvm-1")
      expect(disks_client).to receive(:get).and_return(Google::Cloud::Compute::V1::Disk.new(users: ["instances/testvm"], self_link: "x"))
      expect { nx.attach }.to hop("wait_consistent")
    end

    it "proceeds as inconsistent behind a cache that may hold writes the disk lacks" do
      configuration = PostgresStorageConfiguration.bcache_spec(PostgresStorageConfiguration::LocalDisks.new(1, 375), volume_type: "hyperdisk-balanced", size_gib: 64, iops: 3000, throughput_mibps: 140)
      configuration[PostgresStorageConfiguration::JsonField::LOGICAL_VOLUMES].last[PostgresStorageConfiguration::JsonField::KIND] = "jolt"
      create_postgres_resource(project:, location_id: gcp_location.id).update(target_storage_configuration: configuration)
      gcp_network_volume.update(provider_id: "testvm-1", storage_configuration_id: configuration["id"])
      expect(disks_client).to receive(:get).and_return(Google::Cloud::Compute::V1::Disk.new(users: ["instances/testvm"], self_link: "x"))
      expect { nx.attach }.to hop("wait_inconsistent")
    end

    it "waits while the attachment still references the volume" do
      gcp_attachment
      expect { nx.destroy }.to nap(5)
    end

    it "drops a volume GCE never created" do
      gcp_attachment.destroy
      expect(disks_client).not_to receive(:get)
      expect { nx.destroy }.to exit({"msg" => "network volume destroyed"})
      expect(NetworkVolume[gcp_network_volume.id]).to be_nil
    end

    context "when destroying" do
      before do
        refresh_frame(nx, new_values: {"gcp_zone_name" => "us-central1-a"})
        gcp_attachment.destroy
        gcp_network_volume.update(provider_id: "testvm-1")
      end

      it "starts deleting the disk, after the attachment that named the zone" do
        expect(disks_client).to receive(:get).and_return(Google::Cloud::Compute::V1::Disk.new(users: []))
        expect(disks_client).to receive(:delete).with(project: "test-gcp-project", zone: "us-central1-a", disk: "testvm-1")
          .and_return(Google::Cloud::Compute::V1::Operation.new(name: "op-delete"))
        expect { nx.destroy }.to hop("wait_delete_op")
        expect(NetworkVolume[gcp_network_volume.id]).not_to be_nil
      end

      it "waits while the instance still holds the disk" do
        expect(disks_client).to receive(:get).and_return(Google::Cloud::Compute::V1::Disk.new(users: ["instances/testvm"]))
        expect(disks_client).not_to receive(:delete)
        expect { nx.destroy }.to nap(5)
      end

      it "treats a disk GCE has already removed as deleted" do
        expect(disks_client).to receive(:get).and_raise(Google::Cloud::NotFoundError.new("no such disk"))
        expect(disks_client).not_to receive(:delete)
        expect { nx.destroy }.to exit({"msg" => "network volume destroyed"})
      end

      describe "#wait_delete_op" do
        before { refresh_frame(nx, new_values: {"delete_disk" => {"name" => "op-delete", "scope" => "zone", "scope_value" => "us-central1-a"}}) }

        it "waits while GCE is still deleting the disk" do
          expect(zone_ops_client).to receive(:get).and_return(Google::Cloud::Compute::V1::Operation.new(status: :RUNNING))
          expect { nx.wait_delete_op }.to nap(5)
        end

        it "drops the row once the disk is gone" do
          expect(zone_ops_client).to receive(:get).and_return(Google::Cloud::Compute::V1::Operation.new(status: :DONE))
          expect { nx.wait_delete_op }.to exit({"msg" => "network volume destroyed"})
          expect(NetworkVolume[gcp_network_volume.id]).to be_nil
        end

        it "keeps the row while deletion has failed, so the disk is not orphaned" do
          expect(zone_ops_client).to receive(:get).and_return(failed_op)
          expect { nx.wait_delete_op }.to raise_error(RuntimeError, /GCE disk deletion failed: quota/)
          expect(NetworkVolume[gcp_network_volume.id]).not_to be_nil
        end
      end
    end
  end
end
