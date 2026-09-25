# frozen_string_literal: true

# Network-backed PostgreSQL storage requests: parsing them and checking them
# against provider limits. Fork-only; upstream files call in at one point each.
module NetworkStorage
  # Storage volume request keys this module validates.
  VOLUME_KEYS = [:network_volume_type, :provisioned_iops, :provisioned_throughput_mibps].freeze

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
