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
    MD_RAID0 = "md_raid0"
  end

  module Profile
    # bcache writes through to the network volume.
    WRITETHROUGH = "writethrough"
  end

  FORMAT_VERSION = 2

  # Values of JsonField::SIZE besides a share.
  module PartitionSize
    REST = "rest"
  end

  DATA_PATH = "/dat"
  WAL_PATH = "/wal"

  DEFAULT_DATA_VOLUME_ID = "data-0"

  WAL_SHARE_OF_LOCAL_DISKS = 0.25
  WAL_MIN_GIB = 16
  GB_PER_GIB = 1.073741824

  # A server's local disks, all one size.
  LocalDisks = Struct.new(:count, :size_gb)

  include JsonField

  def self.bcache_spec(local_disks, volume_type:, size_gib:, iops:, throughput_mibps:)
    data = network_volume_spec(DEFAULT_DATA_VOLUME_ID, volume_type, size_gib, iops, throughput_mibps)
    configuration_spec(local_disks, [data]) { |cache| {ID => "dat", KIND => Kind::BCACHE, PROFILE => Profile::WRITETHROUGH, CACHE => cache, BACKING => DEFAULT_DATA_VOLUME_ID} }
  end

  def self.network_volume_spec(id, volume_type, size_gib, iops, throughput_mibps)
    {ID => id, KIND => Kind::NETWORK_VOLUME, VOLUME_TYPE => volume_type, SIZE_GIB => size_gib, IOPS => iops, THROUGHPUT_MIBPS => throughput_mibps}
  end

  # Lays out the local disks as the guest assembles them.
  def self.configuration_spec(local_disks, network_volumes)
    wal, cache, partitions, arrays = local_layout(local_disks)
    dat = yield(cache)
    {
      KIND => Kind::STORAGE_CONFIGURATION,
      VERSION => FORMAT_VERSION,
      ID => SecureRandom.uuid,
      CREATED_AT => Time.now.utc.iso8601(6),
      VOLUMES => Array.new(local_disks.count) { {ID => "nvme#{it}", KIND => Kind::LOCAL_DISK, DISK => it} } + network_volumes,
      PARTITIONS => partitions,
      LOGICAL_VOLUMES => arrays + [dat],
      MOUNTS => {WAL_PATH => wal, DATA_PATH => dat[ID]},
    }
  end

  # /wal takes a quarter of local capacity from the first disk, or the whole
  # disk when that much fills it; the rest is cache, striped by md when it
  # spans disks. Members of that array may differ in size.
  def self.local_layout(local_disks)
    disks = Array.new(local_disks.count) { "nvme#{it}" }
    wal_gb = [local_disks.count * local_disks.size_gb * WAL_SHARE_OF_LOCAL_DISKS, WAL_MIN_GIB * GB_PER_GIB].max
    if wal_gb >= local_disks.size_gb
      fail ArgumentError, "no local disk left for the cache" if local_disks.count == 1
      wal, caches, partitions = disks.first, disks.drop(1), []
    else
      wal = "wal"
      caches = ["cache-dev"] + disks.drop(1)
      partitions = [
        {ID => "wal", ON => disks.first, SIZE => {SHARE => local_disks.count * WAL_SHARE_OF_LOCAL_DISKS, MIN_GIB => WAL_MIN_GIB}},
        {ID => "cache-dev", ON => disks.first, SIZE => PartitionSize::REST},
      ]
    end
    return [wal, caches.first, partitions, []] if caches.one?

    [wal, "cache-raid", partitions, [{ID => "cache-raid", KIND => Kind::MD_RAID0, MEMBERS => caches}]]
  end

  def self.network_volume_specs(configuration)
    configuration.fetch(VOLUMES, [].freeze).select { it[KIND] == Kind::NETWORK_VOLUME }
  end

  def self.network?(configuration) = configuration&.dig(KIND) == Kind::STORAGE_CONFIGURATION

  def self.data_device_spec(configuration)
    return unless configuration

    dat = configuration.dig(MOUNTS, DATA_PATH)
    configuration.fetch(LOGICAL_VOLUMES, [].freeze).find { it[ID] == dat }
  end

  def self.find_network_volume_spec(configuration, id) = network_volume_specs(configuration).find { it[ID] == id }

  def self.network_size_gib(configuration) = network_volume_specs(configuration).sum { it[SIZE_GIB] }

  # Ignores the generation fields.
  def self.same_devices?(a, b)
    generation = [ID, CREATED_AT]
    a&.except(*generation) == b&.except(*generation)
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
