# frozen_string_literal: true

class Opsapi::App
  POSTGRES_UBID_KINDS = {"pg" => "postgres_resource", "pv" => "postgres_server", "pw" => "postgres_wal_shadow"}.freeze

  # Filters combine with AND. openapi.yml rejects empty values, bounds the
  # limit and the number of ids, and checks the shape of each id.
  def postgres_list
    key = typecast_params.nonempty_str("tag_key")
    value_prefix = typecast_params.nonempty_str("tag_value_prefix")
    location = typecast_params.nonempty_str("location")
    region = typecast_params.nonempty_str("region")
    ids = typecast_params.nonempty_str("ubid")
    limit = typecast_params.pos_int("limit", 50)

    dataset = PostgresResource.dataset

    if key
      tag = Sequel.pg_jsonb_op(:tag)
      matching_tag = DB.from(Sequel.function(:jsonb_array_elements, :tags).as(:tag)).where(tag.get_text("key") => key)
      matching_tag = matching_tag.where(Sequel.like(tag.get_text("value"), "#{DB.dataset.escape_like(value_prefix)}%")) if value_prefix
      dataset = dataset.where(matching_tag.exists)
    elsif value_prefix
      fail CloverError.new(400, "InvalidRequest", "tag_value_prefix requires tag_key")
    end

    dataset = dataset.where(location_id: Location.where(display_name: location).select(:id)) if location
    # A GCP location is named after its region with a gcp- prefix.
    dataset = dataset.where(location_id: Location.where(name: [region, "gcp-#{region}"]).select(:id)) if region
    dataset = dataset.where(id: ids.split(",").map { (it.bytesize == 26) ? UBID.to_uuid(it) : it }) if ids

    {
      items: Opsapi::Serializers::Postgres.serialize(dataset.order(:name, :id).limit(limit).eager(:location).all),
      total: dataset.count,
    }
  end

  # The ubid may be the resource's, or that of one of its servers or of its
  # walshadow; all return the parent resource.
  def postgres_get(ubid)
    kind = POSTGRES_UBID_KINDS[ubid[0, 2]]
    resource_id = case kind
    when "postgres_resource" then UBID.to_uuid(ubid)
    when "postgres_server" then PostgresServer[ubid]&.resource_id
    when "postgres_wal_shadow" then PostgresWalShadow[ubid]&.postgres_resource_id
    end
    check_found_object(resource_id)

    vm = {vm: [:aws_instance, :vm_storage_volumes, {vm_gcp_resource: :location_az}]}
    eager = [:strand, :semaphores, :location, {servers: [:strand, :semaphores, :timeline, vm]}, {postgres_wal_shadow: [:strand, vm]}]
    # The strand and vm loads repeat for the resource, its servers and its
    # walshadow, with identical SQL.
    pg = DB.ignore_duplicate_queries { PostgresResource.where(id: resource_id).eager(eager).all.first }
    check_found_object(pg)

    Opsapi::Serializers::Postgres.serialize(pg, {detailed: true}).merge(requested: {kind:, ubid:})
  end
end
