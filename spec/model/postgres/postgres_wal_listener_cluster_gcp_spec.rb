# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe PostgresWalListenerClusterGcp do
  let(:location) {
    Location.create(name: "gcp-us-east1", provider: "gcp", display_name: "gcp-us-east1", ui_name: "GCP us-east1", visible: true)
  }

  let(:cluster) {
    PostgresWalListenerCluster.create(cluster_name: "cell-cluster") { it.id = location.id }
  }

  it "shares the cluster's id and resolves back to it" do
    cluster
    row = described_class.create(gcs_principal: "serviceAccount:wal-listener@p.iam.gserviceaccount.com") { it.id = location.id }
    expect(row.id).to eq(cluster.id)
    expect(row.cluster).to eq(cluster)
  end

  it "is reachable from the cluster and goes away with it" do
    cluster
    described_class.create(gcs_principal: "serviceAccount:wal-listener@p.iam.gserviceaccount.com") { it.id = location.id }
    expect(cluster.reload.gcp.gcs_principal).to eq("serviceAccount:wal-listener@p.iam.gserviceaccount.com")

    cluster.destroy
    expect(described_class[location.id]).to be_nil
  end

  it "is absent for a cluster with no GCP config" do
    expect(cluster.gcp).to be_nil
  end
end
