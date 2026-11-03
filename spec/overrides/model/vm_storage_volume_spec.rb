# frozen_string_literal: true

require_relative "../../model/spec_helper"

RSpec.describe VmStorageVolume::PrependMethods do # rubocop:disable RSpec/SpecFilePathFormat
  let(:project) { Project.create(name: "test-project") }

  describe "#device_path" do
    it "names an attached AWS volume by its EBS serial" do
      location = Location.create(name: "us-west-2", provider: "aws", project_id: project.id, display_name: "aws-us-west-2", ui_name: "AWS US West 2", visible: true)
      vm = Vm.new_with_id(location:)
      nv = NetworkVolume.create(location_id: location.id, size_gib: 64, provider_id: "vol-0def456")
      expect(VmStorageVolume.new(disk_index: 2, vm:, network_volume: nv).device_path)
        .to eq("/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_vol0def456")
    end

    it "falls through to the instance store when no volume is attached" do
      location = Location.create(name: "us-east-1", provider: "aws", project_id: project.id, display_name: "aws-us-east-1", ui_name: "AWS US East 1", visible: true)
      vm = Vm.new_with_id(location:)

      expect(VmStorageVolume.new(disk_index: 2, vm:).device_path).to eq("/dev/nvme2n1")
    end

    it "names an attached GCP volume as a persistent disk" do
      location = Location.create(name: "us-central1", provider: "gcp", project_id: project.id, display_name: "gcp-us-central1", ui_name: "GCP US Central 1", visible: true)
      vm = Vm.new_with_id(location:)
      nv = NetworkVolume.create(location_id: location.id, size_gib: 32, provider_id: "pg-data-2")
      GcpVolume.create_with_id(nv, volume_type: "hyperdisk-balanced")

      expect(VmStorageVolume.new(disk_index: 2, vm:, network_volume: nv).device_path)
        .to eq("/dev/disk/by-id/google-persistent-disk-2")
    end

    it "falls through to the local SSD when no volume is attached" do
      location = Location.create(name: "us-east1", provider: "gcp", project_id: project.id, display_name: "gcp-us-east1", ui_name: "GCP US East 1", visible: true)
      vm = Vm.new_with_id(location:)

      expect(VmStorageVolume.new(disk_index: 3, vm:, boot: false).device_path).to eq("/dev/disk/by-id/google-local-nvme-ssd-2")
    end
  end

  it "asks the network volume to destroy itself with the attachment" do
    location = Location.create(name: "us-west-1", provider: "aws", project_id: project.id, display_name: "aws-us-west-1", ui_name: "AWS US West 1", visible: true)
    nv = NetworkVolume.create(location_id: location.id, size_gib: 64)
    AwsVolume.create_with_id(nv, volume_type: "gp3")
    Strand.create_with_id(nv, prog: "Storage::AwsNetworkVolumeNexus", label: "wait_consistent")
    vm = create_vm(location_id: location.id)
    vol = VmStorageVolume.create(vm_id: vm.id, boot: false, size_gib: 64, disk_index: 1, network_volume_id: nv.id)

    vol.destroy
    # The volume row must survive until its strand deletes the provider volume.
    expect(nv.reload.destroy_set?).to be true
    expect(NetworkVolume[nv.id]).not_to be_nil
  end

  it "leaves a local attachment alone" do
    vm = create_vm
    vol = VmStorageVolume.create(vm_id: vm.id, boot: false, size_gib: 64, disk_index: 1)

    expect { vol.destroy }.not_to raise_error
  end
end
