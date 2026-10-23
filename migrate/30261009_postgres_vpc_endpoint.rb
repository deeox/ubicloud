# frozen_string_literal: true

Sequel.migration do
  change do
    create_table(:postgres_integration_private_dns_zone) do
      # UBID.to_base32_n("et") => 474; the zone is only reached through its resource
      column :id, :uuid, primary_key: true, default: Sequel.function(:gen_random_ubid_uuid, 474)
      column :created_at, :timestamptz, null: false, default: Sequel::CURRENT_TIMESTAMP
      foreign_key :postgres_resource_id, :postgres_resource, type: :uuid, null: false
      column :name, :text, collate: '"C"', null: false

      unique [:postgres_resource_id, :name]
    end

    create_table(:postgres_integration_private_dns_zone_aws_resource) do
      foreign_key :id, :postgres_integration_private_dns_zone, type: :uuid, primary_key: true, on_delete: :cascade
      column :hosted_zone_id, :text, collate: '"C"'
    end

    create_table(:postgres_integration_private_dns_zone_gcp_resource) do
      foreign_key :id, :postgres_integration_private_dns_zone, type: :uuid, primary_key: true, on_delete: :cascade
      column :managed_zone, :text, collate: '"C"'
    end

    # A PSC endpoint must live in the region of its service attachment; when
    # that is not the resource's region, the resource's VPC gets one subnet per
    # such region, shared by its endpoints there.
    create_table(:postgres_vpc_endpoint_gcp_subnet) do
      column :id, :uuid, primary_key: true, default: Sequel.function(:gen_random_ubid_uuid, 474)
      column :created_at, :timestamptz, null: false, default: Sequel::CURRENT_TIMESTAMP
      foreign_key :postgres_resource_id, :postgres_resource, type: :uuid, null: false
      column :region, :text, collate: '"C"', null: false
      column :cidr, :cidr
      column :ready, :boolean, null: false, default: false

      unique [:postgres_resource_id, :region]
    end

    create_table(:postgres_vpc_endpoint) do
      column :id, :uuid, primary_key: true, default: Sequel.function(:gen_random_ubid_uuid, 878) # UBID.to_base32_n("ve") => 878
      column :created_at, :timestamptz, null: false, default: Sequel::CURRENT_TIMESTAMP
      foreign_key :postgres_resource_id, :postgres_resource, type: :uuid, null: false
      foreign_key :private_dns_zone_id, :postgres_integration_private_dns_zone, type: :uuid
      column :service_name, :text, collate: '"C"', null: false
      column :dns_records, "text[]", collate: '"C"', null: false, default: Sequel.lit("'{}'::text[]")
      column :state, :text, collate: '"C"', null: false, default: "creating"
      column :error, :text, collate: '"C"'

      unique [:postgres_resource_id, :service_name]
      index :private_dns_zone_id
      constraint(:postgres_vpc_endpoint_state_check, Sequel.lit("state IN ('creating', 'pending_acceptance', 'available', 'failed', 'deleting')"))
      # A zone always carries at least one record and records never exist without a zone
      constraint(:postgres_vpc_endpoint_dns_check, Sequel.lit("(private_dns_zone_id IS NULL) = (cardinality(dns_records) = 0)"))
    end

    create_table(:postgres_vpc_endpoint_aws_resource) do
      foreign_key :id, :postgres_vpc_endpoint, type: :uuid, primary_key: true, on_delete: :cascade
      column :service_region, :text, collate: '"C"', null: false
      column :vpc_endpoint_id, :text, collate: '"C"'
      column :vpc_endpoint_state, :text, collate: '"C"'
      column :dns_name, :text, collate: '"C"'
      column :subnet_ids, "text[]", collate: '"C"', null: false, default: Sequel.lit("'{}'::text[]")
      column :security_group_id, :text, collate: '"C"'
    end

    create_table(:postgres_vpc_endpoint_gcp_resource) do
      foreign_key :id, :postgres_vpc_endpoint, type: :uuid, primary_key: true, on_delete: :cascade
      column :region, :text, collate: '"C"', null: false
      # nil when the endpoint sits in the resource's own subnet
      foreign_key :gcp_subnet_id, :postgres_vpc_endpoint_gcp_subnet, type: :uuid
      column :address, :text, collate: '"C"'
      column :psc_connection_id, :text, collate: '"C"'
      column :psc_connection_status, :text, collate: '"C"'
      column :firewall_rule_priority, :integer

      index :gcp_subnet_id
    end
  end
end
