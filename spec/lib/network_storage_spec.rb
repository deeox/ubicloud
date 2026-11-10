# frozen_string_literal: true

RSpec.describe NetworkStorage do
  let(:project) { Project.create(name: "test-prj") }
  let(:aws_location) { Location.create(name: "nvt-aws", provider: "aws", project_id: project.id, display_name: "nvt-aws", ui_name: "nvt-aws", visible: true) }

  describe ".volume_types" do
    it "offers EBS types on AWS" do
      expect(described_class.volume_types(aws_location)).to eq(["gp3", "io2"])
    end

    it "offers Hyperdisk on GCP" do
      expect(described_class.volume_types(Location[name: "gcp-us-central1"])).to eq(["hyperdisk-balanced"])
    end

    it "offers nothing elsewhere" do
      expect(described_class.volume_types(Location[Location::HETZNER_FSN1_ID])).to be_empty
    end
  end

  describe "SIZE_PROFILES" do
    it "covers every AWS PostgreSQL size" do
      aws_sizes = Option::POSTGRES_SIZE_OPTIONS.each_value.select { Option::AWS_FAMILY_OPTIONS.include?(it.family) }.map(&:name)

      expect(described_class::SIZE_PROFILES.fetch("gp3").keys).to match_array(aws_sizes)
    end

    it "derives each profile from the EBS baseline, NVMe size, and gp3 limits" do
      profiles = described_class::SIZE_PROFILES.fetch("gp3").slice(
        "m8gd.large", "m8gd.xlarge", "c6gd.4xlarge", "i8g.large", "i8ge.12xlarge", "r8gd.16xlarge", "i8ge.48xlarge",
      ).transform_values { [it.iops, it.throughput_mibps, it.min_size_gib, it.max_size_gib] }

      expect(profiles).to eq(
        "m8gd.large" => [3600, 125, 118, 1888],
        "m8gd.xlarge" => [6000, 149, 237, 3792],
        "c6gd.4xlarge" => [20_000, 566, 950, 15_200],
        "i8g.large" => [3000, 125, 468, 7488],
        "i8ge.12xlarge" => [60_000, 1788, 30_000, 65_536],
        "r8gd.16xlarge" => [80_000, 2000, 3800, 60_800],
        "i8ge.48xlarge" => [80_000, 2000, 65_536, 65_536],
      )
    end

    it "keeps every profile valid at both ends of its size range" do
      described_class::SIZE_PROFILES.each do |volume_type, by_size|
        by_size.each_value do |profile|
          expect(profile.min_size_gib).to be >= Config.postgres_network_volume_min_size_gib
          [profile.min_size_gib, profile.max_size_gib].each do |size_gib|
            described_class.validate_volume_config(volume_type, size_gib, profile.iops, profile.throughput_mibps)
          end
        end
      end
    end
  end

  def stub_family_storage(family, **kinds)
    config = Option::AWS_FAMILY_VM_CONFIG
    stub_const("Option::AWS_FAMILY_VM_CONFIG", config.merge(family => config.fetch(family).merge(kinds)))
  end

  describe ".storage_types" do
    it "offers only local NVMe without the network storage flag" do
      expect(described_class.storage_types(project, aws_location, "m8gd.large")).to eq(["local-nvme"])
    end

    it "adds the location's volume types with the flag" do
      project.set_ff_postgres_network_backed_storage(true)
      expect(described_class.storage_types(project, aws_location, "m8gd.large")).to eq(["local-nvme", "gp3", "io2"])
      expect(described_class.storage_types(project, Location[name: "gcp-us-central1"], "c4a-standard-8")).to eq(["local-nvme", "hyperdisk-balanced"])
      expect(described_class.storage_types(project, Location[Location::HETZNER_FSN1_ID], "standard-2")).to eq(["local-nvme"])
    end

    it "leaves out the storage kinds the family's config turns off" do
      project.set_ff_postgres_network_backed_storage(true)
      stub_family_storage("m8gd", nvme_storage: false)
      expect(described_class.storage_types(project, aws_location, "m8gd.large")).to eq(["gp3", "io2"])
      stub_family_storage("m8gd", ebs_storage: false)
      expect(described_class.storage_types(project, aws_location, "m8gd.large")).to eq(["local-nvme"])
    end
  end

  describe ".size_metadata" do
    it "lists only the storage types without the network storage flag" do
      expect(described_class.size_metadata(project, aws_location, "m8gd.large")).to eq(storage_types: ["local-nvme"])
    end

    it "has no profile for sizes without one" do
      project.set_ff_postgres_network_backed_storage(true)
      expect(described_class.size_metadata(project, Location[Location::HETZNER_FSN1_ID], "standard-2")).to eq(storage_types: ["local-nvme"])
    end

    it "has no profile where the location cannot provision the profile's volume type" do
      project.set_ff_postgres_network_backed_storage(true)
      expect(described_class.size_metadata(project, Location[name: "gcp-us-central1"], "m8gd.large")).not_to have_key(:network_storage)
    end

    it "lists the profile of the first volume type with the flag" do
      project.set_ff_postgres_network_backed_storage(true)
      expect(described_class.size_metadata(project, aws_location, "m8gd.large")).to eq(
        storage_types: ["local-nvme", "gp3", "io2"],
        network_storage: {volume_type: "gp3", iops: 3600, throughput_mibps: 125, min_size_gib: 118, max_size_gib: 1888},
      )
    end

    it "has no profile when the family's config turns EBS off" do
      project.set_ff_postgres_network_backed_storage(true)
      stub_family_storage("m8gd", ebs_storage: false)
      expect(described_class.size_metadata(project, aws_location, "m8gd.large")).to eq(storage_types: ["local-nvme"])
    end
  end

  describe ".family_allows?" do
    it "offers every AWS Postgres family on both storage kinds" do
      aws_families = Option::POSTGRES_FAMILY_OPTIONS.each_key.select { Option::AWS_FAMILY_OPTIONS.include?(it) }
      expect(aws_families.reject { described_class.family_allows?(it, network: false) }).to be_empty
      expect(aws_families.reject { described_class.family_allows?(it, network: true) }).to be_empty
    end

    it "reads each storage kind from the family's config" do
      stub_family_storage("m8id", nvme_storage: false)
      expect([false, true].map { described_class.family_allows?("m8id", network: it) }).to eq([false, true])
    end

    it "leaves families from other providers unrestricted" do
      expect(described_class.family_allows?("c4-standard", network: true)).to be true
    end
  end

  describe ".family_offered?" do
    it "offers an EBS-only family only to projects with network storage" do
      stub_family_storage("m8id", nvme_storage: false)
      expect(described_class.family_offered?(project, "m8id")).to be false
      project.set_ff_postgres_network_backed_storage(true)
      expect(described_class.family_offered?(project, "m8id")).to be true
    end

    it "offers an NVMe family without network storage" do
      stub_family_storage("m8id", ebs_storage: false)
      expect(described_class.family_offered?(project, "m8id")).to be true
    end
  end

  describe ".local_disks" do
    it "reads one disk holding all of a single-disk type's local storage" do
      expect(described_class.local_disks("m8gd.4xlarge").to_a).to eq([1, 950])
    end

    it "reads the disks of a type whose storage spans several" do
      expect(described_class.local_disks("m8gd.12xlarge").to_a).to eq([3, 950])
    end

    it "finds none on a metal size" do
      expect(described_class.local_disks("standard-2")).to be_nil
    end

    it "counts GCP local SSDs by shape" do
      expect(described_class.local_disks("c4a-standard-16").to_a).to eq([4, 375 * 1.073741824])
      expect(described_class.local_disks("n2-highmem-4xssd-8").to_a).to eq([8, 375 * 1.073741824])
    end
  end

  describe ".validate_volume_config" do
    it "succeeds when no configuration is requested" do
      expect { described_class.validate_volume_config("gp3", 256, nil, nil) }.not_to raise_error
    end

    it "accepts the gp3 ceiling" do
      expect { described_class.validate_volume_config("gp3", 4096, 80_000, 2000) }.not_to raise_error
    end

    it "bounds size by the volume type's limits" do
      expect { described_class.validate_volume_config("gp3", 65_537, nil, nil) }
        .to raise_error(Validation::ValidationFailed) { |e|
          expect(e.details[:network_volume_size_gib]).to eq("Size for gp3 must be between 1 and 65536 GiB.")
        }
      expect { described_class.validate_volume_config("gp3", 1, nil, nil) }.not_to raise_error
      expect { described_class.validate_volume_config("gp3", 65_536, nil, nil) }.not_to raise_error
      expect { described_class.validate_volume_config("gp3", 0, nil, nil) }.to raise_error Validation::ValidationFailed
      expect { described_class.validate_volume_config("io2", 3, nil, nil) }.to raise_error Validation::ValidationFailed
      expect { described_class.validate_volume_config("io2", 4, nil, nil) }.not_to raise_error
      expect { described_class.validate_volume_config("hyperdisk-balanced", 5, nil, nil) }.to raise_error Validation::ValidationFailed
      expect { described_class.validate_volume_config("hyperdisk-balanced", 6, nil, nil) }.not_to raise_error
    end

    it "rejects a missing size, which the storage volume path can reach" do
      expect { described_class.validate_volume_config("gp3", nil, nil, nil) }.to raise_error Validation::ValidationFailed
    end

    it "fails for an unsupported volume type" do
      expect { described_class.validate_volume_config("gp2", 256, nil, nil) }.to raise_error Validation::ValidationFailed
    end

    it "fails when iops falls outside the type's range" do
      expect { described_class.validate_volume_config("gp3", 4096, 2999, nil) }.to raise_error Validation::ValidationFailed
      expect { described_class.validate_volume_config("gp3", 4096, 80_001, nil) }.to raise_error Validation::ValidationFailed
    end

    it "fails when iops exceeds the per GiB ratio for the volume's size" do
      expect { described_class.validate_volume_config("gp3", 32, 16_001, nil) }.to raise_error Validation::ValidationFailed
      expect { described_class.validate_volume_config("gp3", 32, 16_000, nil) }.not_to raise_error
    end

    it "fails when throughput is set for a type that derives it" do
      expect { described_class.validate_volume_config("io2", 256, 8000, 500) }.to raise_error Validation::ValidationFailed
      expect { described_class.validate_volume_config("io2", 256, 8000, nil) }.not_to raise_error
    end

    it "fails when throughput falls outside the type's range" do
      expect { described_class.validate_volume_config("gp3", 4096, nil, 124) }.to raise_error Validation::ValidationFailed
      expect { described_class.validate_volume_config("gp3", 4096, 8000, 2001) }.to raise_error Validation::ValidationFailed
    end

    it "fails when throughput exceeds the MiB/s per IOPS ratio" do
      expect { described_class.validate_volume_config("gp3", 4096, 3000, 751) }.to raise_error Validation::ValidationFailed
      expect { described_class.validate_volume_config("gp3", 4096, 3000, 750) }.not_to raise_error
    end

    it "applies the ratio to the baseline IOPS when none was requested" do
      expect { described_class.validate_volume_config("gp3", 4096, nil, 1000) }.to raise_error Validation::ValidationFailed
      expect { described_class.validate_volume_config("gp3", 4096, nil, 750) }.not_to raise_error
    end

    it "bounds hyperdisk throughput on both sides by IOPS" do
      expect { described_class.validate_volume_config("hyperdisk-balanced", 4096, 3000, 2400) }.to raise_error Validation::ValidationFailed
      expect { described_class.validate_volume_config("hyperdisk-balanced", 4096, 9600, 2400) }.not_to raise_error
      expect { described_class.validate_volume_config("hyperdisk-balanced", 4096, 160_000, 624) }.to raise_error Validation::ValidationFailed
      expect { described_class.validate_volume_config("hyperdisk-balanced", 4096, 160_000, 625) }.not_to raise_error
    end

    it "applies the baseline throughput when none was requested" do
      expect { described_class.validate_volume_config("hyperdisk-balanced", 4096, 160_000, nil) }.to raise_error Validation::ValidationFailed
      expect { described_class.validate_volume_config("hyperdisk-balanced", 4096, 160_000, 625) }.not_to raise_error
    end

    it "holds hyperdisk to 500 IOPS per GiB" do
      expect { described_class.validate_volume_config("hyperdisk-balanced", 32, 16_001, 140) }.to raise_error Validation::ValidationFailed
      expect { described_class.validate_volume_config("hyperdisk-balanced", 32, 16_000, 140) }.not_to raise_error
    end
  end

  describe ".requested_configuration" do
    let(:location) { Location.create(name: "us-west-2", provider: "aws", project_id: project.id, display_name: "aws-us-west-2", ui_name: "aws-us-west-2", visible: true) }

    before { project.set_ff_postgres_network_backed_storage(true) }

    def request(cache)
      described_class.requested_configuration(storage_type: "gp3", size_gib: 100, iops: nil, throughput_mibps: nil, cache:,
        location:, project:, size: "m8gd.large")
    end

    it "refuses jolt where the project lacks the jolt flag" do
      expect { request("jolt") }
        .to raise_error(Validation::ValidationFailed) { expect(it.details[:tags]).to eq("jolt is not available for this project") }
    end

    it "builds jolt with the jolt flag, and bcache without it" do
      expect(PostgresStorageConfiguration.cache_kind(request(nil))).to eq("bcache")
      project.set_ff_postgres_jolt_cache(true)
      expect(PostgresStorageConfiguration.cache_kind(request("jolt"))).to eq("jolt")
    end
  end
end
