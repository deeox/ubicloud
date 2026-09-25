# frozen_string_literal: true

RSpec.describe Prog::Storage::NetworkVolumeNexus do
  let(:project) { Project.create(name: "test-prj") }

  def volume_in(location)
    NetworkVolume.create(location_id: location.id, size_gib: 64)
  end

  describe ".assemble" do
    it "rejects a volume that does not exist" do
      expect { described_class.assemble(NetworkVolume.generate_uuid) }.to raise_error(RuntimeError, "No existing network volume")
    end

    it "runs an EBS volume on the AWS state machine" do
      location = Location.create(name: "us-west-2", provider: "aws", project_id: project.id, display_name: "aws-us-west-2", ui_name: "AWS US West 2", visible: true)
      strand = described_class.assemble(volume_in(location).id)
      expect(strand.prog).to eq("Storage::AwsNetworkVolumeNexus")
      expect(strand.label).to eq("start")
    end

    it "runs a Hyperdisk volume on the GCE state machine" do
      strand = described_class.assemble(volume_in(Location[name: "gcp-us-central1"]).id)
      expect(strand.prog).to eq("Storage::GcpNetworkVolumeNexus")
    end

    it "refuses a provider without network volumes" do
      expect { described_class.assemble(volume_in(Location[Location::HETZNER_FSN1_ID]).id) }.to raise_error(RuntimeError, "No network volumes on metal")
    end
  end
end
