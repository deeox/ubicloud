# frozen_string_literal: true

# Network-backed PostgreSQL storage requests: parsing them and checking them
# against provider limits. Fork-only; upstream files call in at one point each.
module NetworkStorage
  LOCAL_NVME = "local-nvme"

  # Storage volume request keys this module validates.
  VOLUME_KEYS = [:network_volume_type, :provisioned_iops, :provisioned_throughput_mibps].freeze

  # Request fields named for the API, keyed by the names the limits use.
  API_KEYS = {provisioned_iops: :network_volume_iops, provisioned_throughput_mibps: :network_volume_throughput_mibps}.freeze

  # Sustained EBS IOPS and throughput (MB/s) per AWS instance type.
  AWS_EBS_BASELINE = YAML.load_file("config/aws_ebs_baseline.yml").freeze

  # Network data volumes offered per PostgreSQL size. The size fixes IOPS and
  # throughput at the instance's sustained EBS limits, within what gp3 allows.
  # The volume size is chosen within min_size_gib..max_size_gib, where
  # min_size_gib is twice the size's local NVMe storage, up to the gp3 maximum.
  SizeProfile = Data.define(:iops, :throughput_mibps, :min_size_gib, :max_size_gib)
  SIZE_PROFILES = {
    NetworkVolume::VolumeType::GP3 => Option::POSTGRES_SIZE_OPTIONS.each_value.filter_map { |size|
      next unless (nvme_gib = Option::AWS_STORAGE_SIZE_OPTIONS.dig(size.family, size.vcpu_count)&.max)

      gp3 = NetworkVolume::LIMITS.fetch(NetworkVolume::VolumeType::GP3)
      baseline = AWS_EBS_BASELINE.fetch(size.name)
      [size.name, SizeProfile.new(
        iops: baseline.fetch("iops").clamp(gp3.iops),
        throughput_mibps: (baseline.fetch("throughput_mbps") * 1_000_000 / 1024**2).floor.clamp(gp3.throughput_mibps),
        min_size_gib: [2 * nvme_gib, gp3.max_size_gib].min,
        max_size_gib: gp3.max_size_gib,
      )]
    }.to_h.freeze,
  }.freeze

  # The network_storage entry for a PostgreSQL size, merged into its size
  # metadata, or an empty hash when the project or size has none.
  def self.size_metadata(project, size)
    return {}.freeze unless project.get_ff_postgres_network_backed_storage

    profiles = SIZE_PROFILES.filter_map { |volume_type, by_size| [volume_type, by_size[size].to_h] if by_size.key?(size) }
    profiles.empty? ? {}.freeze : {network_storage: profiles.to_h}
  end

  # The target_storage_configuration a PostgreSQL create request asks for, or
  # nil for local storage.
  def self.storage_configuration(params, location:, project:, flavor:)
    storage_type = params.nonempty_str("storage_type", LOCAL_NVME)
    size_gib = params.pos_int("network_volume_size_gib")
    iops = params.pos_int("network_volume_iops")
    throughput_mibps = params.pos_int("network_volume_throughput_mibps")

    if storage_type == LOCAL_NVME
      if size_gib || iops || throughput_mibps
        fail Validation::ValidationFailed.new({storage_type: "network volume settings require a network storage type"})
      end
      return
    end

    available_types = volume_types(location)
    unless available_types.include?(storage_type)
      fail Validation::ValidationFailed.new({storage_type: "Invalid storage type. Available options: #{[LOCAL_NVME, *available_types].join(", ")}"})
    end
    unless flavor == PostgresResource.default_flavor && project.get_ff_postgres_network_backed_storage
      fail Validation::ValidationFailed.new({storage_type: "Network storage is not available for this flavor or project"})
    end
    fail Validation::ValidationFailed.new({network_volume_size_gib: "network_volume_size_gib is required for #{storage_type} storage"}) unless size_gib

    # PostgreSQL's own floor, above whatever the provider allows.
    min_size_gib = Config.postgres_network_volume_min_size_gib
    if size_gib < min_size_gib
      fail Validation::ValidationFailed.new({network_volume_size_gib: "network_volume_size_gib must be at least #{min_size_gib} GiB"})
    end

    begin
      validate_volume_config(storage_type, size_gib, iops, throughput_mibps)
    rescue Validation::ValidationFailed => e
      fail Validation::ValidationFailed.new(e.details.to_h { |key, value| [API_KEYS.fetch(key, key), value] })
    end

    PostgresResource.build_storage_configuration(storage_type, size_gib, iops, throughput_mibps)
  end

  # The volume types a location can provision.
  def self.volume_types(location)
    case location.provider_dispatcher_group_name
    when "aws" then [NetworkVolume::VolumeType::GP3, NetworkVolume::VolumeType::IO2].freeze
    when "gcp" then [NetworkVolume::VolumeType::HYPERDISK_BALANCED].freeze
    else [].freeze
    end
  end

  # Checks the network fields of one VM storage volume request.
  def self.validate_storage_volume(volume)
    iops, throughput_mibps = volume.values_at(:provisioned_iops, :provisioned_throughput_mibps)
    if (volume_type = volume[:network_volume_type])
      validate_volume_config(volume_type, volume[:size_gib], iops, throughput_mibps)
    elsif iops || throughput_mibps
      fail Validation::ValidationFailed.new({storage_volumes: "Provisioned IOPS and throughput require a network volume type."})
    end
  end

  def self.validate_volume_config(volume_type, size_gib, iops, throughput_mibps)
    limits = NetworkVolume::LIMITS[volume_type]
    fail Validation::ValidationFailed.new({network_volume_type: "Unsupported network volume type: #{volume_type}"}) unless limits

    unless size_gib.is_a?(Integer) && size_gib.between?(limits.min_size_gib, limits.max_size_gib)
      fail Validation::ValidationFailed.new({network_volume_size_gib: "Size for #{volume_type} must be between #{limits.min_size_gib} and #{limits.max_size_gib} GiB."})
    end

    if iops
      unless limits.iops.cover?(iops)
        fail Validation::ValidationFailed.new({provisioned_iops: "IOPS for #{volume_type} must be between #{limits.iops.begin} and #{limits.iops.end}."})
      end

      max_for_size = limits.max_iops_per_gib * size_gib.to_i
      if iops > max_for_size
        fail Validation::ValidationFailed.new({provisioned_iops: "IOPS for #{volume_type} cannot exceed #{limits.max_iops_per_gib} per GiB, which is #{max_for_size} at #{size_gib} GiB."})
      end
    end

    if throughput_mibps
      unless limits.configurable_throughput?
        fail Validation::ValidationFailed.new({provisioned_throughput_mibps: "Throughput is not configurable for #{volume_type}; it is derived from provisioned IOPS."})
      end

      unless limits.throughput_mibps.cover?(throughput_mibps)
        fail Validation::ValidationFailed.new({provisioned_throughput_mibps: "Throughput for #{volume_type} must be between #{limits.throughput_mibps.begin} and #{limits.throughput_mibps.end} MiB/s."})
      end
    end

    return unless limits.configurable_throughput?

    effective_iops = iops || limits.default_iops
    effective_throughput = throughput_mibps || limits.default_throughput_mibps

    if limits.max_mibps_per_iops && effective_throughput > effective_iops * limits.max_mibps_per_iops
      fail Validation::ValidationFailed.new({provisioned_throughput_mibps: "Throughput for #{volume_type} cannot exceed #{limits.max_mibps_per_iops} MiB/s per provisioned IOPS, which is #{(effective_iops * limits.max_mibps_per_iops).floor} MiB/s at #{effective_iops} IOPS."})
    end

    if limits.min_mibps_per_iops && effective_throughput < effective_iops * limits.min_mibps_per_iops
      fail Validation::ValidationFailed.new({provisioned_throughput_mibps: "Throughput for #{volume_type} must be at least #{(effective_iops * limits.min_mibps_per_iops).ceil} MiB/s at #{effective_iops} IOPS."})
    end
  end
end
