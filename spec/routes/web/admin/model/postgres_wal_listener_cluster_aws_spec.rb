# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe CloverAdmin, "PostgresWalListenerClusterAws" do
  include AdminModelSpecHelper

  before do
    PostgresWalListenerCluster.create(cluster_name: "test-cluster") { it.id = Location::HETZNER_FSN1_ID }
    @instance = PostgresWalListenerClusterAws.create(cluster_role_arn: "arn:aws:iam::423535493707:role/ClickgresCellManagementAccessRole") { it.id = Location::HETZNER_FSN1_ID }
    admin_account_setup_and_login
  end

  it "displays the PostgresWalListenerClusterAws instance page correctly" do
    click_link "PostgresWalListenerClusterAws"
    expect(page.status_code).to eq 200
    expect(page.title).to eq "Ubicloud Admin - PostgresWalListenerClusterAws"

    click_link @instance.admin_label
    expect(page.status_code).to eq 200
    expect(page.title).to eq "Ubicloud Admin - PostgresWalListenerClusterAws #{@instance.ubid}"
  end
end
