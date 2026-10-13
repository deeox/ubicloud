# frozen_string_literal: true

RSpec.describe NetworkStorage do
  let(:project) { Project.create(name: "test-prj") }

  describe ".volume_types" do
    it "offers EBS types on AWS" do
      location = Location.create(name: "nvt-aws", provider: "aws", project_id: project.id, display_name: "nvt-aws", ui_name: "nvt-aws", visible: true)
      expect(described_class.volume_types(location)).to eq(["gp3", "io2"])
    end

    it "offers Hyperdisk on GCP" do
      expect(described_class.volume_types(Location[name: "gcp-us-central1"])).to eq(["hyperdisk-balanced"])
    end

    it "offers nothing elsewhere" do
      expect(described_class.volume_types(Location[Location::HETZNER_FSN1_ID])).to be_empty
    end
  end

  describe "SIZE_PROFILES" do
    it "only lists AWS PostgreSQL sizes" do
      sizes = described_class::SIZE_PROFILES.values.flat_map(&:keys)

      expect(sizes.map { Option::POSTGRES_SIZE_OPTIONS.fetch(it).family }).to all(satisfy { Option::AWS_FAMILY_OPTIONS.include?(it) })
    end

    it "sets each minimum to twice the size's local NVMe storage" do
      expect(described_class::SIZE_PROFILES.fetch("gp3").transform_values(&:min_size_gib)).to eq(
        "m8gd.large" => 236, "m8gd.xlarge" => 474, "m8gd.2xlarge" => 948, "m8gd.4xlarge" => 1900,
        "m8gd.8xlarge" => 3800, "m8gd.12xlarge" => 5700, "m8gd.16xlarge" => 7600,
      )
    end

    it "keeps every profile valid at both ends of its size range" do
      described_class::SIZE_PROFILES.each do |volume_type, by_size|
        by_size.each_value do |profile|
          expect(profile.min_size_gib).to be >= Config.postgres_network_volume_min_size_gib
          [profile.min_size_gib, profile.max_size_gib].each do |size_gib|
            expect { described_class.validate_volume_config(volume_type, size_gib, profile.iops, profile.throughput_mibps) }.not_to raise_error
          end
        end
      end
    end
  end

  describe ".size_metadata" do
    it "is empty without the network storage flag" do
      expect(described_class.size_metadata(project, "m8gd.large")).to eq({})
    end

    it "is empty for sizes without a profile" do
      project.set_ff_postgres_network_backed_storage(true)
      expect(described_class.size_metadata(project, "standard-2")).to eq({})
    end

    it "lists the profile per volume type with the flag" do
      project.set_ff_postgres_network_backed_storage(true)
      expect(described_class.size_metadata(project, "m8gd.large")).to eq(network_storage: {"gp3" => {iops: 3000, throughput_mibps: 125, min_size_gib: 236, max_size_gib: 1024}})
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
end
