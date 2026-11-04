# frozen_string_literal: true

require_relative "../spec_helper"
require_relative "../../common/postgres_vpc_endpoint"

RSpec.describe PostgresVpcEndpointGcpSubnet do
  let(:project) { Project.create(name: "test-project") }
  let(:pg) { create_gcp_postgres_resource(project:) }

  def assemble(attachment)
    Prog::Postgres::PostgresVpcEndpointNexus.assemble(pg.id, service_name: "projects/chc-cell/regions/us-east1/serviceAttachments/#{attachment}").subject
  end

  it "is created once per resource and region and named after its ubid" do
    subnet = described_class.find_or_create(pg, "us-east1")
    expect(described_class.find_or_create(pg, "us-east1").id).to eq subnet.id
    expect(described_class.find_or_create(pg, "europe-west3").id).not_to eq subnet.id
    expect(subnet.name).to eq "ubicloud-vpce-#{subnet.ubid}"
    expect(subnet.postgres_resource.id).to eq pg.id
  end

  it "knows whether other endpoints still use it" do
    first = assemble("cell1").gcp_resource
    subnet = first.gcp_subnet
    expect(subnet.used_by_other_endpoints?(first)).to be false
    second = assemble("cell2").gcp_resource
    expect(second.gcp_subnet_id).to eq subnet.id
    expect(subnet.used_by_other_endpoints?(first)).to be true
    expect(subnet.gcp_resources.map(&:id)).to contain_exactly(first.id, second.id)
  end
end
