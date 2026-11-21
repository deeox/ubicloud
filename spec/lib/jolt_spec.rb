# frozen_string_literal: true

RSpec.describe Jolt do
  describe ".list" do
    it "joins values for a message" do
      expect(described_class.list([1, 2, 4])).to eq("1, 2 or 4")
    end
  end

  describe ".default_stripes" do
    it "takes the fewest gp3 volumes, from four, whose included IOPS and throughput cover the instance's EBS baseline" do
      # m8gd.4xlarge's baseline of 20,000 IOPS is seven volumes' worth, so eight.
      expect(described_class.default_stripes("m8gd.4xlarge", "gp3", provider: "aws", size_gib: 1000)).to eq(8)
      # m8gd.large's 3,600 IOPS need two volumes, but a new resource gets at least four.
      expect(described_class.default_stripes("m8gd.large", "gp3", provider: "aws", size_gib: 1000)).to eq(4)
    end

    it "takes more than 16 stripes where 16 cannot cover the baseline" do
      # m8gd.16xlarge's baseline of 80,000 IOPS is 27 volumes' worth.
      expect(described_class.default_stripes("m8gd.16xlarge", "gp3", provider: "aws", size_gib: 1000)).to eq(32)
    end

    it "takes as many volumes as the instance can attach when none suffices" do
      # m8idb.16xlarge's baseline of 240,000 IOPS is 80 volumes' worth,
      # but it supports only 47 besides its root volume.
      expect(described_class.default_stripes("m8idb.16xlarge", "gp3", provider: "aws", size_gib: 1000)).to eq(32)
    end

    it "holds back Clover's second network interface from a shared limit" do
      # m6id.24xlarge's 23 shared attachments leave 21 past its root volume
      # and Clover's second interface.
      expect(described_class.data_attachments("m6id.24xlarge", "aws")).to eq(21)
      expect(described_class.data_attachments("m8gd.16xlarge", "aws")).to eq(47)
    end

    it "takes the fewest Hyperdisk Balanced volumes whose included IOPS and throughput cover the VM's limit" do
      # c4a-standard-16's 80,000 IOPS are 27 volumes' worth, but it attaches
      # 32 Hyperdisk volumes, 31 past its boot disk.
      expect(described_class.data_attachments("c4a-standard-lssd-16", "gcp")).to eq(31)
      expect(described_class.default_stripes("c4a-standard-lssd-16", "hyperdisk-balanced", provider: "gcp", size_gib: 1000)).to eq(16)
      # c4-standard-8 sustains 25,000 IOPS and 480 MiB/s below its maximum.
      expect(described_class.default_stripes("c4-standard-lssd-8", "hyperdisk-balanced", provider: "gcp", size_gib: 1000)).to eq(16)
    end

    it "holds a GCP layout to the least of the type's disk limits" do
      # c3d-standard-16 attaches 16 Hyperdisk Balanced volumes of its 48
      # Hyperdisk and 128 disks.
      expect(described_class.data_attachments("c3d-standard-lssd-16", "gcp")).to eq(15)
      expect(described_class.default_stripes("c3d-standard-lssd-16", "hyperdisk-balanced", provider: "gcp", size_gib: 1000)).to eq(8)
    end

    it "takes no more stripes than hold the type's minimum size each" do
      # Hyperdisk Balanced volumes hold at least 6 GiB, so 32 GiB takes four.
      expect(described_class.default_stripes("c4a-standard-lssd-4", "hyperdisk-balanced", provider: "gcp", size_gib: 32)).to eq(4)
      # A size below one volume's minimum, which validation refuses, takes one.
      expect(described_class.default_stripes("c4a-standard-lssd-4", "hyperdisk-balanced", provider: "gcp", size_gib: 5)).to eq(1)
    end

    it "caps no layout where the type takes no Hyperdisk Balanced" do
      expect(described_class.data_attachments("n2-highmem-2xlssd-8", "gcp")).to be_nil
      # nor where Clover knows no attachment limit for the provider.
      expect(described_class.data_attachments("standard-4", "metal")).to be_nil
      expect(described_class.default_stripes("n2-highmem-2xlssd-8", "hyperdisk-balanced", provider: "gcp", size_gib: 1000)).to eq(1)
    end

    it "keeps within the EBS volumes the instance can attach" do
      # m8idb.4xlarge's 60,000 IOPS baseline is 20 volumes' worth, but its
      # dedicated 32 attachments leave 31 past the root volume.
      expect(described_class.default_stripes("m8idb.4xlarge", "gp3", provider: "aws", size_gib: 1000)).to eq(16)
      # m6idn.4xlarge's 50,000 IOPS take 17 volumes, but its 26 shared
      # attachments, which already exclude its NVMe disk and primary
      # interface, leave 24 past its root volume and Clover's second
      # interface.
      expect(described_class.default_stripes("m6idn.4xlarge", "gp3", provider: "aws", size_gib: 1000)).to eq(16)
      # m8gd.16xlarge's dedicated 48 leave room for the 32 it takes.
      expect(described_class.default_stripes("m8gd.16xlarge", "gp3", provider: "aws", size_gib: 1000)).to eq(32)
    end

    it "takes one volume off gp3 where it stays within half the type's limits" do
      expect(described_class.default_stripes("m8gd.large", "io2", provider: "aws", size_gib: 1000)).to eq(1)
    end

    it "stripes until each volume stays within half the type's size, IOPS and throughput limits" do
      # io2 volumes reach 64 TiB and 256,000 IOPS.
      expect(described_class.default_stripes("m8gd.large", "io2", provider: "aws", size_gib: 40_000)).to eq(2)
      expect(described_class.default_stripes("m8gd.large", "io2", provider: "aws", size_gib: 1000, iops: 300_000)).to eq(4)
      # gp3 volumes reach 2,000 MiB/s.
      expect(described_class.default_stripes("m8gd.large", "gp3", provider: "aws", size_gib: 1000, throughput_mibps: 9000)).to eq(16)
      # A size past what the most stripes can hold within half takes the
      # most m8gd.large can attach.
      expect(described_class.default_stripes("m8gd.large", "io2", provider: "aws", size_gib: 3_000_000)).to eq(16)
    end
  end

  describe ".default_provisioning" do
    it "provisions each stripe for its headroomed share of the baseline" do
      # m8gd.4xlarge sustains 20,000 IOPS; at 8 stripes each takes 1.625 / 8
      # of that: 4,063 IOPS.
      expect(described_class.default_provisioning("m8gd.4xlarge", "gp3", 8000, 8)).to eq([32_504, nil])
      # m8gd.16xlarge sustains 80,000 IOPS and 2,500 MB/s, its maximum too;
      # at its 32 stripes each takes 1.8125 / 32: 4,532 IOPS and 136 MiB/s.
      expect(described_class.default_provisioning("m8gd.16xlarge", "gp3", 8000, 32)).to eq([145_024, 4352])
    end

    it "caps IOPS at what a stripe's size takes, leaving the included IOPS" do
      # 32 GiB over 32 stripes is 1 GiB each, which takes at most 500 IOPS.
      expect(described_class.default_provisioning("m8gd.16xlarge", "gp3", 32, 32)).to eq([nil, 4352])
    end

    it "bounds the throughput default by the requested IOPS, which replace the IOPS default" do
      # 3,000 IOPS per stripe allow 750 MiB/s, below the headroomed 1,789
      # MiB/s each of 4 stripes would take of m8gd.48xlarge's baseline.
      expect(described_class.default_provisioning("m8gd.48xlarge", "gp3", 8000, 4, iops: 12_000)).to eq([nil, 3000])
    end

    it "provisions nothing where each share fits in what the volume includes" do
      expect(described_class.default_provisioning("m8gd.large", "gp3", 100, 4)).to eq([nil, nil])
    end

    it "covers the baseline without headroom where the attachment limit leaves the stripes short" do
      # m8idb.4xlarge's 60,000 IOPS baseline is 20 volumes' worth, but it
      # attaches 16: each provisions 3,750 IOPS, not the headroomed 6,563.
      # Its 1,490 MiB/s baseline fits in the 16 stripes' included 2,000.
      expect(described_class.default_provisioning("m8idb.4xlarge", "gp3", 1000, 16)).to eq([60_000, nil])
    end

    it "provisions nothing off gp3" do
      expect(described_class.default_provisioning("m8gd.16xlarge", "io2", 8000, 8)).to eq([nil, nil])
    end

    it "provisions nothing on Hyperdisk by default" do
      # c4a-standard-4 drives 50,000 IOPS, but 8 stripes' included 24,000
      # covered every workload measured on it.
      expect(described_class.default_provisioning("c4a-standard-lssd-4", "hyperdisk-balanced", 1000, 8)).to eq([nil, nil])
    end

    it "gives requested Hyperdisk IOPS the throughput they require" do
      # 160,000 IOPS a stripe take at least 625 MiB/s.
      expect(described_class.default_provisioning("c4a-standard-lssd-4", "hyperdisk-balanced", 1000, 8, iops: 1_280_000)).to eq([nil, 5000])
      # 30,000 IOPS a stripe take 118 MiB/s, inside the 140 each includes.
      expect(described_class.default_provisioning("c4a-standard-lssd-4", "hyperdisk-balanced", 1000, 8, iops: 240_000)).to eq([nil, nil])
    end
  end

  describe ".instance_limits" do
    it "reads an AWS type's EBS baseline" do
      expect(described_class.instance_limits("m8gd.large", "aws")).to have_attributes(baseline_iops: 3600, baseline_mibps: described_class.mbps_to_mibps(78.75))
    end

    it "takes a C4 type's sustained level as its baseline" do
      expect(described_class.instance_limits("c4-standard-lssd-8", "gcp")).to have_attributes(baseline_iops: 25_000, baseline_mibps: 480)
    end

    it "takes the maximum as the baseline where GCP publishes no sustained level" do
      expect(described_class.instance_limits("c4a-standard-lssd-4", "gcp")).to have_attributes(baseline_iops: 50_000, baseline_mibps: 800)
    end

    it "knows none where the type takes no Hyperdisk Balanced, or the provider is unknown" do
      expect(described_class.instance_limits("n2-highmem-2xlssd-8", "gcp")).to be_nil
      expect(described_class.instance_limits("standard-4", "metal")).to be_nil
    end
  end

  # Every AWS size with local NVMe that offers network storage, through
  # 16xlarge, at the stripes a layout may plan.
  describe "the default layout of each offered size" do
    # gp3's list prices in terms of its storage: an IOPS-month past the
    # included costs as much as 1/16 GiB-month, a MiB/s-month as much as 1/2.
    gib_per_iops = 1r / 16
    gib_per_mibps = 1r / 2

    sizes = Option::POSTGRES_SIZE_OPTIONS.select do |size, option|
      Option::AWS_FAMILY_VM_CONFIG.dig(option.family, :offered_with_network_storage) &&
        Option::AWS_INSTANCE_TYPES.dig(size, "local_disks") && size =~ /\.(large|\d*xlarge)\z/ && size[/(\d+)xlarge/, 1].to_i <= 16
    end.keys

    it "covers every size" do
      expect(sizes.size).to be > 100
    end

    sizes.each do |size|
      it "meets #{size}'s EBS baseline for less than storage at NVMe parity" do
        gp3 = NetworkVolume::LIMITS.fetch("gp3")
        ebs = Option::AWS_INSTANCE_TYPES.fetch(size).fetch("ebs")
        disks = NetworkStorage.local_disks(size)
        size_gib = disks.count * disks.size_gb * 10**9 / 2**30
        stripes = described_class.default_stripes(size, "gp3", provider: "aws", size_gib:)
        iops, mibps = described_class.default_provisioning(size, "gp3", size_gib, stripes)
        iops ||= stripes * gp3.default_iops
        mibps ||= stripes * gp3.default_throughput_mibps

        expect(iops).to be >= ebs.fetch("baseline_iops")
        expect(mibps).to be >= described_class.mbps_to_mibps(ebs.fetch("baseline_throughput_mbps"))
        # m6idn and m8idb from 8xlarge pair a port built for EBS with small
        # local disks, so storage at NVMe parity says little of their data.
        next if size.start_with?("m6idn.", "m8idb.") && size[/(\d+)xlarge/, 1].to_i >= 8
        paid = (iops - stripes * gp3.default_iops) * gib_per_iops + (mibps - stripes * gp3.default_throughput_mibps) * gib_per_mibps
        expect(paid).to be < size_gib
      end
    end
  end

  # Every GCP size that attaches Hyperdisk Balanced: its stripes' included
  # IOPS and throughput cover the VM's limit, or it takes as many stripes as
  # it attaches.
  describe "the default Hyperdisk layout of each GCP size" do
    sizes = Option::POSTGRES_SIZE_OPTIONS.keys.select { Option::GCP_FAMILY_VM_CONFIG.key?(Option::POSTGRES_SIZE_OPTIONS[it].family) && described_class.instance_limits(it, "gcp") }

    it "covers every size" do
      expect(sizes.size).to be > 50
    end

    sizes.each do |size|
      it "covers #{size}'s Hyperdisk limit with included figures where it attaches enough" do
        hdb = NetworkVolume::LIMITS.fetch("hyperdisk-balanced")
        instance = described_class.instance_limits(size, "gcp")
        disks = NetworkStorage.local_disks(size)
        size_gib = disks.count * disks.size_gb * 10**9 / 2**30
        stripes = described_class.default_stripes(size, "hyperdisk-balanced", provider: "gcp", size_gib:)
        attachments = described_class.data_attachments(size, "gcp")

        expect(stripes).to be <= attachments
        expect(described_class.default_provisioning(size, "hyperdisk-balanced", size_gib, stripes)).to eq([nil, nil])
        next if stripes * 2 > attachments || stripes == described_class::STRIPES.last

        expect(stripes * hdb.default_iops).to be >= instance.baseline_iops
        expect(stripes * hdb.default_throughput_mibps).to be >= instance.baseline_mibps
      end
    end
  end

  describe ".default_chunk_n" do
    it "keeps the default where the cache holds most of the backing data" do
      # m8gd.large caches 88.5 GB, over 0.9 of 80 GiB.
      expect(described_class.default_chunk_n("m8gd.large", 80, 4)).to eq(32)
    end

    it "takes the smallest chunk whose memory fits where the cache holds less" do
      # N=2 takes about 13% of m8gd.large's 8 GiB at 4 stripes.
      expect(described_class.default_chunk_n("m8gd.large", 100, 4)).to eq(2)
    end

    it "takes a larger smaller chunk where the smallest would not fit" do
      # On i7i.8xlarge, N=2 would take about 17.5% of RAM, N=8 about 5%.
      expect(described_class.default_chunk_n("i7i.8xlarge", 20_000, 16)).to eq(8)
    end

    it "keeps the default where no smaller chunk's memory would fit" do
      # i8ge.large caches 937 GB on 16 GiB, where N=8 would take about 18%.
      expect(described_class.default_chunk_n("i8ge.large", 4000, 4)).to eq(32)
    end
  end

  describe ".memory_bytes" do
    it "budgets a little over the measured footprint of an 84 GiB cache on one stripe at N=32" do
      # Measured: 398.4 MiB; the budget adds the group pool's rounding.
      expect(described_class.memory_bytes(84_399 * 2**20, 32, 1) / 2**20).to eq(406)
    end

    it "bounds the grace slab between 16 MiB and 1 GiB" do
      expect(described_class.memory_bytes(2**30, 32, 0)).to eq((16 * 2**20 * 1.065).ceil + 68 * 2**30 / (4096 * 32) + 3 * 2**20)
      expect(described_class.memory_bytes(1024 * 2**30, 32, 0)).to eq((2**30 * 1.065).ceil + 68 * 1024 * 2**30 / (4096 * 32) + 3 * 2**20)
    end
  end
end
