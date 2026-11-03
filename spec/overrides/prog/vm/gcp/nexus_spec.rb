# frozen_string_literal: true

RSpec.describe Prog::Vm::Gcp::Nexus::PrependMethods do # rubocop:disable RSpec/SpecFilePathFormat
  subject(:nx) { Prog::Vm::Gcp::Nexus.new(st) }

  let(:project) { Project.create(name: "test-prj") }

  let(:location) {
    Location.create(name: "us-central1", provider: "gcp", project_id: project.id,
      display_name: "gcp-us-central1", ui_name: "GCP US Central 1", visible: true)
  }

  let(:vm) { create_vm(project_id: project.id, location_id: location.id, name: "testvm") }

  let(:st) { Strand.create_with_id(vm, prog: "Vm::Gcp::Nexus", label: "wait_sshable") }

  let(:data_volume) {
    nv = NetworkVolume.create(location_id: location.id, size_gib: 256)
    GcpVolume.create_with_id(nv, volume_type: "hyperdisk-balanced")
    VmStorageVolume.create(vm_id: vm.id, disk_index: 1, size_gib: 256, boot: false, use_bdev_ubi: false, network_volume_id: nv.id)
    Strand.create_with_id(nv, prog: "Storage::GcpNetworkVolumeNexus", label: "attach")
    nv
  }

  before { data_volume }

  describe "#wait_sshable" do
    it "waits while the disk is still attaching" do
      expect { nx.wait_sshable }.to nap(2)
    end

    it "runs upstream once the disk is attached" do
      data_volume.strand.update(label: "wait_consistent")

      expect { nx.wait_sshable }.to hop("create_billing_record")
    end
  end
end
