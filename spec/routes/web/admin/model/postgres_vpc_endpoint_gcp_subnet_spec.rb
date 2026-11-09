# frozen_string_literal: true

require_relative "spec_helper"
require_relative "../../../../common/postgres_vpc_endpoint"

RSpec.describe CloverAdmin, "PostgresVpcEndpointGcpSubnet" do
  include AdminModelSpecHelper

  before do
    pg = create_gcp_postgres_resource(project: Project.create(name: "test-project"))
    @instance = Prog::Postgres::PostgresVpcEndpointNexus.assemble(pg.id, service_name: "projects/chc-cell/regions/us-east1/serviceAttachments/chc-cell1").subject.gcp_resource.gcp_subnet
    admin_account_setup_and_login
  end

  it "displays the PostgresVpcEndpointGcpSubnet instance page correctly" do
    click_link "PostgresVpcEndpointGcpSubnet"
    expect(page.status_code).to eq 200
    expect(page.title).to eq "Ubicloud Admin - PostgresVpcEndpointGcpSubnet"

    click_link @instance.admin_label
    expect(page.status_code).to eq 200
    expect(page.title).to eq "Ubicloud Admin - PostgresVpcEndpointGcpSubnet #{@instance.ubid}"
  end
end
