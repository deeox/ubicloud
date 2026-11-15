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
  STRIPES = [1, 2, 4, 8, 16].freeze

  # "1, 2, 4, 8 or 16", for error messages.
  def self.list(values) = "#{values[...-1].join(", ")} or #{values.last}"
end
