# frozen_string_literal: true

RSpec.describe Prog::Vm::Nexus::PrependClassMethods do # rubocop:disable RSpec/SpecFilePathFormat
  let(:project) { Project.create(name: "test-prj") }

  let(:aws_location) {
    loc = Location.create(name: "us-west-2", provider: "aws", project_id: project.id,
      display_name: "aws-us-west-2", ui_name: "AWS US West 2", visible: true)
    LocationCredentialAws.create_with_id(loc, access_key: "test-access-key", secret_key: "test-secret-key")
    LocationAz.create(location_id: loc.id, az: "a", zone_id: "usw2-az1")
    loc
  }

  let(:gcp_location) { Location[name: "gcp-us-central1"] }

  def assemble(location, size, **volume)
    Prog::Vm::Nexus.assemble_with_sshable(
      project.id, location_id: location.id, name: "testvm", size:, arch: "arm64",
      unix_user: "test-user", boot_image: "ami-030c060f85668b37d",
      storage_volumes: [{encrypted: true, size_gib: 30}, {encrypted: true, size_gib: 64, **volume}],
    ).subject
  end

  it "creates and attaches an AWS volume when one is requested" do
    vm = assemble(aws_location, "m6gd.large", network_volume_type: "gp3", provisioned_iops: 4000)
    volume = vm.vm_storage_volumes.find { !it.boot }

    expect(volume.network_volume.size_gib).to eq 64
    expect(volume.network_volume.config).to be_a AwsVolume
    expect(volume.network_volume.config.provisioned_iops).to eq 4000
    expect(volume.network_volume.location_id).to eq aws_location.id
    expect(volume.network_volume.strand.label).to eq "start"
  end

  it "records the configuration and volume id the volume was provisioned for" do
    configuration = PostgresResource.build_storage_configuration("gp3", 64, nil, nil, cache: "bcache", vm_size: "m8gd.large")
    create_postgres_resource(project:, location_id: aws_location.id).update(target_storage_configuration: configuration)
    configuration = PostgresStorageConfiguration[configuration["id"]]
    vm = assemble(aws_location, "m6gd.large", network_volume_type: "gp3", storage_configuration_id: configuration.id, storage_configuration_volume: "data-0")
    network_volume = vm.vm_storage_volumes.find { !it.boot }.network_volume

    expect(network_volume.storage_configuration_id).to eq configuration.id
    expect(network_volume.storage_configuration_volume).to eq "data-0"
  end

  it "creates and attaches a GCP volume when one is requested" do
    vm = assemble(gcp_location, "c4a-standard-lssd-8", network_volume_type: "hyperdisk-balanced")
    volume = vm.vm_storage_volumes.find { !it.boot }

    expect(volume.network_volume.config).to be_a GcpVolume
    expect(volume.network_volume.config.volume_type).to eq "hyperdisk-balanced"
  end

  it "rejects a network volume type the location does not offer" do
    expect { assemble(gcp_location, "c4a-standard-lssd-8", network_volume_type: "gp3") }
      .to raise_error(Validation::ValidationFailed) { expect(it.details[:storage_volumes]).to include("gp3 is not available") }
    expect(NetworkVolume.count).to eq(0)
  end

  it "leaves local storage alone" do
    vm = assemble(aws_location, "m6gd.large")

    expect(vm.vm_storage_volumes.map(&:network_volume_id)).to all(be_nil)
    expect(NetworkVolume.count).to eq 0
  end
end
