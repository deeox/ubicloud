# frozen_string_literal: true

# With detailed: true this is the lookup used to reach a VM when something is
# broken, so a VM or cloud instance that does not exist yet is reported as
# null instead of failing the response.
class Opsapi::Serializers::Postgres < Serializers::Base
  def self.serialize_internal(pg, options = {})
    location = pg.location
    base = {
      ubid: pg.ubid,
      name: pg.name,
      location: location.display_name,
      tags: pg.tags,
    }

    if options[:detailed]
      representative_is_primary = pg.servers.find(&:is_representative)&.primary?
      base.merge!(
        provider: location.provider,
        ha_type: pg.ha_type,
        target_version: pg.target_version,
        target_vm_size: pg.target_vm_size,
        target_storage_size_gib: pg.target_storage_size_gib,
        strand_label: pg.strand.label,
        semaphores: pg.semaphores.map(&:name),
        created_at: pg.created_at.getutc.iso8601,
        servers: Opsapi::Serializers::PostgresServer.serialize(pg.servers, {location:, representative_is_primary:}),
        wal_shadow: Opsapi::Serializers::PostgresWalShadow.serialize(pg.postgres_wal_shadow, {location:}),
      )
    end

    base
  end
end
