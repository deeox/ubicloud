# frozen_string_literal: true

# Checks what the PostgresStorageConfiguration builders produce: ids resolve
# and are unique, and each logical volume gets inputs its kind accepts.
module StorageConfigurationGrammar
  include PostgresStorageConfiguration::JsonField

  Kind = PostgresStorageConfiguration::Kind
  FORMAT_VERSION = PostgresStorageConfiguration::FORMAT_VERSION
  WAL_PATH = PostgresStorageConfiguration::WAL_PATH
  DATA_PATH = PostgresStorageConfiguration::DATA_PATH

  # The inputs each logical volume kind takes, by role, and the device kinds
  # each role accepts. Only compositions servers can assemble appear here.
  LOGICAL_INPUTS = {
    Kind::BCACHE => {CACHE => [:local], BACKING => [Kind::NETWORK_VOLUME]},
    Kind::JOLT => {CACHE => [:local], VOLUME_IDS => [Kind::NETWORK_VOLUME]},
    Kind::MD_RAID0 => {MEMBERS => [:local]},
  }.freeze

  # Raises unless the configuration is well formed and describes devices
  # servers can assemble.
  def self.validate!(configuration)
    unless configuration[KIND] == Kind::STORAGE_CONFIGURATION && configuration[VERSION] == FORMAT_VERSION
      fail ArgumentError, "not a version #{FORMAT_VERSION} storage configuration"
    end

    devices = configuration.values_at(VOLUMES, PARTITIONS, LOGICAL_VOLUMES).flatten
    ids = devices.map { it[ID] }
    fail ArgumentError, "duplicate device ids" unless ids.uniq.size == ids.size
    by_id = devices.to_h { [it[ID], it] }

    # Whether a device sits entirely on local disks. A device met again
    # while its own inputs are being checked closes a cycle.
    checking = Set.new
    local = lambda do |id|
      device = by_id.fetch(id) { fail ArgumentError, "unknown device #{id}" }
      fail ArgumentError, "devices form a cycle through #{id}" unless checking.add?(id)
      result = if device[KIND] == Kind::LOCAL_DISK
        true
      elsif device.key?(ON)
        local.call(device[ON])
      elsif device[KIND] == Kind::MD_RAID0
        device[MEMBERS].all? { local.call(it) }
      else
        false
      end
      checking.delete(id)
      result
    end

    configuration[PARTITIONS].each { by_id.fetch(it[ON]) { |on| fail ArgumentError, "unknown device #{on}" } }
    configuration[LOGICAL_VOLUMES].each do |lv|
      inputs = LOGICAL_INPUTS.fetch(lv[KIND]) { fail ArgumentError, "unsupported logical volume kind #{lv[KIND]}" }
      inputs.each do |role, accepted|
        Array(lv.fetch(role) { fail ArgumentError, "#{lv[ID]} lacks #{role}" }).each do |id|
          ok = accepted.any? { (it == :local) ? local.call(id) : by_id.dig(id, KIND) == it }
          fail ArgumentError, "#{lv[ID]} cannot take #{id} as #{role}" unless ok
        end
      end
    end

    mounts = configuration[MOUNTS]
    fail ArgumentError, "mounts must be #{WAL_PATH} and #{DATA_PATH}" unless mounts.keys.sort == [DATA_PATH, WAL_PATH]
    mounts.each_value { by_id.fetch(it) { |id| fail ArgumentError, "unknown device #{id}" } }
  end
end
