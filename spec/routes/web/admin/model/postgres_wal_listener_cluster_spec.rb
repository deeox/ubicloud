# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe CloverAdmin, "PostgresWalListenerCluster" do
  include AdminModelSpecHelper

  before do
    @instance = PostgresWalListenerCluster.create(cluster_name: "test-cluster") { it.id = Location::HETZNER_FSN1_ID }
    admin_account_setup_and_login
  end

  it "displays the PostgresWalListenerCluster instance page correctly" do
    click_link "PostgresWalListenerCluster"
    expect(page.status_code).to eq 200
    expect(page.title).to eq "Ubicloud Admin - PostgresWalListenerCluster"

    click_link @instance.admin_label
    expect(page.status_code).to eq 200
    expect(page.title).to eq "Ubicloud Admin - PostgresWalListenerCluster #{@instance.ubid}"
  end
end
