# frozen_string_literal: true

# Jolt configuration options and calculated values.
module Jolt
  # In Jolt, "chunk size" is effectively the smallest individually addressable
  # unit of disk, in blocks (of 4096 bytes). All blocks in a chunk share a BSN
  # (a "Block Sequence Number," Jolt's mechanism of tracking data changes),
  # so if a chunk contains writes across multiple incomplete fsync operations,
  # additional memory (a "group node") is used to describe that sequence.
  # Within a chunk, individual blocks are still tracked, using a bitmask.
  # At N=1, no bitmask would be used, as each block would have its own sequence
  # number, but this would be RAM prohibitive on storage-optimized instances.
  # At N=2, m8gd.large requires 11% of RAM (915 MiB) to index its blocks, but
  # achieves a cache hit rate of 17% under pgbench's TPC-B-like workload with
  # scale 51,000 (~800 GB against the instance's 88.5 GB cache, 11% coverage).
  # At N=32 on the same instance, RAM usage for the index decreases to 5%
  # (398 MiB), but hit rate drops to 1.5% due to the poor granularity.
  #
  # Because these chunk sizes determine Jolt's memory layout, the selection
  # must be made at build time. We allow choosing between them by shipping
  # separate complete builds of Jolt and inserting the module built for the
  # requested chunk size.
  #
  # Additionally, Jolt natively supports RAID 0 for a power-of-two number of
  # backing volumes (1 to 64). This number is configurable at initialization,
  # but cannot be switched between dynamically (even between boots using the
  # same cache--changing this requires fully invalidating the old cache).

  # The chunk sizes for which the image contains a dm-jolt build. Smaller
  # chunk sizes require more RAM but allow finer cache granularity, leading
  # to more hits.
  CHUNK_NS = [2, 8, 16, 32, 64].freeze
  DEFAULT_CHUNK_N = 32
  # Jolt was tested most aggressively at N=32, so it serves as the default.
  # These sizes may be assigned instead on instances where they fit well
  # (consuming less than `MEMORY_SHARE` of the instance's RAM).
  SMALLER_CHUNK_NS = [2, 8].freeze
  STRIPES = [1, 2, 4, 8, 16, 32, 64].freeze
  MIN_STRIPES = 4
  # The most of a volume type's per-volume size, IOPS or throughput limit a
  # default layout's stripe may use.
  VOLUME_LIMIT_SHARE = 0.5
  # To defend against hot-striping, we want to aim for more per-volume IOPS
  # than a flat division of the instance's baseline. This sequence serves as
  # a multiplier for that clean division, approaching 2x as stripe counts
  # double. The slight overprovisioning also allows spending burst credits.
  STRIPE_HEADROOM = {1 => 1.0, 2 => 1.25, 4 => 1.5, 8 => 1.625, 16 => 1.75, 32 => 1.8125, 64 => 1.875}.freeze

  # Threshold for dataset cache coverage (cache_size / dataset_size) below
  # which we stop configuring Jolt for dense-optimized workflows (where most
  # data is in cache at all times) and start optimizing for cache management
  # (better hit rates when the cache holds a smaller share of data). Jolt
  # itself splits the cache between dense and sparse regions by the same
  # ratio (src/jolt_layout.h).
  DENSE_CACHE_CUTOFF = 0.9
  # RAM budget when selecting smaller chunk sizes (N): 15% of instance RAM.
  # This competes with PostgreSQL shared buffers. PG is better at caching.
  MEMORY_SHARE = 0.15

  # Comma-separated lists, like "1, 2, 4, 8 or 16", for error messages.
  def self.list(values) = "#{values[...-1].join(", ")} or #{values.last}"

  # "Good default" formula.
  # Objective: Use freebie IOPS and throughput (gp3's, or Hyperdisk
  # Balanced's) to cover the instance's baseline before adding paid
  # provisioning. Choose the smallest power-of-two stripe count of at least
  # `MIN_STRIPES` that covers the instance's baseline ceilings, capped at
  # `STRIPES.last` even if coverage falls short.
  # On every volume type, the count also keeps each stripe's size and any
  # requested IOPS and throughput within `VOLUME_LIMIT_SHARE` of the type's
  # per-volume maximum; types without known instance limits start from one
  # stripe. The count must stay within the volumes the instance can attach,
  # and each must hold the type's minimum size, so paid provisioning covers
  # what the stripe limit's freebie quota can't.
  def self.default_stripes(vm_size, volume_type, provider:, size_gib:, iops: nil, throughput_mibps: nil)
    limits = NetworkVolume::LIMITS.fetch(volume_type)
    instance = covered_limits(vm_size, volume_type, provider)
    covers = lambda do |stripes|
      within = size_gib <= VOLUME_LIMIT_SHARE * limits.max_size_gib * stripes &&
        (!iops || iops <= VOLUME_LIMIT_SHARE * limits.iops.end * stripes) &&
        (!throughput_mibps || !limits.configurable_throughput? || throughput_mibps <= VOLUME_LIMIT_SHARE * limits.throughput_mibps.end * stripes)
      within && (!instance || covers_baseline?(limits, stripes, instance.baseline_iops, instance.baseline_mibps))
    end
    attachments = data_attachments(vm_size, provider)
    most = STRIPES.select { (!attachments || it <= attachments) && size_gib >= it * limits.min_size_gib }.max || 1
    stripes = [instance ? MIN_STRIPES : 1, most].min
    stripes *= 2 while stripes < most && !covers.call(stripes)
    stripes
  end

  # How many network volumes an instance can attach besides its boot volume.
  #
  # On AWS, a dedicated limit counts EBS volumes only, so it is a guarantee.
  # A shared limit is the slots EC2 leaves after its NVMe disks and primary
  # network interface, which EBS volumes and further interfaces compete for,
  # so we hold back the interfaces Clover attaches.
  #
  # On GCP, the least of the type's Hyperdisk Balanced, Hyperdisk and total
  # disk limits; Google does not say whether the boot disk counts, so it is
  # held back as on AWS.
  #
  # Clover's second network interface, past the primary; raise it if Clover
  # ever attaches more.
  AWS_EXTRA_NETWORK_INTERFACES = 1

  # nil where Clover knows no limit for the provider.
  def self.data_attachments(vm_size, provider)
    case provider
    when "aws"
      ebs = Option::AWS_INSTANCE_TYPES.fetch(vm_size).fetch("ebs")
      attachments = ebs.fetch("maximum_attachments") - 1
      attachments -= AWS_EXTRA_NETWORK_INTERFACES if ebs.fetch("attachment_limit_type") == "shared"
      attachments
    when "gcp"
      type = gcp_machine_type(vm_size)
      return unless (hdb = type["hyperdisk_balanced"])

      [hdb.fetch("maximum_volumes"), type.fetch("maximum_hyperdisk_volumes"), type.fetch("maximum_disks")].min - 1
    end
  end

  # The totals to provision across a new resource's stripes: each stripe's
  # headroomed share of the instance's EBS baseline, within what a stripe of
  # its size and IOPS takes. nil where the share fits in what the volume
  # includes. Requested IOPS replace the IOPS default and bound the
  # throughput default.
  #
  # Headroom applies only where the stripes' included figures already cover
  # the baseline. Where the attachment limit leaves them short, provisioning
  # covers the baseline exactly: headroom on top would cost several times
  # the storage at NVMe parity.
  #
  # Hyperdisk provisions nothing by default: on the 4-core c4a we measured,
  # neither TPC-B nor TPROC-C used more than the stripes' included IOPS.
  # Requested IOPS take the throughput Hyperdisk requires for them.
  def self.default_provisioning(vm_size, volume_type, size_gib, stripes, iops: nil)
    if volume_type == NetworkVolume::VolumeType::HYPERDISK_BALANCED
      hdb = NetworkVolume::LIMITS.fetch(volume_type)
      return [nil, nil] unless iops

      mibps = ((iops + stripes - 1) / stripes * hdb.min_mibps_per_iops).ceil
      return [nil, (mibps * stripes if mibps > hdb.default_throughput_mibps)]
    end
    return [nil, nil] unless (ebs = aws_ebs_limits(vm_size, volume_type))

    gp3 = NetworkVolume::LIMITS.fetch(volume_type)
    baseline_mibps = mbps_to_mibps(ebs.fetch("baseline_throughput_mbps"))
    share = (covers_baseline?(gp3, stripes, ebs.fetch("baseline_iops"), baseline_mibps) ? STRIPE_HEADROOM.fetch(stripes) : 1.0) / stripes
    stripe_gib = (size_gib + stripes - 1) / stripes
    stripe_iops = if iops
      (iops + stripes - 1) / stripes
    else
      [(ebs.fetch("baseline_iops") * share).ceil, gp3.iops.end, stripe_gib * gp3.max_iops_per_gib].min
    end
    stripe_iops = [stripe_iops, gp3.default_iops].max
    mibps = [(baseline_mibps * share).ceil, gp3.throughput_mibps.end, (stripe_iops * gp3.max_mibps_per_iops).floor].min
    [(stripe_iops * stripes if !iops && stripe_iops > gp3.default_iops), (mibps * stripes if mibps > gp3.default_throughput_mibps)]
  end

  # Whether the stripes' included IOPS and throughput cover a baseline.
  def self.covers_baseline?(limits, stripes, iops, mibps) = stripes * limits.default_iops >= iops && stripes * limits.default_throughput_mibps >= mibps

  # Use N=32 (128 KiB) when the cache holds at least 90% of backing data.
  # (N=32 is the best tested and evictions should be rare, chunk coverage high.)
  # Below that dense-cache knee, try SMALLER_CHUNK_NS for a better hit rate;
  # choose the first whose estimated Jolt memory fits in 15% of instance RAM.
  # Fall back to N=32 if neither fits. The budget governs smaller-chunk
  # selection; the fallback is not checked against it (we know it always fits).
  def self.default_chunk_n(vm_size, size_gib, stripes)
    cache_bytes = (PostgresStorageConfiguration.cache_size_gb(NetworkStorage.local_disks(vm_size)) * 10**9).to_i
    return DEFAULT_CHUNK_N if cache_bytes >= DENSE_CACHE_CUTOFF * size_gib * 2**30

    budget = MEMORY_SHARE * Option::POSTGRES_SIZE_OPTIONS.fetch(vm_size).memory_gib * 2**30
    SMALLER_CHUNK_NS.find { memory_bytes(cache_bytes, it, stripes) <= budget } || DEFAULT_CHUNK_N
  end

  # Estimated dm-jolt memory per target, conservative by design:
  # A grace buffer of 1/256 of cache capacity, clamped to [16 MiB, 1 GiB], plus
  # an 8 MiB drain reserve per stripe, with 6.5% extra for page metadata.
  # Per-chunk metadata uses about 56 bytes, depending on N; budget 68 to account
  # for the group pool's power-of-two rounding. Fixed overhead adds 3 MiB. The
  # estimate runs about 16% over measurement at N=2 on m8gd.large; growth after
  # arming (the group pool, deque paging) is not measured.
  def self.memory_bytes(cache_bytes, chunk_n, stripes)
    mib = 2**20
    grace = (cache_bytes / 256).clamp(16 * mib, 1024 * mib) + 8 * mib * stripes
    (grace * 1.065).ceil + 68 * cache_bytes / (4096 * chunk_n) + 3 * mib
  end

  # API describes ordering; storage_configuration uses a full implementation
  # name.
  MODES = {"unordered" => "jolt", "ordered" => "jolt_ordered"}.freeze

  # Default the selected mode, but leave unspecified stripe count and chunk
  # size nil.
  def self.plan_settings(params)
    mode = params.nonempty_str("mode") || "unordered"
    cache = MODES.fetch(mode) { fail Validation::ValidationFailed.new({mode: "mode must be one of #{MODES.keys.join(", ")}"}) }
    stripes = params.int("stripes")
    chunk_n = params.int("chunk_n")
    ensure_takes!(stripes, chunk_n)
    {cache:, stripes:, chunk_n:}
  end

  def self.ensure_takes!(stripes, chunk_n)
    if stripes && !STRIPES.include?(stripes)
      fail Validation::ValidationFailed.new({stripes: "jolt stripes across #{list(STRIPES)} volumes, not #{stripes}"})
    end
    if chunk_n && !CHUNK_NS.include?(chunk_n)
      fail Validation::ValidationFailed.new({chunk_n: "jolt's chunk size is #{list(CHUNK_NS)}, not #{chunk_n}"})
    end
  end

  def self.aws_ebs_limits(vm_size, volume_type)
    Option::AWS_INSTANCE_TYPES.fetch(vm_size).fetch("ebs") if volume_type == NetworkVolume::VolumeType::GP3
  end

  # An instance's limits across its network volumes, in IOPS and MiB/s: what
  # it sustains. On GCP these are Hyperdisk Balanced's, the one type Clover
  # attaches there. nil where Clover doesn't know them.
  InstanceLimits = Data.define(:baseline_iops, :baseline_mibps)

  def self.instance_limits(vm_size, provider)
    case provider
    when "aws"
      ebs = Option::AWS_INSTANCE_TYPES.fetch(vm_size).fetch("ebs")
      InstanceLimits.new(ebs.fetch("baseline_iops"), mbps_to_mibps(ebs.fetch("baseline_throughput_mbps")))
    when "gcp"
      type = gcp_machine_type(vm_size)
      return unless (hdb = type["hyperdisk_balanced"])

      # Only C4 and C4D publish a sustained level below the maximum.
      InstanceLimits.new([type.fetch("hyperdisk_steady_state_iops", hdb.fetch("maximum_iops")), hdb.fetch("maximum_iops")].min,
        [type.fetch("hyperdisk_steady_state_throughput_mibps", hdb.fetch("maximum_throughput_mibps")), hdb.fetch("maximum_throughput_mibps")].min)
    end
  end

  # Volume types whose every volume includes IOPS and throughput, which the
  # default layout spends before paying for more.
  INCLUDED_PERFORMANCE_TYPES = [NetworkVolume::VolumeType::GP3, NetworkVolume::VolumeType::HYPERDISK_BALANCED].freeze

  # The instance limits a default layout covers: none off the types above.
  def self.covered_limits(vm_size, volume_type, provider)
    instance_limits(vm_size, provider) if INCLUDED_PERFORMANCE_TYPES.include?(volume_type)
  end

  # The machine type a GCP size's jolt server boots: the -lssd variant,
  # since its cache sits on local SSD.
  def self.gcp_machine_type(vm_size)
    option = Option::POSTGRES_SIZE_OPTIONS.fetch(vm_size)
    Option::GCP_MACHINE_TYPES.fetch(Option.gcp_instance_type_name(option.family, option.vcpu_count))
  end

  # Rational, so comparisons against published figures are exact.
  def self.mbps_to_mibps(mbps) = mbps.to_r * 1_000_000 / 1024**2
end
