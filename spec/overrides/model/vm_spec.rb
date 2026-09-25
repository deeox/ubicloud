# frozen_string_literal: true

require_relative "../../model/spec_helper"

RSpec.describe Vm do
  let(:project) { Project.create(name: "test-project") }

  let(:location) {
    Location.create(name: "us-west-2", provider: "aws", project_id: project.id,
      display_name: "aws-us-west-2", ui_name: "AWS US West 2", visible: true)
  }

  let(:vm) { create_vm(project_id: project.id, location_id: location.id, name: "testvm") }

  def attach(disk_index, size_gib)
    nv = NetworkVolume.create(location_id: location.id, size_gib:)
    AwsVolume.create_with_id(nv, volume_type: "gp3")
    VmStorageVolume.create(vm_id: vm.id, disk_index:, size_gib:, boot: false, use_bdev_ubi: false, network_volume_id: nv.id)
    nv
  end

  describe "#network_volumes" do
    it "returns the volumes in attachment order" do
      second = attach(2, 32)
      first = attach(1, 256)

      expect(vm.network_volumes.map(&:id)).to eq([first.id, second.id])
    end

    it "is empty for a VM on local disks" do
      VmStorageVolume.create(vm_id: vm.id, disk_index: 0, size_gib: 30, boot: true, use_bdev_ubi: false)

      expect(vm.network_volumes).to be_empty
    end
  end
end
