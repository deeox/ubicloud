# frozen_string_literal: true

class Clover
  def postgres_read_replica_location(pg)
    return pg.location unless (display_name = typecast_params.nonempty_str("read_replica_location"))

    location = Location.for_project(@project.id)[display_name:]
    fail Validation::ValidationFailed.new({read_replica_location: "Invalid location"}) unless location&.visible_or_for_project?(@project.id, @project.visible_location_names)

    if location.id != pg.location_id
      fail Validation::ValidationFailed.new({read_replica_location: "Read replicas in another location are not enabled for this project"}) unless @project.get_ff_postgres_cross_region_read_replica
      # Only AWS and GCP read backups across regions, and not across clouds.
      fail Validation::ValidationFailed.new({read_replica_location: "Read replicas in another location are not supported for this provider"}) unless pg.location.provider == location.provider && %w[aws gcp].include?(location.provider)
    end

    location
  end

  # Replicas take the parent's size, so the replica's location must offer it.
  def validate_cross_region_read_replica(name, pg, location)
    return if location.id == pg.location_id

    validate_postgres_input(name, {"location" => location, "family" => Option::POSTGRES_SIZE_OPTIONS[pg.target_vm_size].family, "size" => pg.target_vm_size,
                                   "storage_size" => pg.target_storage_size_gib, "ha_type" => PostgresResource.ha_type_none, "version" => pg.version})
  rescue Validation::ValidationFailed
    raise Validation::ValidationFailed.new({read_replica_location: "#{location.display_name} does not offer the parent's size"})
  end

  # A resize also resizes the read replicas, so their locations must offer the new size.
  def validate_cross_region_replica_sizes(pg, postgres_params)
    return if postgres_params["size"] == pg.target_vm_size && postgres_params["storage_size"] == pg.target_storage_size_gib

    pg.cross_region_replica_locations.each do |location|
      validate_postgres_input(pg.name, postgres_params.merge("location" => location, "ha_type" => PostgresResource.ha_type_none))
    rescue Validation::ValidationFailed => e
      raise Validation::ValidationFailed.new(e.details.transform_values { "#{it} Not offered in #{location.display_name}, where a read replica runs." })
    end
  end
end
