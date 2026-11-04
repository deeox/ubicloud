# frozen_string_literal: true

require_relative "../spec_helper"
require_relative "../common/postgres_vpc_endpoint"

RSpec.describe Serializers::PostgresVpcEndpoint do
  let(:project) { Project.create(name: "test-project") }
  let(:pg) { create_aws_postgres_resource(project:) }
  let(:service_name) { "com.amazonaws.vpce.eu-west-1.vpce-svc-0123456789abcdef0" }
  let(:ve) { Prog::Postgres::PostgresVpcEndpointNexus.assemble(pg.id, service_name:, private_dns_zone: "vpce.clickhouse-dev.com", dns_records: ["a.vpce.clickhouse-dev.com"]).subject }

  it "serializes the endpoint with its aws block" do
    ve.private_dns_zone.aws_resource.update(hosted_zone_id: "Z123")
    ve.aws_resource.update(vpc_endpoint_id: "vpce-0123456789abcdef0", vpc_endpoint_state: "pendingAcceptance", dns_name: "vpce-0123456789abcdef0-abc.vpce-svc-0123456789abcdef0.us-west-2.vpce.amazonaws.com", subnet_ids: Sequel.pg_array(["subnet-a"], :text), security_group_id: "sg-vpce")
    ve.update(state: "pending_acceptance")

    expect(described_class.serialize(ve)).to eq({
      id: ve.ubid,
      postgres_id: pg.ubid,
      location: pg.display_location,
      state: "pending_acceptance",
      error: nil,
      service_name:,
      private_dns_zone: "vpce.clickhouse-dev.com",
      dns_records: ["a.vpce.clickhouse-dev.com"],
      created_at: ve.created_at.iso8601,
      aws: {
        service_region: "eu-west-1",
        vpc_endpoint_id: "vpce-0123456789abcdef0",
        vpc_endpoint_state: "pendingAcceptance",
        dns_name: "vpce-0123456789abcdef0-abc.vpce-svc-0123456789abcdef0.us-west-2.vpce.amazonaws.com",
        subnet_ids: ["subnet-a"],
        security_group_id: "sg-vpce",
        hosted_zone_id: "Z123",
      },
      gcp: nil,
    })
  end

  it "serializes a GCP endpoint with its gcp block" do
    gcp_pg = create_gcp_postgres_resource(project:)
    gcp = Prog::Postgres::PostgresVpcEndpointNexus.assemble(gcp_pg.id, service_name: "projects/chc-cell/regions/us-east1/serviceAttachments/chc-cell1", private_dns_zone: "us-east1.p.gcp.clickhouse-dev.com", dns_records: ["a.us-east1.p.gcp.clickhouse-dev.com"]).subject
    gcp.private_dns_zone.gcp_resource.update(managed_zone: "ubicloud-zone")
    gcp.gcp_resource.update(address: "100.65.0.18", psc_connection_id: "1234", psc_connection_status: "PENDING")
    gcp.gcp_resource.gcp_subnet.update(cidr: "100.65.0.16/28")

    data = described_class.serialize(gcp)
    expect(data[:aws]).to be_nil
    expect(data[:gcp]).to eq({
      region: "us-east1",
      address: "100.65.0.18",
      psc_connection_id: "1234",
      psc_connection_status: "PENDING",
      subnet_cidr: "100.65.0.16/28",
      managed_zone: "ubicloud-zone",
    })

    local = Prog::Postgres::PostgresVpcEndpointNexus.assemble(gcp_pg.id, service_name: "projects/chc-cell/regions/us-central1/serviceAttachments/chc-cell0").subject
    expect(described_class.serialize(local)[:gcp]).to include(subnet_cidr: nil, managed_zone: nil)
  end

  it "shows the requested DNS state during a detach and no zone without one" do
    ve.incr_detach_private_dns_zone
    data = described_class.serialize(ve.reload)
    expect(data[:private_dns_zone]).to be_nil
    expect(data[:dns_records]).to eq []
    expect(data[:aws][:hosted_zone_id]).to be_nil

    bare = Prog::Postgres::PostgresVpcEndpointNexus.assemble(pg.id, service_name: service_name.sub("0", "1")).subject
    data = described_class.serialize(bare)
    expect(data[:private_dns_zone]).to be_nil
    expect(data[:dns_records]).to eq []
    expect(data[:aws][:hosted_zone_id]).to be_nil
  end
end
