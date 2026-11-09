# frozen_string_literal: true

require_relative "spec_helper"
require_relative "../../../../common/postgres_vpc_endpoint"

RSpec.describe CloverAdmin, "PostgresIntegrationPrivateDnsZoneGcpResource" do
  include AdminModelSpecHelper

  before do
    pg = create_gcp_postgres_resource(project: Project.create(name: "test-project"))
    @instance = Prog::Postgres::PostgresVpcEndpointNexus.assemble(pg.id, service_name: "projects/chc-cell/regions/us-east1/serviceAttachments/chc-cell1", private_dns_zone: "us-east1.p.gcp.clickhouse-dev.com", dns_records: ["a.us-east1.p.gcp.clickhouse-dev.com"]).subject.private_dns_zone.gcp_resource
    admin_account_setup_and_login
  end

  it "displays the PostgresIntegrationPrivateDnsZoneGcpResource instance page correctly" do
    click_link "PostgresIntegrationPrivateDnsZoneGcpResource"
    expect(page.status_code).to eq 200
    expect(page.title).to eq "Ubicloud Admin - PostgresIntegrationPrivateDnsZoneGcpResource"

    click_link @instance.admin_label
    expect(page.status_code).to eq 200
    expect(page.title).to eq "Ubicloud Admin - PostgresIntegrationPrivateDnsZoneGcpResource #{@instance.ubid}"
  end
end
