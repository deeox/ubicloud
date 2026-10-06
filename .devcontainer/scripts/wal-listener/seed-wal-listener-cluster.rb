# frozen_string_literal: true

# Upsert a location's wal_listener_cluster row; normally run by
# register-wal-listener-cluster.sh.
#
#   bundle exec ruby .devcontainer/scripts/wal-listener/seed-wal-listener-cluster.rb \
#     <location> <cluster_name> [key=value ...]
#
# cluster_name is the bare name, not a kubeconfig context. Keys: zones,
# egress_cidr; AWS: cluster_role_arn, s3_principal_arn; GCP:
# cluster_project_id, gcs_principal. A blank value clears the column.

require_relative "../../../loader"

NEUTRAL_KEYS = %i[zones egress_cidr].freeze
PROVIDER_KEYS = {
  "aws" => [PostgresWalListenerClusterAws, %i[cluster_role_arn s3_principal_arn]],
  "gcp" => [PostgresWalListenerClusterGcp, %i[cluster_project_id gcs_principal]],
}.freeze

location_name, cluster_name, *pairs = ARGV

unless location_name && cluster_name
  warn "usage: seed-wal-listener-cluster.rb <location> <cluster_name> [key=value ...]"
  exit 1
end

location = Location[name: location_name]
unless location
  warn "no such location: #{location_name} (have: #{Location.select_map(:name).join(", ")})"
  warn "register the region first (register-pg-region.sh / register-pg-gcp-region.sh)"
  exit 1
end

options = pairs.to_h do |pair|
  key, value = pair.split("=", 2)
  abort "not key=value: #{pair.inspect}" unless value
  [key.to_sym, (value unless value.strip.empty?)]
end

side_model, side_keys = PROVIDER_KEYS[location.provider]
unknown = options.keys - NEUTRAL_KEYS - side_keys.to_a
abort "unknown or not applicable to provider=#{location.provider}: #{unknown.join(", ")}" unless unknown.empty?

def upsert(model, id, attrs)
  if (existing = model[id])
    existing.update(**attrs)
  else
    model.create(**attrs) { it.id = id }
  end
end

def print_row(label, row)
  puts "#{label}:"
  puts "  cluster_name: #{row.cluster_name}"
  row.values.except(:id, :cluster_name).each { |k, v| puts "  #{k}: #{v.inspect}" }
  side = row.aws || row.gcp
  side&.values&.except(:id)&.each { |k, v| puts "  #{k}: #{v.inspect}" }
end

existing = PostgresWalListenerCluster[location.id]
print_row("PRIOR", existing) if existing
upsert(PostgresWalListenerCluster, location.id, {cluster_name:, **options.slice(*NEUTRAL_KEYS)})
upsert(side_model, location.id, options.slice(*side_keys)) if side_model
puts "#{existing ? "UPDATED" : "CREATED"} #{location_name}."

print_row("CURRENT", PostgresWalListenerCluster[location.id])
puts "restart foreman so respirate picks it up: .devcontainer/scripts/start-foreman.sh --restart"
