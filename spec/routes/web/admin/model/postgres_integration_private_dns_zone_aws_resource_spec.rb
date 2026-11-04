# frozen_string_literal: true

require_relative "spec_helper"
require_relative "../../../../common/postgres_vpc_endpoint"

RSpec.describe CloverAdmin, "PostgresIntegrationPrivateDnsZoneAwsResource" do
  include AdminModelSpecHelper

  before do
    pg = create_aws_postgres_resource(project: Project.create(name: "test-project"))
    @instance = Prog::Postgres::PostgresVpcEndpointNexus.assemble(pg.id, service_name: "com.amazonaws.vpce.us-west-2.vpce-svc-0123456789abcdef0", private_dns_zone: "vpce.clickhouse-dev.com", dns_records: ["a.vpce.clickhouse-dev.com"]).subject.private_dns_zone.aws_resource
    admin_account_setup_and_login
  end

  it "displays the PostgresIntegrationPrivateDnsZoneAwsResource instance page correctly" do
    click_link "PostgresIntegrationPrivateDnsZoneAwsResource"
    expect(page.status_code).to eq 200
    expect(page.title).to eq "Ubicloud Admin - PostgresIntegrationPrivateDnsZoneAwsResource"

    click_link @instance.admin_label
    expect(page.status_code).to eq 200
    expect(page.title).to eq "Ubicloud Admin - PostgresIntegrationPrivateDnsZoneAwsResource #{@instance.ubid}"
  end
end
