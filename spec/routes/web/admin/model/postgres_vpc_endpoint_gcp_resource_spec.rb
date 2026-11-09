# frozen_string_literal: true

require_relative "spec_helper"
require_relative "../../../../common/postgres_vpc_endpoint"

RSpec.describe CloverAdmin, "PostgresVpcEndpointGcpResource" do
  include AdminModelSpecHelper

  before do
    pg = create_gcp_postgres_resource(project: Project.create(name: "test-project"))
    @instance = Prog::Postgres::PostgresVpcEndpointNexus.assemble(pg.id, service_name: "projects/chc-cell/regions/us-east1/serviceAttachments/chc-cell1").subject.gcp_resource
    admin_account_setup_and_login
  end

  it "displays the PostgresVpcEndpointGcpResource instance page correctly" do
    click_link "PostgresVpcEndpointGcpResource"
    expect(page.status_code).to eq 200
    expect(page.title).to eq "Ubicloud Admin - PostgresVpcEndpointGcpResource"

    click_link @instance.admin_label
    expect(page.status_code).to eq 200
    expect(page.title).to eq "Ubicloud Admin - PostgresVpcEndpointGcpResource #{@instance.ubid}"
  end
end
