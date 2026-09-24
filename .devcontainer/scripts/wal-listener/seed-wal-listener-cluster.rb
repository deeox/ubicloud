# frozen_string_literal: true

# Upsert the per-location `wal_listener_cluster` row. Invoked by
# register-wal-listener-cluster.sh, which supplies the cell inventory; run it
# directly only when seeding a cell the wrapper does not know about.
#
#   bundle exec ruby .devcontainer/scripts/wal-listener/seed-wal-listener-cluster.rb \
#     <location> <cluster_name> <cluster_role_arn> <zones_csv> <egress_csv> [s3_principal_arn]
#
# The row stores no secrets and nothing discovered at runtime. cluster_name is
# the BARE name (not the kubeconfig context, which on EKS is the full ARN): the
# endpoint and CA come from eks:DescribeCluster and each request carries a
# freshly minted STS token, so there is no endpoint, CA or token column to fill.

require_relative "../../../loader"

location_name, cluster_name, cluster_role_arn, zones, egress, s3_principal = ARGV

unless location_name && cluster_name
  warn "usage: seed-wal-listener-cluster.rb <location> <cluster_name> [cluster_role_arn] [zones] [egress] [s3_principal_arn]"
  exit 1
end

location = Location[name: location_name]
unless location
  warn "no such location: #{location_name} (have: #{Location.select_map(:name).join(", ")})"
  warn "register the region first: .devcontainer/scripts/register-pg-region.sh #{location_name} <assume_role>"
  exit 1
end

blank_to_nil = ->(v) { v unless v.to_s.strip.empty? }

attrs = {
  cluster_name:,
  zones: blank_to_nil.call(zones),
  egress_cidr: blank_to_nil.call(egress),
}

# The ARNs live in the AWS-only side table; a non-AWS cell gets no row rather than
# one full of nils.
aws_attrs = {
  cluster_role_arn: blank_to_nil.call(cluster_role_arn),
  s3_principal_arn: blank_to_nil.call(s3_principal),
}
aws_location = location.provider == "aws"
if !aws_location && aws_attrs.values.any?
  warn "ignoring cluster_role_arn/s3_principal_arn: #{location_name} is provider=#{location.provider}, not aws"
end

def print_row(label, row, aws_row)
  puts "#{label}:"
  puts "  cluster_name:     #{row.cluster_name}"
  puts "  zones:            #{row.zones.inspect}"
  puts "  egress_cidr:      #{row.egress_cidr.inspect}"
  puts "  cluster_role_arn: #{aws_row&.cluster_role_arn.inspect}"
  puts "  s3_principal_arn: #{aws_row&.s3_principal_arn.inspect}"
end

if (existing = PostgresWalListenerCluster[location.id])
  print_row("PRIOR", existing, PostgresWalListenerClusterAws[location.id])
  existing.update(**attrs)
  puts "UPDATED #{location_name}."
else
  PostgresWalListenerCluster.create(**attrs) { it.id = location.id }
  puts "CREATED #{location_name}."
end

if aws_location
  if (existing_aws = PostgresWalListenerClusterAws[location.id])
    existing_aws.update(**aws_attrs)
  else
    PostgresWalListenerClusterAws.create(**aws_attrs) { it.id = location.id }
  end
end

print_row("CURRENT", PostgresWalListenerCluster[location.id], PostgresWalListenerClusterAws[location.id])
puts "restart foreman so respirate picks it up: .devcontainer/scripts/start-foreman.sh --restart"
