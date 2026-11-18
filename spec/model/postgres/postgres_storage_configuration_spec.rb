# frozen_string_literal: true

require_relative "../spec_helper"
require_relative "storage_configuration_grammar"

RSpec.describe PostgresStorageConfiguration do
  def bcache(count, size_gb)
    described_class.bcache_spec(described_class::LocalDisks.new(count, size_gb), volume_type: "gp3", size_gib: 1000, iops: 3000, throughput_mibps: 125)
  end

  def jolt(count, size_gb, profile: described_class::Profile::UNORDERED_WRITEBACK, stripes: 1)
    described_class.jolt_spec(described_class::LocalDisks.new(count, size_gb), volume_type: "gp3", size_gib: 1000, iops: 3000, throughput_mibps: 125, profile:, stripes:)
  end

  let(:one_disk) { bcache(1, 950) }

  describe ".data_device_spec" do
    it "finds the logical volume /dat is mounted on" do
      expect(described_class.data_device_spec(one_disk).slice("kind", "profile")).to eq("kind" => "bcache", "profile" => "writethrough")
    end

    it "finds none when /dat is mounted on no logical volume" do
      expect(described_class.data_device_spec(one_disk.merge("mounts" => {"/wal" => "wal", "/dat" => "data-0"}))).to be_nil
    end

    it "finds none without a configuration" do
      expect(described_class.data_device_spec(nil)).to be_nil
    end
  end

  describe ".bcache_spec" do
    it "splits a single local disk into /wal and the cache" do
      expect(one_disk.slice("kind", "version", "partitions", "mounts")).to eq(
        "kind" => "storage_configuration", "version" => 2,
        "partitions" => [
          {"id" => "wal", "on" => "nvme0", "size" => {"share" => 0.25, "min_gib" => 16}},
          {"id" => "cache-dev", "on" => "nvme0", "size" => "rest"},
        ],
        "mounts" => {"/wal" => "wal", "/dat" => "dat"},
      )
      expect(one_disk["volumes"].first).to eq("id" => "nvme0", "kind" => "local_disk", "disk" => 0)
      StorageConfigurationGrammar.validate!(one_disk)
    end

    it "stripes the cache over the first disk's remainder and the other disks" do
      config = bcache(3, 950)
      expect(config["partitions"].first["size"]).to eq("share" => 0.75, "min_gib" => 16)
      expect(config["logical_volumes"]).to eq([
        {"id" => "cache-raid", "kind" => "md_raid0", "members" => ["cache-dev", "nvme1", "nvme2"]},
        {"id" => "dat", "kind" => "bcache", "profile" => "writethrough", "cache" => "cache-raid", "backing" => "data-0"},
      ])
      StorageConfigurationGrammar.validate!(config)
    end

    it "gives /wal the whole first disk when its share fills it" do
      config = bcache(4, 1425)
      expect(config["partitions"]).to eq([])
      expect(config["mounts"]).to eq("/wal" => "nvme0", "/dat" => "dat")
      expect(config["logical_volumes"].first["members"]).to eq(["nvme1", "nvme2", "nvme3"])
      StorageConfigurationGrammar.validate!(config)
    end

    it "caches straight on the second disk when it is the only one left" do
      config = bcache(2, 10)
      expect(config["logical_volumes"]).to eq([{"id" => "dat", "kind" => "bcache", "profile" => "writethrough", "cache" => "nvme1", "backing" => "data-0"}])
    end

    it "refuses a single disk too small to share" do
      expect { bcache(1, 16) }.to raise_error(ArgumentError, "no local disk left for the cache")
    end

    it "names each generation uniquely and stamps the time it was written" do
      other = bcache(2, 950)
      at = Time.utc(2026, 9, 25, 12, 0, 0)
      expect(Time).to receive(:now).and_return(at).twice
      first, second = bcache(1, 950), bcache(1, 950)
      expect(first["id"]).not_to eq(second["id"])
      expect(first["created_at"]).to eq("2026-09-25T12:00:00.000000Z")
      expect(described_class.same_devices?(first, second)).to be true
      expect(described_class.same_devices?(first, other)).to be false
      expect(described_class.same_devices?(nil, nil)).to be true
      expect(described_class.same_devices?(first, nil)).to be false
    end
  end

  describe ".cache_size_gb" do
    it "leaves the cache what /wal does not take" do
      expect(described_class.cache_size_gb(described_class::LocalDisks.new(1, 950))).to eq(712.5)
    end

    it "leaves the cache the other disks where /wal takes the whole first one" do
      expect(described_class.cache_size_gb(described_class::LocalDisks.new(4, 10))).to eq(30)
    end
  end

  describe ".jolt_spec" do
    it "records the chunk size whose module build the data device loads" do
      config = described_class.jolt_spec(described_class::LocalDisks.new(1, 950), volume_type: "gp3", size_gib: 1000, iops: nil, throughput_mibps: nil, profile: described_class::Profile::UNORDERED_WRITEBACK, chunk_n: 64)
      expect(described_class.data_device_spec(config)["chunk_n"]).to eq(64)
    end

    it "refuses a chunk size the image has no build for" do
      expect { described_class.jolt_spec(described_class::LocalDisks.new(1, 950), volume_type: "gp3", size_gib: 1000, iops: nil, throughput_mibps: nil, profile: described_class::Profile::UNORDERED_WRITEBACK, chunk_n: 128) }
        .to raise_error(ArgumentError, "jolt has no build for chunk size 128")
    end

    it "refuses a stripe count jolt cannot take" do
      expect { jolt(1, 950, stripes: 3) }.to raise_error(ArgumentError, "jolt stripes across 1, 2, 4, 8, 16, 32 or 64 volumes, not 3")
    end

    it "stripes across network volumes that split the totals, rounding each share up to gp3's included minimum" do
      config = jolt(1, 950, stripes: 4)
      expect(described_class.network_volume_specs(config).map { it.slice("id", "size_gib", "iops", "throughput_mibps") }).to eq(
        %w[data-0 data-1 data-2 data-3].map { {"id" => it, "size_gib" => 250, "iops" => 3000, "throughput_mibps" => 125} },
      )
      expect(described_class.data_device_spec(config)["volume_ids"]).to eq(%w[data-0 data-1 data-2 data-3])
      StorageConfigurationGrammar.validate!(config)
    end

    it "splits shares above the minimum evenly, rounding up" do
      config = described_class.jolt_spec(described_class::LocalDisks.new(1, 950), volume_type: "gp3", size_gib: 1001, iops: 16_001, throughput_mibps: 1001, profile: described_class::Profile::UNORDERED_WRITEBACK, stripes: 4)
      expect(described_class.network_volume_specs(config).first.slice("size_gib", "iops", "throughput_mibps")).to eq("size_gib" => 251, "iops" => 4001, "throughput_mibps" => 251)
    end

    it "leaves io2's throughput to the provider" do
      config = described_class.jolt_spec(described_class::LocalDisks.new(1, 950), volume_type: "io2", size_gib: 1000, iops: 200, throughput_mibps: nil, profile: described_class::Profile::UNORDERED_WRITEBACK, stripes: 4)
      expect(described_class.network_volume_specs(config).first.slice("iops", "throughput_mibps")).to eq("iops" => 100, "throughput_mibps" => nil)
    end

    it "lists network volumes in the order the data device names them" do
      config = jolt(1, 950, stripes: 4)
      shuffled = config.merge("volumes" => config["volumes"].reverse)
      expect(described_class.network_volume_specs(shuffled).map { it["id"] }).to eq(%w[data-0 data-1 data-2 data-3])
    end

    it "caches on the single disk's remainder" do
      config = jolt(1, 950)
      expect(config["mounts"]).to eq("/wal" => "wal", "/dat" => "dat")
      expect(config["logical_volumes"]).to eq([{"id" => "dat", "kind" => "jolt", "profile" => "unordered_writeback", "chunk_n" => 32, "cache" => "cache-dev", "volume_ids" => ["data-0"]}])
      StorageConfigurationGrammar.validate!(config)
    end

    it "stripes the cache over the first disk's remainder and the other disks" do
      config = jolt(3, 950)
      expect(config["logical_volumes"]).to eq([
        {"id" => "cache-raid", "kind" => "md_raid0", "members" => ["cache-dev", "nvme1", "nvme2"]},
        {"id" => "dat", "kind" => "jolt", "profile" => "unordered_writeback", "chunk_n" => 32, "cache" => "cache-raid", "volume_ids" => ["data-0"]},
      ])
      StorageConfigurationGrammar.validate!(config)
    end

    it "gives /wal the whole first disk when its share fills it" do
      config = jolt(4, 1425)
      expect(config["mounts"]).to eq("/wal" => "nvme0", "/dat" => "dat")
      expect(config["logical_volumes"].first["members"]).to eq(["nvme1", "nvme2", "nvme3"])
      StorageConfigurationGrammar.validate!(config)
    end

    it "caches straight on the second disk when it is the only one left" do
      config = jolt(2, 10)
      expect(config["logical_volumes"].last["cache"]).to eq("nvme1")
      StorageConfigurationGrammar.validate!(config)
    end
  end

  describe ".cache_choice" do
    it "names the storage cache tag value a configuration was built from" do
      expect(described_class.cache_choice(one_disk)).to eq("bcache")
      expect(described_class.cache_choice(jolt(1, 950))).to eq("jolt")
      expect(described_class.cache_choice(jolt(1, 950, profile: described_class::Profile::ORDERED_WRITEBACK))).to eq("jolt_ordered")
    end

    it "names none without a configuration" do
      expect(described_class.cache_choice(nil)).to be_nil
    end
  end

  describe ".build_settings" do
    let(:striped) { jolt(1, 950, stripes: 4) }

    it "reads the builder's inputs back from a configuration it built" do
      expect(described_class.build_settings(striped).to_h).to eq(volume_type: "gp3", size_gib: 1000, iops: 12_000, throughput_mibps: 500, cache: "jolt", stripes: 4, chunk_n: 32)
    end

    it "reads bcache's single volume, with no provisioning, at the default chunk size" do
      config = described_class.bcache_spec(described_class::LocalDisks.new(1, 950), volume_type: "gp3", size_gib: 1000, iops: nil, throughput_mibps: nil)
      expect(described_class.build_settings(config).to_h).to eq(volume_type: "gp3", size_gib: 1000, iops: nil, throughput_mibps: nil, cache: "bcache", stripes: 1, chunk_n: 32)
    end

    it "reads nothing from what is not a network storage configuration" do
      expect(described_class.build_settings(striped.merge("kind" => "local"))).to be_nil
    end

    it "reads nothing from a configuration whose lists or mounts are malformed" do
      expect(described_class.build_settings(striped.merge("volumes" => {}))).to be_nil
      expect(described_class.build_settings(striped.merge("mounts" => []))).to be_nil
      expect(described_class.build_settings(striped.merge("mounts" => {}))).to be_nil
    end

    it "reads nothing where the data device's volumes are not the network volumes" do
      dat = described_class.data_device_spec(striped)
      expect(described_class.build_settings(striped.merge("logical_volumes" => striped["logical_volumes"].map { (it == dat) ? it.merge("volume_ids" => %w[data-0]) : it }))).to be_nil
      expect(described_class.build_settings(striped.merge("volumes" => striped["volumes"] + [{"kind" => "network_volume"}]))).to be_nil
    end

    it "reads nothing from volumes the builder would not split evenly, or values of the wrong type" do
      uneven = striped.merge("volumes" => striped["volumes"].map { (it["id"] == "data-1") ? it.merge("iops" => 4000) : it })
      expect(described_class.build_settings(uneven)).to be_nil
      typed = striped.merge("volumes" => striped["volumes"].map { (it["kind"] == "network_volume") ? it.merge("iops" => "3000") : it })
      expect(described_class.build_settings(typed)).to be_nil
    end

    it "reads nothing from a chunk size that is not an integer, which the build list would take for its integer" do
      dat = described_class.data_device_spec(striped)
      expect(described_class.build_settings(striped.merge("logical_volumes" => striped["logical_volumes"].map { (it == dat) ? it.merge("chunk_n" => 32.0) : it }))).to be_nil
    end
  end

  describe "StorageConfigurationGrammar" do
    def expect_refusal(config, message)
      expect { StorageConfigurationGrammar.validate!(config) }.to raise_error(ArgumentError, message)
    end

    it "refuses other kinds and versions" do
      expect_refusal(one_disk.merge("version" => 1), "not a version 2 storage configuration")
      expect_refusal(one_disk.except("kind"), "not a version 2 storage configuration")
    end

    it "refuses duplicate and unknown device ids" do
      expect_refusal(one_disk.merge("partitions" => one_disk["partitions"] + [{"id" => "wal", "on" => "nvme0", "size" => "rest"}]), "duplicate device ids")
      expect_refusal(one_disk.merge("partitions" => [{"id" => "wal", "on" => "nvme9", "size" => "rest"}]), "unknown device nvme9")
      expect_refusal(one_disk.merge("mounts" => {"/wal" => "nowhere", "/dat" => "dat"}), "unknown device nowhere")
    end

    it "refuses unsupported kinds and missing inputs" do
      lvs = one_disk["logical_volumes"]
      expect_refusal(one_disk.merge("logical_volumes" => [lvs.first.merge("kind" => "raid5")]), "unsupported logical volume kind raid5")
      expect_refusal(one_disk.merge("logical_volumes" => [lvs.first.except("backing")]), "dat lacks backing")
    end

    it "refuses inputs a kind cannot take" do
      lvs = one_disk["logical_volumes"]
      expect_refusal(one_disk.merge("logical_volumes" => [lvs.first.merge("backing" => "nvme0")]), "dat cannot take nvme0 as backing")
      expect_refusal(one_disk.merge("logical_volumes" => [lvs.first.merge("cache" => "data-0")]), "dat cannot take data-0 as cache")
    end

    it "refuses devices built in a cycle" do
      cyclic = one_disk.merge(
        "partitions" => [{"id" => "wal", "on" => "nvme0", "size" => "rest"}, {"id" => "part", "on" => "raid", "size" => "rest"}],
        "logical_volumes" => [{"id" => "raid", "kind" => "md_raid0", "members" => ["part"]}, one_disk["logical_volumes"].first.merge("cache" => "raid")],
      )
      expect { StorageConfigurationGrammar.validate!(cyclic) }.to raise_error(ArgumentError, /devices form a cycle through/)
    end

    it "requires /wal and /dat mounts" do
      expect_refusal(one_disk.merge("mounts" => {"/dat" => "dat"}), "mounts must be /wal and /dat")
    end
  end
end
