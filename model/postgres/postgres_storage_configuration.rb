# frozen_string_literal: true

require_relative "../../model"

# One generation of a resource's storage plan: the devices each server gets,
# how they combine, and where they mount.
class PostgresStorageConfiguration < Sequel::Model
  # Keys of a configuration and of the devices it lists.
  module JsonField
    # The configuration's kind, or a device's.
    KIND = "kind"
    VERSION = "version"
    # Identifies the generation, or a device within it. Network volume ids
    # persist across generations, so volumes match the current plan.
    ID = "id"
    # Orders generations.
    CREATED_AT = "created_at"
    # Physical devices: local disks and network volumes.
    VOLUMES = "volumes"
    # Slices of a volume or a logical volume.
    PARTITIONS = "partitions"
    # Devices built from others, such as a cache or an array.
    LOGICAL_VOLUMES = "logical_volumes"
    # Mount paths, each to the id of the device mounted there.
    MOUNTS = "mounts"
    # A local disk's position among the instance's local disks.
    DISK = "disk"
    VOLUME_TYPE = "volume_type"
    SIZE_GIB = "size_gib"
    IOPS = "iops"
    THROUGHPUT_MIBPS = "throughput_mibps"
    # The device a partition is on.
    ON = "on"
    # A partition's size: a PartitionSize, or a share of its device with a floor.
    SIZE = "size"
    SHARE = "share"
    MIN_GIB = "min_gib"
    # A logical volume's inputs, by role.
    CACHE = "cache"
    BACKING = "backing"
    MEMBERS = "members"
    # The network volumes a jolt device stripes across, in stripe order.
    VOLUME_IDS = "volume_ids"
    # jolt's chunk size: the module build its data device loads.
    CHUNK_N = "chunk_n"
    # Names the parameters a logical volume's module runs with.
    PROFILE = "profile"
  end

  # Values of JsonField::KIND. A target_storage_configuration of any other
  # kind reads as local storage.
  module Kind
    STORAGE_CONFIGURATION = "storage_configuration"
    LOCAL_DISK = "local_disk"
    NETWORK_VOLUME = "network_volume"
    BCACHE = "bcache"
    JOLT = "jolt"
    MD_RAID0 = "md_raid0"
  end

  # How far a cache's backing volumes may trail it.
  module Profile
    # The backing volume is always up to date with the cache,
    # and can be resumed directly.
    WRITETHROUGH = "writethrough"
    # The backing volume trails the cache,
    # but can be recovered by WAL replay.
    ORDERED_WRITEBACK = "ordered_writeback"
    # The backing volume trails the cache and may hold writes out of order;
    # never restore from it.
    UNORDERED_WRITEBACK = "unordered_writeback"
  end

  # Values of the chc_postgres_storage_cache tag, each a cache kind and the
  # profile it runs with. The first value for a pair is the one read back.
  CACHE_CHOICES = {
    "bcache" => [Kind::BCACHE, Profile::WRITETHROUGH],
    "jolt" => [Kind::JOLT, Profile::UNORDERED_WRITEBACK],
    "jolt_unordered" => [Kind::JOLT, Profile::UNORDERED_WRITEBACK],
    "jolt_ordered" => [Kind::JOLT, Profile::ORDERED_WRITEBACK],
  }.freeze
  DEFAULT_CACHE_CHOICE = "bcache"

  FORMAT_VERSION = 2

  # Values of JsonField::SIZE besides a share.
  module PartitionSize
    REST = "rest"
  end

  DATA_PATH = "/dat"
  WAL_PATH = "/wal"

  def self.data_volume_id(index) = "data-#{index}"

  DEFAULT_DATA_VOLUME_ID = data_volume_id(0)

  WAL_SHARE_OF_LOCAL_DISKS = 0.25
  WAL_MIN_GIB = 16
  GB_PER_GIB = 1.073741824

  # A server's local disks, all one size.
  LocalDisks = Struct.new(:count, :size_gb)

  def self.bcache_spec(local_disks, volume_type:, size_gib:, iops:, throughput_mibps:)
    data = network_volume_spec(DEFAULT_DATA_VOLUME_ID, volume_type, size_gib, iops, throughput_mibps)
    configuration_spec(local_disks, [data]) do |cache|
      {
        JsonField::ID => "dat",
        JsonField::KIND => Kind::BCACHE,
        JsonField::PROFILE => Profile::WRITETHROUGH,
        JsonField::CACHE => cache,
        JsonField::BACKING => DEFAULT_DATA_VOLUME_ID,
      }
    end
  end

  def self.jolt_spec(local_disks, volume_type:, size_gib:, iops:, throughput_mibps:, profile:, stripes: 1, chunk_n: Jolt::DEFAULT_CHUNK_N)
    fail ArgumentError, "jolt has no build for chunk size #{chunk_n}" unless Jolt::CHUNK_NS.include?(chunk_n)
    fail ArgumentError, "jolt stripes across #{Jolt.list(Jolt::STRIPES)} volumes, not #{stripes}" unless Jolt::STRIPES.include?(stripes)

    share = stripe_values(volume_type, size_gib, iops, throughput_mibps, stripes)
    volumes = Array.new(stripes) { network_volume_spec(data_volume_id(it), volume_type, *share) }
    configuration_spec(local_disks, volumes) do |cache|
      {
        JsonField::ID => "dat",
        JsonField::KIND => Kind::JOLT,
        JsonField::PROFILE => profile,
        JsonField::CHUNK_N => chunk_n,
        JsonField::CACHE => cache,
        JsonField::VOLUME_IDS => volumes.map { it[JsonField::ID] },
      }
    end
  end

  # In a stripe, shares round up to the volume type's minimum IOPS and
  # throughput, which gp3 and Hyperdisk include at no cost.
  def self.stripe_values(volume_type, size_gib, iops, throughput_mibps, stripes)
    return [size_gib, iops, throughput_mibps] if stripes == 1

    size_gib, iops, throughput_mibps = [size_gib, iops, throughput_mibps].map { it && (it + stripes - 1) / stripes }
    limits = NetworkVolume::LIMITS.fetch(volume_type)
    iops = [iops, limits.iops.begin].max if iops
    throughput_mibps = [throughput_mibps, limits.throughput_mibps.begin].max if throughput_mibps && limits.configurable_throughput?
    [size_gib, iops, throughput_mibps]
  end

  def self.network_volume_spec(id, volume_type, size_gib, iops, throughput_mibps)
    {JsonField::ID => id, JsonField::KIND => Kind::NETWORK_VOLUME, JsonField::VOLUME_TYPE => volume_type, JsonField::SIZE_GIB => size_gib, JsonField::IOPS => iops, JsonField::THROUGHPUT_MIBPS => throughput_mibps}
  end

  # Lays out the local disks as the guest assembles them.
  def self.configuration_spec(local_disks, network_volumes)
    wal, cache, partitions, arrays = local_layout(local_disks)
    dat = yield(cache)
    local_volumes = Array.new(local_disks.count) { {JsonField::ID => "nvme#{it}", JsonField::KIND => Kind::LOCAL_DISK, JsonField::DISK => it} }
    {
      JsonField::KIND => Kind::STORAGE_CONFIGURATION,
      JsonField::VERSION => FORMAT_VERSION,
      JsonField::ID => SecureRandom.uuid,
      JsonField::CREATED_AT => Time.now.utc.iso8601(6),
      JsonField::VOLUMES => local_volumes + network_volumes,
      JsonField::PARTITIONS => partitions,
      JsonField::LOGICAL_VOLUMES => arrays + [dat],
      JsonField::MOUNTS => {WAL_PATH => wal, DATA_PATH => dat[JsonField::ID]},
    }
  end

  # /wal takes a quarter of local capacity from the first disk, or the whole
  # disk when that much fills it; the rest is cache, striped by md when it
  # spans disks. Members of that array may differ in size.
  def self.local_layout(local_disks)
    disks = Array.new(local_disks.count) { "nvme#{it}" }
    if wal_size_gb(local_disks) >= local_disks.size_gb
      fail ArgumentError, "no local disk left for the cache" if local_disks.count == 1
      wal, caches, partitions = disks.first, disks.drop(1), []
    else
      wal = "wal"
      caches = ["cache-dev"] + disks.drop(1)
      partitions = [
        {JsonField::ID => "wal", JsonField::ON => disks.first, JsonField::SIZE => {JsonField::SHARE => local_disks.count * WAL_SHARE_OF_LOCAL_DISKS, JsonField::MIN_GIB => WAL_MIN_GIB}},
        {JsonField::ID => "cache-dev", JsonField::ON => disks.first, JsonField::SIZE => PartitionSize::REST},
      ]
    end
    return [wal, caches.first, partitions, []] if caches.one?

    [wal, "cache-raid", partitions, [{JsonField::ID => "cache-raid", JsonField::KIND => Kind::MD_RAID0, JsonField::MEMBERS => caches}]]
  end

  def self.wal_size_gb(local_disks) = [local_disks.count * local_disks.size_gb * WAL_SHARE_OF_LOCAL_DISKS, WAL_MIN_GIB * GB_PER_GIB].max

  # The local storage left for the cache once /wal has its share, in GB.
  def self.cache_size_gb(local_disks)
    total_gb = local_disks.count * local_disks.size_gb
    wal_gb = wal_size_gb(local_disks)
    (wal_gb >= local_disks.size_gb) ? total_gb - local_disks.size_gb : total_gb - wal_gb
  end

  # In stripe order: the order the data device lists them, which jolt
  # stripes by.
  def self.network_volume_specs(configuration)
    volumes = configuration.fetch(JsonField::VOLUMES, [].freeze).select { it[JsonField::KIND] == Kind::NETWORK_VOLUME }
    dat = data_device_spec(configuration)
    order = Array(dat&.[](JsonField::VOLUME_IDS) || dat&.[](JsonField::BACKING))
    volumes.sort_by { order.index(it[JsonField::ID]) }
  end

  def self.network?(configuration) = configuration&.dig(JsonField::KIND) == Kind::STORAGE_CONFIGURATION

  def self.data_device_spec(configuration)
    return unless configuration

    dat = configuration.dig(JsonField::MOUNTS, DATA_PATH)
    configuration.fetch(JsonField::LOGICAL_VOLUMES, [].freeze).find { it[JsonField::ID] == dat }
  end

  def self.find_network_volume_spec(configuration, id) = network_volume_specs(configuration).find { it[JsonField::ID] == id }

  def self.cache_kind(configuration) = data_device_spec(configuration)&.[](JsonField::KIND)

  # The chc_postgres_storage_cache value the configuration was built from.
  def self.cache_choice(configuration)
    return unless (spec = data_device_spec(configuration))

    CACHE_CHOICES.key([spec[JsonField::KIND], spec[JsonField::PROFILE]])
  end

  def self.network_size_gib(configuration) = network_volume_specs(configuration).sum { it[JsonField::SIZE_GIB] }

  # Ignores the generation fields.
  def self.same_devices?(a, b)
    generation = [JsonField::ID, JsonField::CREATED_AT]
    a&.except(*generation) == b&.except(*generation)
  end

  # The builder's inputs for a submitted network configuration: totals across
  # its volumes, its cache choice, stripe count and chunk size. nil where its
  # shape is not one the builder makes, since the readers assume that shape.
  BuildSettings = Data.define(:volume_type, :size_gib, :iops, :throughput_mibps, :cache, :stripes, :chunk_n)

  def self.build_settings(configuration)
    return unless network?(configuration)
    return unless [JsonField::VOLUMES, JsonField::LOGICAL_VOLUMES].all? { (list = configuration[it]).is_a?(Array) && list.all?(Hash) }
    return unless configuration[JsonField::MOUNTS].is_a?(Hash) && (dat = data_device_spec(configuration)) && (cache = cache_choice(configuration))

    ids = configuration[JsonField::VOLUMES].select { it[JsonField::KIND] == Kind::NETWORK_VOLUME }.map { it[JsonField::ID] }
    return if ids.empty? || Array(dat[JsonField::VOLUME_IDS] || dat[JsonField::BACKING]).tally != ids.tally

    volumes = network_volume_specs(configuration)
    share = volumes.first.slice(JsonField::VOLUME_TYPE, JsonField::SIZE_GIB, JsonField::IOPS, JsonField::THROUGHPUT_MIBPS)
    return unless volumes.all? { it.slice(*share.keys) == share } && share[JsonField::SIZE_GIB].is_a?(Integer)
    return unless [share[JsonField::IOPS], share[JsonField::THROUGHPUT_MIBPS]].all? { it.nil? || it.is_a?(Integer) }
    # 16.0 equals 16, so a float chunk size would pass the build list.
    return unless (chunk_n = dat.fetch(JsonField::CHUNK_N, Jolt::DEFAULT_CHUNK_N)).is_a?(Integer)

    stripes = volumes.size
    BuildSettings.new(share[JsonField::VOLUME_TYPE], share[JsonField::SIZE_GIB] * stripes, share[JsonField::IOPS]&.*(stripes),
      share[JsonField::THROUGHPUT_MIBPS]&.*(stripes), cache, stripes, chunk_n)
  end
end

# Table: postgres_storage_configuration
# Columns:
#  id            | uuid                     | PRIMARY KEY
#  owner_id      | uuid                     | NOT NULL
#  created_at    | timestamp with time zone | NOT NULL DEFAULT CURRENT_TIMESTAMP
#  configuration | jsonb                    | NOT NULL
# Indexes:
#  postgres_storage_configuration_pkey                      | PRIMARY KEY btree (id)
#  postgres_storage_configuration_owner_id_created_at_index | btree (owner_id, created_at)
# Foreign key constraints:
#  postgres_storage_configuration_owner_id_fkey | (owner_id) REFERENCES postgres_resource(id) ON DELETE CASCADE
# Referenced By:
#  network_volume | network_volume_storage_configuration_id_fkey | (storage_configuration_id) REFERENCES postgres_storage_configuration(id) ON DELETE SET NULL
