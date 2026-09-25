# frozen_string_literal: true

Sequel.migration do
  change do
    # Per-location wal-listener cluster config.
    # Cloud-neutral: same structure applies for EKS or GKE cluster.
    create_table(:postgres_wal_listener_cluster) do
      foreign_key :id, :location, type: :uuid, primary_key: true, on_delete: :cascade

      # Cluster name, must match the cluster name on the CSP so a short-lived
      # token can be minted for it.
      column :cluster_name, :text, collate: '"C"', null: false
      # Regional egress CIDR(s) the cluster reaches the primary from (firewall).
      column :egress_cidr, :text, collate: '"C"'
      # Zones the regional cluster has NVMe nodes in (comma-separated), for pod
      # placement. Values are whatever the CSP's node labels carry: physical zone
      # IDs on EKS, zone names on GKE.
      column :zones, :text, collate: '"C"'
    end
  end
end
