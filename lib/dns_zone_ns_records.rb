# frozen_string_literal: true

# Gives the names in a location's DNS zone apex an address: A records for
# ns.<zone> (the SOA MNAME) and for <zone> (the apex NS) pointing at the
# public IPs of the zone's DNS server VMs. Without them both names are
# unresolvable, and resolvers that trust the zone's own NS set fail.
#
# Run from a console, e.g.:
#   DnsZoneNsRecords.run("aws-us-west-2", :migrate)
#   DnsZoneNsRecords.run("aws-us-west-2", :rollback)
#
# location is a Location, or its ubid, ui_name, display_name or name.
# migrate adds the missing records; rollback removes every live A record
# at those two names. Both are safe to rerun.
module DnsZoneNsRecords
  def self.run(location, action)
    fail ArgumentError, "action must be :migrate or :rollback" unless %w[migrate rollback].include?(action.to_s)

    location = find_location(location)
    fail "Location #{location.ubid} has no dns_suffix" if location.dns_suffix.to_s.empty?
    zone_name = "#{location.dns_suffix}.#{Config.postgres_service_hostname}"
    zones = DnsZone.where(name: zone_name).all
    fail "Expected one DnsZone named #{zone_name}, found #{zones.count}" unless zones.one?
    dns_zone = zones.first
    names = ["ns.#{zone_name}.", "#{zone_name}."]

    DB.transaction do
      live = live_a_records(dns_zone, names)
      changed = if action.to_s == "migrate"
        ips = dns_zone.dns_servers.flat_map(&:vms).filter_map(&:ip4_string).uniq.sort
        fail "DnsZone #{zone_name} has no DNS server VMs with a public IPv4 address" if ips.empty?

        names.product(ips).reject { |name, ip| live.any? { it.name == name && it.data == ip } }.map do |name, ip|
          DB[:dns_record].insert(id: DnsRecord.generate_uuid, dns_zone_id: dns_zone.id, name:, type: "A", ttl: 3600, data: ip)
          [name, ip]
        end
      else
        # A tombstone row for a name, type and data removes the record from knot.
        live.map do |record|
          DB[:dns_record].insert(id: DnsRecord.generate_uuid, dns_zone_id: dns_zone.id, name: record.name, type: "A", ttl: record.ttl, data: record.data, tombstoned: true)
          [record.name, record.data]
        end
      end

      dns_zone.incr_refresh_dns_servers unless changed.empty?
      Clog.emit("DNS zone ns records #{action}", {dns_zone_ns_records: {zone: zone_name, action: action.to_s, changed:}})
      {zone: zone_name, action: action.to_s, changed:}
    end
  end

  def self.find_location(location)
    return location if location.is_a?(Location)

    candidates = Location.exclude(dns_suffix: nil).all.select do
      [it.ubid, it.ui_name, it.display_name, it.name].include?(location)
    end
    fail "Expected one location with a dns_suffix matching #{location}, found #{candidates.map(&:ubid)}" unless candidates.one?
    candidates.first
  end

  # The latest row for a name and IP decides whether the record is live.
  def self.live_a_records(dns_zone, names)
    dns_zone.records_dataset.where(name: names, type: "A").order(:created_at).all
      .group_by { [it.name, it.data] }
      .filter_map { |_, rows| rows.last unless rows.last.tombstoned }
  end
end
