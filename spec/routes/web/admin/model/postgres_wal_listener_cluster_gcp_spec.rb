# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe CloverAdmin, "PostgresWalListenerClusterGcp" do
  include AdminModelSpecHelper

  before do
    PostgresWalListenerCluster.create(cluster_name: "test-cluster") { it.id = Location::HETZNER_FSN1_ID }
    @instance = PostgresWalListenerClusterGcp.create(gcs_principal: "serviceAccount:wal-listener@clickgres-dev-us-east1-cell0.iam.gserviceaccount.com") { it.id = Location::HETZNER_FSN1_ID }
    admin_account_setup_and_login
  end

  it "displays the PostgresWalListenerClusterGcp instance page correctly" do
    click_link "PostgresWalListenerClusterGcp"
    expect(page.status_code).to eq 200
    expect(page.title).to eq "Ubicloud Admin - PostgresWalListenerClusterGcp"

    click_link @instance.admin_label
    expect(page.status_code).to eq 200
    expect(page.title).to eq "Ubicloud Admin - PostgresWalListenerClusterGcp #{@instance.ubid}"
  end
end
