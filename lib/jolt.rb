# frozen_string_literal: true

# Jolt configuration options and calculated values.
module Jolt
  # N counts 4 KiB blocks per cache chunk, the smallest addressable unit of
  # the cache (N=32 is 128 KiB). All blocks in a chunk share a BSN, so a
  # chunk holding writes from several incomplete fsyncs needs extra memory
  # (a "group node") to record their order. Within a chunk, blocks are still
  # tracked individually by bitmask. N=1 would need no bitmask, but its
  # index would be prohibitive on storage-optimized instances. On m8gd.large
  # (88.5 GB of cache) under pgbench TPC-B at scale 51,000 (about 800 GB),
  # N=2 takes 915 MiB (11% of RAM) and serves 17% of reads from cache; N=32
  # takes 398 MiB (5%) and serves 1.5% (Jolt-Benchmark repro2, 2026-11-18).
  # N is fixed when the module is built, so the image ships one build per
  # size.
  #
  # jolt stripes its backing data RAID0-style across a power-of-two count of
  # network volumes, at most 16 in this build.
  #
  # The chunk sizes for which the image contains a dm-jolt build. Smaller
  # chunk sizes require more RAM but allow finer cache granularity, leading
  # to more hits.
  CHUNK_NS = [2, 8, 16, 32, 64].freeze
  DEFAULT_CHUNK_N = 32
  # The chunk sizes below the default a new resource may be given without
  # asking, smallest first.
  SMALLER_CHUNK_NS = [2, 8].freeze
  STRIPES = [1, 2, 4, 8, 16, 32, 64].freeze
  # HACK: the current image's jolt build cannot assemble layouts past 16
  # stripes, so create and update refuse them.
  IMAGE_STRIPES = 16
  MIN_STRIPES = 4
  # Load lands unevenly on stripes, so each is provisioned for this multiple
  # of its even share of the baseline, which also lets a hot stripe spend
  # the instance's burst credits. The sequence approaches 2x as stripe
  # counts double.
  STRIPE_HEADROOM = {1 => 1.0, 2 => 1.25, 4 => 1.5, 8 => 1.625, 16 => 1.75, 32 => 1.8125, 64 => 1.875}.freeze

  # Cache capacity / backing capacity: the 0.9 knee where jolt's own layout
  # code keeps the cache mostly dense (src/jolt_layout.h). Below this fraction,
  # smaller chunks can justify their extra RAM with a better hit rate.
  DENSE_CACHE_SHARE = 0.9
  # Budget for selecting smaller chunks: 15% of instance RAM.
  # This competes with PostgreSQL shared buffers.
  MEMORY_SHARE = 0.15

  # "1, 2, 4, 8 or 16", for error messages.
  def self.list(values) = "#{values[...-1].join(", ")} or #{values.last}"

  # Use included gp3 IOPS and throughput to cover the instance's EBS
  # baseline before adding paid provisioning. Choose the fewest power-of-two
  # stripes from MIN_STRIPES, capped at STRIPES.last even if coverage falls
  # short. The planned count may exceed IMAGE_STRIPES. Other types use one.
  def self.default_stripes(vm_size, volume_type)
    return 1 unless (ebs = aws_ebs_limits(vm_size, volume_type))

    gp3 = NetworkVolume::LIMITS.fetch(volume_type)
    baseline_mibps = mbps_to_mibps(ebs.fetch("baseline_throughput_mbps"))
    stripes = MIN_STRIPES
    stripes *= 2 while stripes < STRIPES.last && (stripes * gp3.default_iops < ebs.fetch("baseline_iops") || stripes * gp3.default_throughput_mibps < baseline_mibps)
    stripes
  end

  # The totals to provision across a new resource's stripes: each stripe's
  # headroomed share of the instance's EBS baseline, within what a stripe of
  # its size and IOPS takes. nil where the share fits in what the volume
  # includes. Requested IOPS replace the IOPS default and bound the
  # throughput default.
  def self.default_provisioning(vm_size, volume_type, size_gib, stripes, iops: nil)
    return [nil, nil] unless (ebs = aws_ebs_limits(vm_size, volume_type))

    gp3 = NetworkVolume::LIMITS.fetch(volume_type)
    share = STRIPE_HEADROOM.fetch(stripes) / stripes
    stripe_gib = (size_gib + stripes - 1) / stripes
    stripe_iops = if iops
      (iops + stripes - 1) / stripes
    else
      [(ebs.fetch("baseline_iops") * share).ceil, gp3.iops.end, stripe_gib * gp3.max_iops_per_gib].min
    end
    stripe_iops = [stripe_iops, gp3.default_iops].max
    mibps = [(mbps_to_mibps(ebs.fetch("baseline_throughput_mbps")) * share).ceil, gp3.throughput_mibps.end, (stripe_iops * gp3.max_mibps_per_iops).floor].min
    [(stripe_iops * stripes if !iops && stripe_iops > gp3.default_iops), (mibps * stripes if mibps > gp3.default_throughput_mibps)]
  end

  # Use N=32 (128 KiB) when the cache holds at least 90% of backing data.
  # Below that dense-cache knee, try N=2, then N=8, for a better hit rate;
  # choose the first whose estimated jolt memory fits in 15% of instance RAM.
  # Fall back to N=32 if neither fits. The budget governs smaller-chunk
  # selection; the fallback is not checked against it.
  def self.default_chunk_n(vm_size, size_gib, stripes)
    cache_bytes = (PostgresStorageConfiguration.cache_size_gb(NetworkStorage.local_disks(vm_size)) * 10**9).to_i
    return DEFAULT_CHUNK_N if cache_bytes >= DENSE_CACHE_SHARE * size_gib * 2**30

    budget = MEMORY_SHARE * Option::POSTGRES_SIZE_OPTIONS.fetch(vm_size).memory_gib * 2**30
    SMALLER_CHUNK_NS.find { memory_bytes(cache_bytes, it, stripes) <= budget } || DEFAULT_CHUNK_N
  end

  # Estimated dm-jolt memory per target, based on allocations measured on
  # hardware: a grace slab of 1/256 of cache capacity, clamped to 16 MiB-1 GiB,
  # plus an 8 MiB drain reserve per stripe, with 6.5% for page metadata.
  # Per-chunk metadata uses about 56 bytes; budget 68 for the group pool's
  # power-of-two rounding. Fixed overhead adds 3 MiB.
  def self.memory_bytes(cache_bytes, chunk_n, stripes)
    slab = (cache_bytes / 256).clamp(16 * 2**20, 2**30) + 8 * 2**20 * stripes
    (slab * 1.065).ceil + 68 * cache_bytes / (4096 * chunk_n) + 3 * 2**20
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

  def self.mbps_to_mibps(mbps) = mbps * 1_000_000 / 1024**2
end
