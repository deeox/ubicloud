# frozen_string_literal: true

require_relative "../spec_helper"
require_relative "../../common/postgres_vpc_endpoint"

RSpec.describe PostgresIntegrationPrivateDnsZone do
  let(:project) { Project.create(name: "test-project") }
  let(:pg) { create_aws_postgres_resource(project:) }
  let(:service_name) { "com.amazonaws.vpce.us-west-2.vpce-svc-0123456789abcdef0" }

  describe ".find_or_create" do
    it "creates the zone once and returns it afterwards" do
      zone = described_class.find_or_create(pg, "vpce.clickhouse-dev.com")
      expect(zone.postgres_resource_id).to eq pg.id
      expect(zone.name).to eq "vpce.clickhouse-dev.com"
      expect(described_class.find_or_create(pg, "vpce.clickhouse-dev.com").id).to eq zone.id
      expect(described_class.count).to eq 1
    end

    it "keeps zones of different resources apart" do
      other = create_postgres_resource(project:, location_id: pg.location_id)
      zone = described_class.find_or_create(pg, "vpce.clickhouse-dev.com")
      expect(described_class.find_or_create(other, "vpce.clickhouse-dev.com").id).not_to eq zone.id
    end
  end

  describe "#used_by_other_endpoints?" do
    it "is true only while another endpoint references the zone" do
      first = Prog::Postgres::PostgresVpcEndpointNexus.assemble(pg.id, service_name:, private_dns_zone: "vpce.clickhouse-dev.com", dns_records: ["a.vpce.clickhouse-dev.com"]).subject
      zone = first.private_dns_zone
      expect(zone.used_by_other_endpoints?(first)).to be false

      second = Prog::Postgres::PostgresVpcEndpointNexus.assemble(pg.id, service_name: service_name.sub("0", "1"), private_dns_zone: "vpce.clickhouse-dev.com", dns_records: ["b.vpce.clickhouse-dev.com"]).subject
      expect(second.private_dns_zone_id).to eq zone.id
      expect(zone.used_by_other_endpoints?(first)).to be true
      expect(zone.used_by_other_endpoints?(second)).to be true
    end
  end

  it "destroys its aws resource with it" do
    zone = described_class.find_or_create(pg, "vpce.clickhouse-dev.com")
    PostgresIntegrationPrivateDnsZoneAwsResource.create_with_id(zone, hosted_zone_id: "Z123")
    expect(zone.aws_resource.zone.id).to eq zone.id
    zone.destroy
    expect(PostgresIntegrationPrivateDnsZoneAwsResource.count).to eq 0
  end
end
