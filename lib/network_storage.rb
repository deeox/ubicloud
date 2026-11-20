# frozen_string_literal: true

# Network-backed PostgreSQL storage requests: parsing them and checking them
# against provider limits. Fork-only.
module NetworkStorage
  LOCAL_NVME = "local-nvme"

  # Network volume request keys.
  VOLUME_KEYS = [:network_volume_type, :provisioned_iops, :provisioned_throughput_mibps, :storage_configuration_id, :storage_configuration_volume].freeze

  # AWS instance types whose local storage spans several disks, as
  # [disk count, GB per disk]. Every other type with local storage has one
  # disk holding all of it.
  AWS_MULTI_DISK = {
    "c6gd.12xlarge" => [2, 1425],
    "c6gd.16xlarge" => [2, 1900],
    "c6id.12xlarge" => [2, 1425],
    "c6id.16xlarge" => [2, 1900],
    "c6id.24xlarge" => [4, 1425],
    "c6id.32xlarge" => [4, 1900],
    "c7gd.12xlarge" => [2, 1425],
    "c7gd.16xlarge" => [2, 1900],
    "c8gd.12xlarge" => [3, 950],
    "c8gd.16xlarge" => [2, 1900],
    "c8gd.24xlarge" => [3, 1900],
    "c8gd.48xlarge" => [6, 1900],
    "c8id.24xlarge" => [2, 2850],
    "c8id.32xlarge" => [2, 3800],
    "c8id.48xlarge" => [3, 3800],
    "c8id.96xlarge" => [6, 3800],
    "i7i.12xlarge" => [3, 3750],
    "i7i.16xlarge" => [4, 3750],
    "i7i.24xlarge" => [6, 3750],
    "i7i.48xlarge" => [12, 3750],
    "i7i.8xlarge" => [2, 3750],
    "i7ie.12xlarge" => [4, 7500],
    "i7ie.18xlarge" => [6, 7500],
    "i7ie.24xlarge" => [8, 7500],
    "i7ie.2xlarge" => [2, 2500],
    "i7ie.48xlarge" => [16, 7500],
    "i7ie.6xlarge" => [2, 7500],
    "i8g.12xlarge" => [3, 3750],
    "i8g.16xlarge" => [4, 3750],
    "i8g.24xlarge" => [6, 3750],
    "i8g.48xlarge" => [12, 3750],
    "i8g.8xlarge" => [2, 3750],
    "i8ge.12xlarge" => [4, 7500],
    "i8ge.18xlarge" => [6, 7500],
    "i8ge.24xlarge" => [8, 7500],
    "i8ge.2xlarge" => [2, 2500],
    "i8ge.48xlarge" => [16, 7500],
    "i8ge.6xlarge" => [2, 7500],
    "m6gd.12xlarge" => [2, 1425],
    "m6gd.16xlarge" => [2, 1900],
    "m6id.12xlarge" => [2, 1425],
    "m6id.16xlarge" => [2, 1900],
    "m6id.24xlarge" => [4, 1425],
    "m6id.32xlarge" => [4, 1900],
    "m6idn.12xlarge" => [2, 1425],
    "m6idn.16xlarge" => [2, 1900],
    "m6idn.24xlarge" => [4, 1425],
    "m6idn.32xlarge" => [4, 1900],
    "m7gd.12xlarge" => [2, 1425],
    "m7gd.16xlarge" => [2, 1900],
    "m8gd.12xlarge" => [3, 950],
    "m8gd.16xlarge" => [2, 1900],
    "m8gd.24xlarge" => [3, 1900],
    "m8gd.48xlarge" => [6, 1900],
    "m8id.24xlarge" => [2, 2850],
    "m8id.32xlarge" => [2, 3800],
    "m8id.48xlarge" => [3, 3800],
    "m8id.96xlarge" => [6, 3800],
    "m8idb.24xlarge" => [2, 2850],
    "m8idb.32xlarge" => [2, 3800],
    "m8idb.48xlarge" => [3, 3800],
    "m8idb.96xlarge" => [6, 3800],
    "r6gd.12xlarge" => [2, 1425],
    "r6gd.16xlarge" => [2, 1900],
    "r6id.12xlarge" => [2, 1425],
    "r6id.16xlarge" => [2, 1900],
    "r6id.24xlarge" => [4, 1425],
    "r6id.32xlarge" => [4, 1900],
    "r7gd.12xlarge" => [2, 1425],
    "r7gd.16xlarge" => [2, 1900],
    "r8gd.12xlarge" => [3, 950],
    "r8gd.16xlarge" => [2, 1900],
    "r8gd.24xlarge" => [3, 1900],
    "r8gd.48xlarge" => [6, 1900],
    "r8id.24xlarge" => [2, 2850],
    "r8id.32xlarge" => [2, 3800],
    "r8id.48xlarge" => [3, 3800],
    "r8id.96xlarge" => [6, 3800],
  }.freeze

  # Request fields named for the API, keyed by the names the limits use.
  API_KEYS = {provisioned_iops: :network_volume_iops, provisioned_throughput_mibps: :network_volume_throughput_mibps}.freeze

  # Per AWS instance type: sustained EBS IOPS, throughput (MB/s), NVMe (GB).
  AWS_EBS_BASELINE = YAML.load_file("config/aws_ebs_baseline.yml").freeze

  # A size's network volume range, as multiples of its local NVMe size.
  MIN_NVME_MULTIPLE = 1
  MAX_NVME_MULTIPLE = 16

  # Per PostgreSQL size: fixed IOPS and throughput, and a volume size range.
  SizeProfile = Data.define(:iops, :throughput_mibps, :min_size_gib, :max_size_gib)
  SIZE_PROFILES = {
    NetworkVolume::VolumeType::GP3 => Option::POSTGRES_SIZE_OPTIONS.each_value.filter_map { |size|
      next unless Option::AWS_FAMILY_OPTIONS.include?(size.family)

      gp3 = NetworkVolume::LIMITS.fetch(NetworkVolume::VolumeType::GP3)
      instance = AWS_EBS_BASELINE.fetch(size.name)
      nvme_gb = instance.fetch("nvme_gb")
      [size.name, SizeProfile.new(
        iops: instance.fetch("iops").clamp(gp3.iops),
        throughput_mibps: (instance.fetch("throughput_mbps") * 1_000_000 / 1024**2).floor.clamp(gp3.throughput_mibps),
        # Both ends cap at the gp3 maximum, so over 64 TiB of NVMe the range is
        # one fixed size.
        min_size_gib: [MIN_NVME_MULTIPLE * nvme_gb, gp3.max_size_gib].min,
        max_size_gib: [MAX_NVME_MULTIPLE * nvme_gb, gp3.max_size_gib].min,
      )]
    }.to_h.freeze,
  }.freeze

  # Whether the AWS family's config offers the storage kind. Other providers
  # are not restricted.
  def self.family_allows?(family, network_storage:)
    return true unless (config = Option::AWS_FAMILY_VM_CONFIG[family])

    config.fetch(network_storage ? :offered_with_network_storage : :offered_with_nvme_storage)
  end

  def self.ensure_family_allows!(size, network_storage:)
    family = Option::POSTGRES_SIZE_OPTIONS.fetch(size).family
    return if family_allows?(family, network_storage:)

    fail Validation::ValidationFailed.new({storage_type: "#{network_storage ? "Network" : "Local NVMe"} storage is not available for the #{family} family"})
  end

  # The storage kinds a size offers in the location listing, and its network
  # volume profile.
  def self.size_metadata(project, location, size)
    family = Option::POSTGRES_SIZE_OPTIONS.fetch(size).family
    volume_types = volume_types(location)
    metadata = {
      offered_with_nvme_storage: family_allows?(family, network_storage: false),
      offered_with_network_storage: !!project.get_ff_postgres_network_backed_storage && family_allows?(family, network_storage: true) && !volume_types.empty?,
    }
    if metadata[:offered_with_network_storage] && (volume_type = volume_types.find { SIZE_PROFILES.dig(it, size) })
      metadata[:network_storage] = {volume_type:, **SIZE_PROFILES.dig(volume_type, size).to_h}
    end
    metadata
  end

  # The target_storage_configuration a PostgreSQL create request asks for, or
  # nil for local storage.
  def self.storage_configuration(params, location:, project:, size:)
    fields = requested_fields(params)
    configuration = if (submitted = submitted_storage_configuration(params, fields))
      submitted_configuration(submitted, location:, project:, size:, tag_cache: fields[:cache])
    else
      requested_configuration(**fields, location:, project:, size:)
    end
    ensure_family_allows!(size, network_storage: PostgresStorageConfiguration.network?(configuration))
    configuration
  end

  # A request names its storage as a configuration or by the simple fields,
  # not both. A storage cache tag may come along, as a client resending the
  # tags it read sends it, so long as it names the configuration's cache.
  def self.submitted_storage_configuration(params, fields)
    return unless (submitted = params.Hash("storage_configuration"))

    if fields.except(:cache).values.any?
      fail Validation::ValidationFailed.new({storage_configuration: "storage_configuration replaces storage_type and the network_volume fields; give one or the other"})
    end
    submitted
  end

  # The tags to store with a configuration. A storage cache tag naming
  # another cache than a network configuration's is rewritten to its cache,
  # so tags read back and resent keep it; without the tag, a resize keeps the
  # current cache anyway.
  def self.tags_with_cache(tags, configuration)
    key = PostgresResource::TagKey::STORAGE_CACHE
    return tags unless PostgresStorageConfiguration.network?(configuration)

    choices = PostgresStorageConfiguration::CACHE_CHOICES
    cache = PostgresStorageConfiguration.cache_choice(configuration)
    tags.map { (it["key"] == key && choices[it["value"]] != choices.fetch(cache)) ? it.merge("value" => cache) : it }
  end

  # Each storage plan route, with what its cache reads from a plan beyond
  # the network volume fields: its cache choice and any settings of its own.
  PLAN_CACHES = {
    "postgres-jolt" => Jolt.method(:plan_settings),
    "postgres-bcache" => ->(_params) { {cache: "bcache"} },
  }.freeze

  # The storage configuration a PostgreSQL create would build for the
  # request, every default resolved. It is stored nowhere and has no
  # generation; the resource that takes it writes its own.
  def self.plan(route, params, location:, project:)
    size = params.nonempty_str!("size")
    option_tree, option_parents = PostgresResource.generate_postgres_options(project)
    begin
      Validation.validate_from_option_tree(option_tree, option_parents, {"location" => location, "family" => Option::POSTGRES_SIZE_OPTIONS[size]&.family, "size" => size})
    rescue Validation::ValidationFailed => e
      fail Validation::ValidationFailed.new({size: "Invalid size for this location."}) if e.details.key?(:family)

      raise e
    end

    if (types = volume_types(location)).empty?
      fail Validation::ValidationFailed.new({location: "#{location.display_name} offers no network storage, so there is no storage to plan"})
    end
    fields = requested_fields(params).except(:cache)
    if fields[:storage_type] == LOCAL_NVME
      fail Validation::ValidationFailed.new({storage_type: "A storage plan needs a network storage type. Available options: #{types.join(", ")}"})
    end

    settings = PLAN_CACHES.fetch(route).call(params)
    ensure_family_allows!(size, network_storage: true)
    # Without the project's jolt flag, the refusal is keyed tags, the field
    # create selects jolt by; it goes with the flag.
    configuration = requested_configuration(**fields, **settings, location:, project:, size:, plan: true)
    configuration.except(PostgresStorageConfiguration::JsonField::ID, PostgresStorageConfiguration::JsonField::CREATED_AT)
  end

  # A submitted configuration, as Clover builds it. It is accepted only where
  # it is exactly what the builder makes for its own settings, which also
  # holds its local layout to the one the guest computes for the size.
  # Clover's copy, with a generation of its own, is the one stored.
  def self.submitted_configuration(submitted, location:, project:, size:, tag_cache:, kept_cache: nil)
    unless (settings = PostgresStorageConfiguration.build_settings(submitted))
      fail Validation::ValidationFailed.new({storage_configuration: "storage_configuration is not a network storage configuration as Clover builds one; plan one with storage-plan"})
    end
    choices = PostgresStorageConfiguration::CACHE_CHOICES
    if tag_cache && choices.fetch(tag_cache) != choices.fetch(settings.cache)
      fail Validation::ValidationFailed.new({tags: "#{PostgresResource::TagKey::STORAGE_CACHE} names #{tag_cache}, but storage_configuration is #{settings.cache}"})
    end

    begin
      if PostgresStorageConfiguration::CACHE_CHOICES.fetch(settings.cache).first == PostgresStorageConfiguration::Kind::JOLT
        Jolt.ensure_takes!(settings.stripes, settings.chunk_n)
      end
      built = requested_configuration(storage_type: settings.volume_type, size_gib: settings.size_gib, iops: settings.iops, throughput_mibps: settings.throughput_mibps,
        cache: settings.cache, location:, project:, size:, kept_cache:, fixed_stripes: settings.stripes, chunk_n: settings.chunk_n)
    rescue Validation::ValidationFailed => e
      fail Validation::ValidationFailed.new({storage_configuration: e.details.map { |key, message| "#{key}: #{message}" }.join("; ")})
    end
    unless PostgresStorageConfiguration.same_devices?(built, submitted)
      fail Validation::ValidationFailed.new({storage_configuration: "storage_configuration differs from what Clover builds for #{size} with its settings; plan one with storage-plan"})
    end
    built
  end

  def self.requested_fields(params)
    {
      storage_type: params.nonempty_str("storage_type"),
      size_gib: params.pos_int("network_volume_size_gib"),
      iops: params.pos_int("network_volume_iops"),
      throughput_mibps: params.pos_int("network_volume_throughput_mibps"),
      cache: requested_cache(params),
    }
  end

  # The cache selected by the request's tags, or nil if unspecified.
  def self.requested_cache(params)
    return unless (tag = params.array(:Hash, "tags")&.find { it["key"] == PostgresResource::TagKey::STORAGE_CACHE })

    cache = tag["value"]
    unless PostgresStorageConfiguration::CACHE_CHOICES.key?(cache)
      fail Validation::ValidationFailed.new({tags: "#{PostgresResource::TagKey::STORAGE_CACHE} must be one of #{PostgresStorageConfiguration::CACHE_CHOICES.keys.join(", ")}"})
    end
    cache
  end

  # kept_cache is the cache the resource already has, which the project
  # flag does not take away.
  def self.requested_configuration(storage_type:, size_gib:, iops:, throughput_mibps:, cache:, location:, project:, size:, kept_cache: nil, fixed_stripes: nil, stripes: nil, chunk_n: nil, plan: false)
    storage_type ||= LOCAL_NVME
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
    unless project.get_ff_postgres_network_backed_storage
      fail Validation::ValidationFailed.new({storage_type: "Network storage is not available for this project"})
    end
    fail Validation::ValidationFailed.new({network_volume_size_gib: "network_volume_size_gib is required for #{storage_type} storage"}) unless size_gib

    # PostgreSQL's own floor, above whatever the provider allows.
    min_size_gib = Config.postgres_network_volume_min_size_gib
    if size_gib < min_size_gib
      fail Validation::ValidationFailed.new({network_volume_size_gib: "network_volume_size_gib must be at least #{min_size_gib} GiB"})
    end

    cache ||= PostgresStorageConfiguration::DEFAULT_CACHE_CHOICE
    kind, = PostgresStorageConfiguration::CACHE_CHOICES.fetch(cache)
    # bcache covers a single volume. jolt lays out fixed_stripes as given,
    # which keeps a resource's stripes between updates; otherwise it takes the
    # stripes requested or the default, with defaults for the chunk size and
    # provisioning wherever the request omits them.
    if kind != PostgresStorageConfiguration::Kind::JOLT
      stripes = 1
    elsif fixed_stripes
      stripes = fixed_stripes
    else
      stripes ||= Jolt.default_stripes(size, storage_type, provider: location.provider_dispatcher_group_name, size_gib:, iops:, throughput_mibps:)
      chunk_n ||= Jolt.default_chunk_n(size, size_gib, stripes)
      default_iops, default_throughput_mibps = Jolt.default_provisioning(size, storage_type, size_gib, stripes, iops:)
      iops ||= default_iops
      throughput_mibps ||= default_throughput_mibps
    end
    begin
      validate_volume_config(storage_type, size_gib, iops, throughput_mibps, stripes:)
    rescue Validation::ValidationFailed => e
      fail Validation::ValidationFailed.new(e.details.to_h { |key, value| [API_KEYS.fetch(key, key), value] })
    end
    ensure_attachable!(size, stripes, location)

    # Without the project flag, nothing newly selects jolt; resources that
    # have it keep it, may change its mode, and pass it to their replicas and
    # restores.
    kept_kind, = PostgresStorageConfiguration::CACHE_CHOICES[kept_cache]
    if kind == PostgresStorageConfiguration::Kind::JOLT && kept_kind != kind && !project.get_ff_postgres_jolt_cache
      fail Validation::ValidationFailed.new({tags: "jolt is not available for this project"})
    end
    # A plan may lay out more stripes than the image assembles.
    if !plan && stripes > Jolt::IMAGE_STRIPES
      fail Validation::ValidationFailed.new({size: "jolt in this image stripes across at most #{Jolt::IMAGE_STRIPES} volumes, not the #{stripes} this layout takes"})
    end
    PostgresResource.build_storage_configuration(storage_type, size_gib, iops, throughput_mibps, vm_size: size, cache:, stripes:, chunk_n: chunk_n || Jolt::DEFAULT_CHUNK_N)
  end

  # The local disks of a PostgreSQL size. Every AWS and GCP size has them;
  # metal sizes, which network storage does not run on, have none.
  def self.local_disks(vm_size)
    option = Option::POSTGRES_SIZE_OPTIONS.fetch(vm_size)
    if (gcp = Option::GCP_FAMILY_VM_CONFIG[option.family])
      PostgresStorageConfiguration::LocalDisks.new(gcp[:shapes].fetch(option.vcpu_count), gcp[:ssd_gib] * PostgresStorageConfiguration::GB_PER_GIB)
    elsif (sizes = Option::AWS_STORAGE_SIZE_OPTIONS[option.family])
      count, size_gb = AWS_MULTI_DISK.fetch(vm_size) { [1, sizes.fetch(option.vcpu_count).first] }
      PostgresStorageConfiguration::LocalDisks.new(count, size_gb)
    end
  end

  # The route's shrink check compares local data sizes. Skip it when the
  # current target, the representative server, or the new configuration uses a
  # network volume: resized_storage_configuration checks data-volume changes in
  # GiB, and a network target's local storage_size is only cache. Model hiding
  # keeps routes from calling PostgresStorageConfiguration.
  def self.skips_local_shrink_check?(pg, configuration)
    pg.network_backed? || pg.representative_server.network_backed? || PostgresStorageConfiguration.network?(configuration)
  end

  # Checks the family's storage kinds only when the family or storage kind
  # changes.
  def self.resized_storage_configuration(pg, params, project:, target_storage_size_gib:, size:)
    configuration = resolve_resized_configuration(pg, params, project:, target_storage_size_gib:, size:)
    network_storage = PostgresStorageConfiguration.network?(configuration)
    family = Option::POSTGRES_SIZE_OPTIONS.fetch(size).family
    unless family == Option::POSTGRES_SIZE_OPTIONS.fetch(pg.target_vm_size).family && network_storage == pg.network_backed?
      ensure_family_allows!(size, network_storage:)
    end
    configuration
  end

  # Fail if the layout has more volumes than the instance can attach.
  def self.ensure_attachable!(size, stripes, location)
    return unless (attachments = Jolt.data_attachments(size, location.provider_dispatcher_group_name)) && stripes > attachments

    fail Validation::ValidationFailed.new({size: "#{size} attaches at most #{attachments} network volumes, not the #{stripes} this layout takes"})
  end

  def self.resolve_resized_configuration(pg, params, project:, target_storage_size_gib:, size:)
    current = pg.target_storage_configuration
    fields = requested_fields(params)
    if (submitted = submitted_storage_configuration(params, fields))
      requested = submitted_configuration(submitted, location: pg.location, project:, size:, tag_cache: fields[:cache], kept_cache: (pg.storage_cache if pg.network_backed?))
      return settle_requested_configuration(pg, requested, current, target_storage_size_gib)
    end
    if fields.values.none?
      unless pg.network_backed?
        ensure_local_fits_after_switch!(pg, target_storage_size_gib)
        return current
      end

      relaid = pg.copy_storage_configuration(vm_size: size)
      ensure_attachable!(size, PostgresStorageConfiguration.network_volume_specs(relaid).size, pg.location)
      return PostgresStorageConfiguration.same_devices?(relaid, current) ? current : relaid
    end

    # Omitted fields keep their values. IOPS and throughput carry over only
    # within a volume type because its limits determine valid values.
    stays_network = pg.network_backed? && fields[:storage_type] != LOCAL_NVME
    # Only a jolt layout has stripes and a chunk size of its own to keep.
    stays_jolt = stays_network && PostgresStorageConfiguration.cache_kind(current) == PostgresStorageConfiguration::Kind::JOLT
    if stays_network
      keeps_type = fields[:storage_type].nil? || fields[:storage_type] == pg.storage_type
      fields[:storage_type] ||= pg.storage_type
      fields[:size_gib] ||= pg.network_volume_size_gib
      fields[:cache] ||= pg.storage_cache
      if keeps_type
        fields[:iops] ||= pg.network_volume_iops
        fields[:throughput_mibps] ||= pg.network_volume_throughput_mibps
      end
    end
    requested = requested_configuration(**fields, location: pg.location, project:, size:, kept_cache: (pg.storage_cache if pg.network_backed?), fixed_stripes: (pg.network_volume_count if stays_jolt), chunk_n: (pg.jolt_chunk_n if stays_jolt))
    settle_requested_configuration(pg, requested, current, target_storage_size_gib)
  end

  # The current configuration where a request asks for the same devices,
  # else the requested one once it holds the data.
  def self.settle_requested_configuration(pg, requested, current, target_storage_size_gib)
    if PostgresStorageConfiguration.same_devices?(requested, current)
      ensure_local_fits_after_switch!(pg, target_storage_size_gib)
      return current
    end

    # A change involving a network volume must hold the current data; the
    # route checks a change between local layouts.
    new_size_gib, field = if requested
      [PostgresStorageConfiguration.network_size_gib(requested), :network_volume_size_gib]
    else
      [pg.local_storage_capacity_gib(target_storage_size_gib), :storage_size]
    end
    ensure_holds_data!(pg, new_size_gib, field)
    requested
  end

  private_class_method :resolve_resized_configuration

  # A switch back to local storage may still be replacing servers on network
  # volumes, whose usage is measured in GiB.
  def self.ensure_local_fits_after_switch!(pg, target_storage_size_gib)
    return if pg.network_backed? || !pg.representative_server.network_backed?

    ensure_holds_data!(pg, pg.local_storage_capacity_gib(target_storage_size_gib), :storage_size)
  end

  def self.ensure_holds_data!(pg, new_size_gib, field)
    return unless new_size_gib < pg.data_capacity_gib
    fail CloverError.new(400, "InvalidRequest", "Metrics unavailable right now to verify scale down safety", {}) unless (usage_gib = pg.data_usage_gib)
    return if pg.storage_size_fits_usage?(new_size_gib, usage_gib)

    fail Validation::ValidationFailed.new({field => "Insufficient storage size is requested. It is only possible to reduce the storage size if the current usage is less than 80% of the requested size."})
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
      validate_single_volume_config(volume_type, volume[:size_gib], iops, throughput_mibps)
    elsif iops || throughput_mibps
      fail Validation::ValidationFailed.new({storage_volumes: "Provisioned IOPS and throughput require a network volume type."})
    end
  end

  # Provider limits apply to each stripe's rounded-up share.
  def self.validate_volume_config(volume_type, size_gib, iops, throughput_mibps, stripes: 1)
    validate_single_volume_config(volume_type, *PostgresStorageConfiguration.stripe_values(volume_type, size_gib, iops, throughput_mibps, stripes))
  rescue Validation::ValidationFailed => e
    raise if stripes == 1
    fail Validation::ValidationFailed.new(e.details.to_h.transform_values { "Each of #{stripes} striped volumes: #{it}" })
  end

  def self.validate_single_volume_config(volume_type, size_gib, iops, throughput_mibps)
    limits = NetworkVolume::LIMITS[volume_type]
    fail Validation::ValidationFailed.new({network_volume_type: "Unsupported network volume type: #{volume_type}"}) unless limits

    unless size_gib.is_a?(Integer) && size_gib.between?(limits.min_size_gib, limits.max_size_gib)
      fail Validation::ValidationFailed.new({network_volume_size_gib: "Size for #{volume_type} must be between #{limits.min_size_gib} and #{limits.max_size_gib} GiB."})
    end

    if iops
      unless limits.iops.cover?(iops)
        fail Validation::ValidationFailed.new({provisioned_iops: "IOPS for #{volume_type} must be between #{limits.iops.begin} and #{limits.iops.end}."})
      end

      # A volume of any size takes the IOPS its type includes.
      max_for_size = [limits.max_iops_per_gib * size_gib.to_i, limits.default_iops].max
      if iops > max_for_size
        fail Validation::ValidationFailed.new({provisioned_iops: "IOPS for #{volume_type} cannot exceed #{max_for_size} at #{size_gib} GiB."})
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
