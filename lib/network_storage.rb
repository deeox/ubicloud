# frozen_string_literal: true

# Network-backed PostgreSQL storage requests: parsing them and checking them
# against provider limits. Fork-only; upstream files call in at one point each.
module NetworkStorage
  LOCAL_NVME = "local-nvme"

  # Storage volume request keys this module validates.
  VOLUME_KEYS = [:network_volume_type, :provisioned_iops, :provisioned_throughput_mibps].freeze

  # Request fields named for the API, keyed by the names the limits use.
  API_KEYS = {provisioned_iops: :network_volume_iops, provisioned_throughput_mibps: :network_volume_throughput_mibps}.freeze

  # Sustained EBS IOPS and throughput (MB/s) and local NVMe size (GB) per AWS
  # instance type.
  AWS_EBS_BASELINE = YAML.load_file("config/aws_ebs_baseline.yml").freeze

  # Network data volumes offered per PostgreSQL size: IOPS and throughput are
  # fixed, and the volume size is chosen within min_size_gib..max_size_gib.
  SizeProfile = Data.define(:iops, :throughput_mibps, :min_size_gib, :max_size_gib)
  SIZE_PROFILES = {
    NetworkVolume::VolumeType::GP3 => Option::POSTGRES_SIZE_OPTIONS.each_value.filter_map { |size|
      next unless Option::AWS_FAMILY_OPTIONS.include?(size.family)

      gp3 = NetworkVolume::LIMITS.fetch(NetworkVolume::VolumeType::GP3)
      instance = AWS_EBS_BASELINE.fetch(size.name)
      [size.name, SizeProfile.new(
        iops: instance.fetch("iops").clamp(gp3.iops),
        throughput_mibps: (instance.fetch("throughput_mbps") * 1_000_000 / 1024**2).floor.clamp(gp3.throughput_mibps),
        # Sizes with more than 32 TiB of NVMe get one fixed volume at the gp3
        # maximum rather than none.
        min_size_gib: [2 * instance.fetch("nvme_gb"), gp3.max_size_gib].min,
        max_size_gib: gp3.max_size_gib,
      )]
    }.to_h.freeze,
  }.freeze

  # The network_storage entry for a PostgreSQL size in a location, merged into
  # its size metadata, or an empty hash when the project or size has none. A
  # size offers one volume type: the first the location can provision.
  def self.size_metadata(project, location, size)
    return {}.freeze unless project.get_ff_postgres_network_backed_storage

    volume_types(location).each do |volume_type|
      if (profile = SIZE_PROFILES.dig(volume_type, size))
        return {network_storage: {volume_type:, **profile.to_h}}
      end
    end
    {}.freeze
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
