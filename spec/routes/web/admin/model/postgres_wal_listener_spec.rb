# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe CloverAdmin, "PostgresWalListener" do
  include AdminModelSpecHelper

  before do
    postgres_resource = create_postgres_resource(project: Project.create(name: "test-project"), location_id: Location::HETZNER_FSN1_ID)
    @instance = Prog::Postgres::PostgresWalListenerNexus.assemble(postgres_resource_id: postgres_resource.id).subject
    admin_account_setup_and_login
  end

  it "displays the PostgresWalListener instance page correctly" do
    click_link "PostgresWalListener"
    expect(page.status_code).to eq 200
    expect(page.title).to eq "Ubicloud Admin - PostgresWalListener"

    click_link @instance.admin_label
    expect(page.status_code).to eq 200
    expect(page.title).to eq "Ubicloud Admin - PostgresWalListener #{@instance.ubid}"
  end
end
