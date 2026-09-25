# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe PostgresWalListenerClusterAws do
  let(:location) {
    Location.create(name: "us-west-2", provider: "aws", display_name: "aws-us-west-2", ui_name: "AWS us-west-2", visible: true)
  }

  let(:cluster) {
    PostgresWalListenerCluster.create(cluster_name: "cell-cluster") { it.id = location.id }
  }

  it "shares the cluster's id and resolves back to it" do
    cluster
    row = described_class.create(cluster_role_arn: "arn:aws:iam::1:role/cell", s3_principal_arn: "arn:aws:iam::1:root") { it.id = location.id }
    expect(row.id).to eq(cluster.id)
    expect(row.cluster).to eq(cluster)
  end

  it "is reachable from the cluster and goes away with it" do
    cluster
    described_class.create(cluster_role_arn: "arn:aws:iam::1:role/cell") { it.id = location.id }
    expect(cluster.reload.aws.cluster_role_arn).to eq("arn:aws:iam::1:role/cell")

    cluster.destroy
    expect(described_class[location.id]).to be_nil
  end

  it "is absent for a cluster with no AWS config" do
    expect(cluster.aws).to be_nil
  end
end
