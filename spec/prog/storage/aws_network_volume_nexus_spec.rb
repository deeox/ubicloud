# frozen_string_literal: true

require "aws-sdk-ec2"
require "google/cloud/compute/v1"

RSpec.describe Prog::Storage::AwsNetworkVolumeNexus do
  subject(:nx) { described_class.new(network_volume.strand) }

  let(:project) { Project.create(name: "test-prj") }

  let(:location) {
    Location.create(name: "us-west-2", provider: "aws", project_id: project.id,
      display_name: "aws-us-west-2", ui_name: "AWS US West 2", visible: true)
  }

  let(:location_credential) {
    loc = LocationCredentialAws.create_with_id(location, access_key: "test-access-key", secret_key: "test-secret-key")
    LocationAz.create(location_id: loc.id, az: "a", zone_id: "usw2-az1")
    loc
  }

  let(:storage_volumes) {
    [{encrypted: true, size_gib: 30}, {encrypted: true, size_gib: 64, network_volume_type: "gp3", provisioned_iops: 5000, provisioned_throughput_mibps: 250}]
  }

  let(:vm) {
    location_credential
    Prog::Vm::Nexus.assemble_with_sshable(project.id,
      location_id: location.id, unix_user: "test-user-aws", boot_image: "ami-030c060f85668b37d",
      name: "testvm", size: "m6gd.large", arch: "arm64", storage_volumes:).subject
  }

  let(:attachment) { vm.vm_storage_volumes_dataset.first(disk_index: 1) }
  let(:network_volume) { attachment.network_volume }
  let(:client) { Aws::EC2::Client.new(stub_responses: true) }

  before do
    allow(Aws::EC2::Client).to receive(:new).with(credentials: anything, region: "us-west-2").and_return(client)
  end

  # Record the volume's storage configuration through a Postgres resource.
  # If given, the block modifies the data device before recording.
  def provision_for(configuration)
    yield configuration[PostgresStorageConfiguration::JsonField::LOGICAL_VOLUMES].last if block_given?
    create_postgres_resource(project:, location_id: location.id).update(target_storage_configuration: configuration)
    network_volume.update(storage_configuration_id: configuration["id"])
  end

  def bcache = PostgresStorageConfiguration.bcache_spec(PostgresStorageConfiguration::LocalDisks.new(1, 237), volume_type: "gp3", size_gib: 64, iops: 3000, throughput_mibps: 125)

  describe "#start" do
    before { NicAwsResource.create_with_id(vm.user_nic, network_interface_id: "eni-1", subnet_id: "subnet-1", subnet_az: "a") }

    it "waits for the instance, since a capacity retry can still move it to another zone" do
      expect { nx.start }.to nap(2)
    end

    it "creates the volume once the instance is launched" do
      AwsInstance.create_with_id(vm, instance_id: "i-0123456789abcdefg")
      expect { nx.start }.to hop("create")
    end
  end

  describe "#create" do
    before { NicAwsResource.create_with_id(vm.user_nic, network_interface_id: "eni-1", subnet_id: "subnet-1", subnet_az: "a") }

    it "creates the volume in the NIC's zone at the requested settings" do
      expect(client).to receive(:create_volume).with(hash_including(availability_zone: "us-west-2a", size: 64, volume_type: "gp3", iops: 5000, throughput: 250, encrypted: true)).and_return(Aws::EC2::Types::Volume.new(volume_id: "vol-0abc123"))
      expect { nx.create }.to hop("attach")
      expect(network_volume.reload.provider_id).to eq("vol-0abc123")
    end

    it "leaves an already-created volume alone" do
      network_volume.update(provider_id: "vol-0abc123")
      expect(client).not_to receive(:create_volume)
      expect { nx.create }.to hop("attach")
    end

    it "omits throughput for a volume type that derives it" do
      AwsVolume[network_volume.id].update(volume_type: "io2", provisioned_throughput_mibps: nil)
      expect(client).to receive(:create_volume).with(hash_excluding(:throughput)).and_return(Aws::EC2::Types::Volume.new(volume_id: "vol-0abc123"))
      expect { nx.create }.to hop("attach")
    end
  end

  describe "#attach" do
    before do
      NicAwsResource.create_with_id(vm.user_nic, network_interface_id: "eni-1", subnet_id: "subnet-1", subnet_az: "a")
      AwsInstance.create_with_id(vm, instance_id: "i-0123456789abcdefg")
      network_volume.update(provider_id: "vol-0abc123")
    end

    it "attaches an available volume at the attachment's device name" do
      client.stub_responses(:describe_volumes, {volumes: [{volume_id: "vol-0abc123", state: "available"}]})
      expect(client).to receive(:attach_volume).with(device: "/dev/sdg", instance_id: "i-0123456789abcdefg", volume_id: "vol-0abc123")
      expect { nx.attach }.to nap(2)
    end

    it "names attachments past /dev/sdz with EC2's two-letter names, as 64 stripes need" do
      client.stub_responses(:describe_volumes, {volumes: [{volume_id: "vol-0abc123", state: "available"}]})
      {20 => "/dev/sdz", 21 => "/dev/xvdbb", 45 => "/dev/xvdbz", 46 => "/dev/xvdca", 64 => "/dev/xvdcs"}.each do |disk_index, device|
        attachment.update(disk_index:)
        expect(client).to receive(:attach_volume).with(device:, instance_id: "i-0123456789abcdefg", volume_id: "vol-0abc123")
        expect { described_class.new(network_volume.strand).attach }.to nap(2)
      end
    end

    it "tolerates losing the attach race" do
      client.stub_responses(:describe_volumes, {volumes: [{volume_id: "vol-0abc123", state: "available"}]})
      expect(client).to receive(:attach_volume).and_raise(Aws::EC2::Errors::VolumeInUse.new(nil, "in use"))
      expect { nx.attach }.to nap(2)
    end

    describe "once the volume is in use" do
      before { client.stub_responses(:describe_volumes, {volumes: [{volume_id: "vol-0abc123", state: "in-use"}]}) }

      it "waits as consistent with no cache" do
        expect { nx.attach }.to hop("wait_consistent")
      end

      it "waits as consistent behind bcache write-through" do
        provision_for(bcache)
        expect { nx.attach }.to hop("wait_consistent")
      end

      it "waits as inconsistent behind bcache in any other mode" do
        provision_for(bcache) { it[PostgresStorageConfiguration::JsonField::PROFILE] = "writeback" }
        expect { nx.attach }.to hop("wait_inconsistent")
      end

      it "waits as inconsistent behind any other cache" do
        provision_for(bcache) { it[PostgresStorageConfiguration::JsonField::KIND] = "jolt" }
        expect { nx.attach }.to hop("wait_inconsistent")
      end
    end

    it "waits through any other state" do
      client.stub_responses(:describe_volumes, {volumes: [{volume_id: "vol-0abc123", state: "creating"}]})
      expect { nx.attach }.to nap(2)
    end
  end

  describe "#wait_consistent" do
    it "idles" do
      expect { nx.wait_consistent }.to nap(30)
    end
  end

  describe "#wait_inconsistent" do
    it "idles" do
      expect { nx.wait_inconsistent }.to nap(30)
    end

    it "leaves any label for destroy when asked, even mid-provisioning" do
      network_volume.strand.update(label: "attach")
      network_volume.incr_destroy
      expect { nx.before_run }.to hop("destroy")
    end
  end

  describe "#destroy" do
    it "waits while the attachment still references it" do
      attachment
      expect { nx.destroy }.to nap(5)
    end

    it "deletes the provider volume and the row" do
      attachment.destroy
      network_volume.update(provider_id: "vol-0abc123")
      expect(client).to receive(:delete_volume).with(volume_id: "vol-0abc123")
      expect { nx.destroy }.to exit({"msg" => "network volume destroyed"})
      expect(NetworkVolume[network_volume.id]).to be_nil
    end

    it "drops a volume the provider never created" do
      attachment.destroy
      expect(client).not_to receive(:delete_volume)
      expect { nx.destroy }.to exit({"msg" => "network volume destroyed"})
    end

    it "waits for the instance to finish detaching" do
      attachment.destroy
      network_volume.update(provider_id: "vol-0abc123")
      expect(client).to receive(:delete_volume).and_raise(Aws::EC2::Errors::VolumeInUse.new(nil, "in use"))
      expect { nx.destroy }.to nap(5)
    end

    it "accepts a volume that is already gone" do
      attachment.destroy
      network_volume.update(provider_id: "vol-0abc123")
      expect(client).to receive(:delete_volume).and_raise(Aws::EC2::Errors::InvalidVolumeNotFound.new(nil, "gone"))
      expect { nx.destroy }.to exit({"msg" => "network volume destroyed"})
    end
  end
end
