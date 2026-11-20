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

  describe ".size_metadata" do
    let(:m8gd_profile) { {volume_type: "gp3", iops: 3600, throughput_mibps: 125, min_size_gib: 118, max_size_gib: 1888} }

    it "offers only local NVMe without the network storage flag" do
      expect(described_class.size_metadata(project, aws_location, "m8gd.large")).to eq(offered_with_nvme_storage: true, offered_with_network_storage: false)
    end

    it "offers network storage and its profile with the flag" do
      project.set_ff_postgres_network_backed_storage(true)
      expect(described_class.size_metadata(project, aws_location, "m8gd.large")).to eq(offered_with_nvme_storage: true, offered_with_network_storage: true, network_storage: m8gd_profile)
    end

    it "offers network storage without a profile where none covers the location's volume types" do
      project.set_ff_postgres_network_backed_storage(true)
      expect(described_class.size_metadata(project, Location[name: "gcp-us-central1"], "c4a-standard-lssd-8")).to eq(offered_with_nvme_storage: true, offered_with_network_storage: true)
    end

    it "offers no network storage where the location has no volume types" do
      project.set_ff_postgres_network_backed_storage(true)
      expect(described_class.size_metadata(project, Location[Location::HETZNER_FSN1_ID], "standard-2")).to eq(offered_with_nvme_storage: true, offered_with_network_storage: false)
    end

    it "follows the storage kinds the family's config offers" do
      project.set_ff_postgres_network_backed_storage(true)
      stub_family_storage("m8gd", offered_with_nvme_storage: false)
      expect(described_class.size_metadata(project, aws_location, "m8gd.large")).to eq(offered_with_nvme_storage: false, offered_with_network_storage: true, network_storage: m8gd_profile)

      stub_family_storage("m8gd", offered_with_nvme_storage: true, offered_with_network_storage: false)
      expect(described_class.size_metadata(project, aws_location, "m8gd.large")).to eq(offered_with_nvme_storage: true, offered_with_network_storage: false)
    end
  end

  describe ".family_allows?" do
    it "offers m6idn and m8idb on EBS only, and every other AWS Postgres family on both kinds" do
      aws_families = Option::POSTGRES_FAMILY_OPTIONS.each_key.select { Option::AWS_FAMILY_OPTIONS.include?(it) }
      expect(aws_families.reject { described_class.family_allows?(it, network_storage: false) }).to contain_exactly("m6idn", "m8idb")
      expect(aws_families.reject { described_class.family_allows?(it, network_storage: true) }).to be_empty
    end

    it "reads each storage kind from the family's config" do
      stub_family_storage("m8id", offered_with_nvme_storage: false)
      expect([false, true].map { described_class.family_allows?("m8id", network_storage: it) }).to eq([false, true])
    end

    it "leaves families from other providers unrestricted" do
      expect(described_class.family_allows?("c4-standard-lssd", network_storage: true)).to be true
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
      expect(described_class.local_disks("c4a-standard-lssd-16").to_a).to eq([4, 375 * 1.073741824])
      expect(described_class.local_disks("n2-highmem-8xlssd-8").to_a).to eq([8, 375 * 1.073741824])
    end
  end

  describe ".validate_volume_config" do
    it "accepts a stripe whose shares are each within the provider's limits" do
      expect { described_class.validate_volume_config("gp3", 4 * 65_536, nil, nil, stripes: 4) }.not_to raise_error
    end

    it "applies the provider's limits to each striped volume's share" do
      expect { described_class.validate_volume_config("gp3", 4 * 65_536 + 1, nil, nil, stripes: 4) }
        .to raise_error(Validation::ValidationFailed) { |e|
          expect(e.details[:network_volume_size_gib]).to eq("Each of 4 striped volumes: Size for gp3 must be between 1 and 65536 GiB.")
        }
    end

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

    it "lets a volume too small for the ratio take the IOPS its type includes" do
      expect { described_class.validate_volume_config("gp3", 4, 3000, nil) }.not_to raise_error
      expect { described_class.validate_volume_config("gp3", 4, 3001, nil) }.to raise_error Validation::ValidationFailed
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

    describe "jolt's default layout" do
      before { project.set_ff_postgres_jolt_cache(true) }

      def volumes(size: "m8gd.16xlarge", size_gib: 8000, iops: nil, throughput_mibps: nil, cache: "jolt", fixed_stripes: nil)
        configuration = described_class.requested_configuration(storage_type: "gp3", size_gib:, iops:, throughput_mibps:, cache:,
          location:, project:, size:, fixed_stripes:)
        PostgresStorageConfiguration.network_volume_specs(configuration).map { it.slice("size_gib", "iops", "throughput_mibps") }
      end

      it "stripes a new resource by the instance's limits and provisions each stripe by default" do
        expect(volumes(size: "m8gd.8xlarge")).to eq(Array.new(16) { {"size_gib" => 500, "iops" => 4375, "throughput_mibps" => 131} })
      end

      it "refuses a layout past the stripes the image assembles" do
        # m8gd.16xlarge's baseline takes 32 stripes.
        expect { volumes }.to raise_error(Validation::ValidationFailed) { expect(it.details).to eq(size: "jolt in this image stripes across at most 16 volumes, not the 32 this layout takes") }
      end

      it "provisions by default only what the request leaves out" do
        expect(volumes(size: "m8gd.8xlarge", iops: 96_000).first).to eq({"size_gib" => 500, "iops" => 6000, "throughput_mibps" => 131})
      end

      it "accepts explicit IOPS on stripes too small for gp3's per-GiB ratio" do
        expect(volumes(size: "m8gd.8xlarge", size_gib: 32, iops: 48_000)).to eq(Array.new(16) { {"size_gib" => 2, "iops" => 3000, "throughput_mibps" => 131} })
      end

      it "keeps a resource's stripes, and with them what it asks for" do
        expect(volumes(fixed_stripes: 2)).to eq(Array.new(2) { {"size_gib" => 4000, "iops" => nil, "throughput_mibps" => nil} })
      end

      it "keeps a resource's chunk size" do
        configuration = described_class.requested_configuration(storage_type: "gp3", size_gib: 8000, iops: nil, throughput_mibps: nil, cache: "jolt",
          location:, project:, size: "m8gd.16xlarge", fixed_stripes: 8, chunk_n: 16)
        expect(PostgresStorageConfiguration.data_device_spec(configuration)["chunk_n"]).to eq(16)
      end

      it "refuses more stripes than the instance can attach" do
        expect { volumes(size: "m8gd.large", fixed_stripes: 32) }.to raise_error(Validation::ValidationFailed) { expect(it.details).to eq(size: "m8gd.large attaches at most 31 network volumes, not the 32 this layout takes") }
      end

      it "fronts bcache with one volume" do
        expect(volumes(cache: nil)).to eq([{"size_gib" => 8000, "iops" => nil, "throughput_mibps" => nil}])
      end
    end
  end
end
