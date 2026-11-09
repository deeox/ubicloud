# frozen_string_literal: true

require_relative "spec_helper"
require_relative "../../common/postgres_vpc_endpoint"

RSpec.describe Prog::Postgres::PostgresVpcEndpointNexus do
  let(:project) { Project.create(name: "test-project") }
  let(:pg) { create_aws_postgres_resource(project:) }
  let(:service_name) { "com.amazonaws.vpce.us-west-2.vpce-svc-0123456789abcdef0" }

  def assemble(**kwargs)
    described_class.assemble(pg.id, service_name:, **kwargs)
  end

  def details_of
    yield
    fail "expected a validation failure"
  rescue Validation::ValidationFailed => e
    e.details
  end

  it "creates the endpoint, its aws row and a strand on the aws nexus" do
    st = assemble
    ve = st.subject
    expect(st.prog).to eq "Postgres::Aws::VpcEndpointNexus"
    expect(st.label).to eq "start"
    expect(st.parent_id).to be_nil
    expect(ve).to be_a PostgresVpcEndpoint
    expect(ve.postgres_resource_id).to eq pg.id
    expect(ve.service_name).to eq service_name
    expect(ve.private_dns_zone_id).to be_nil
    expect(ve.dns_record_names).to eq []
    expect(ve.state).to eq "creating"
    expect(ve.aws_resource.service_region).to eq "us-west-2"
    expect(ve.aws_resource.subnet_ids.to_a).to eq []
  end

  it "records the producer region of a cross-region service" do
    ve = assemble(service_name: "com.amazonaws.vpce.eu-west-1.vpce-svc-0123456789abcdef0").subject
    expect(ve.aws_resource.service_region).to eq "eu-west-1"
  end

  it "creates the zone with its aws row and shares it between endpoints" do
    first = assemble(private_dns_zone: "VPCE.clickhouse-dev.com", dns_records: ["a.vpce.clickhouse-dev.com"]).subject
    zone = first.private_dns_zone
    expect(zone.name).to eq "vpce.clickhouse-dev.com"
    expect(zone.aws_resource.hosted_zone_id).to be_nil
    expect(first.dns_record_names).to eq ["a.vpce.clickhouse-dev.com"]

    second = assemble(service_name: service_name.sub("0", "1"), private_dns_zone: "vpce.clickhouse-dev.com", dns_records: ["b.vpce.clickhouse-dev.com"]).subject
    expect(second.private_dns_zone_id).to eq zone.id
    expect(PostgresIntegrationPrivateDnsZoneAwsResource.count).to eq 1
  end

  it "refuses a record another endpoint of the zone owns" do
    assemble(private_dns_zone: "vpce.clickhouse-dev.com", dns_records: ["a.vpce.clickhouse-dev.com"])
    expect(details_of { assemble(service_name: service_name.sub("0", "1"), private_dns_zone: "vpce.clickhouse-dev.com", dns_records: ["a.vpce.clickhouse-dev.com", "b.vpce.clickhouse-dev.com"]) })
      .to eq({dns_records: "Already used by another endpoint of this zone: a.vpce.clickhouse-dev.com"})
    expect(PostgresVpcEndpoint.count).to eq 1
  end

  it "fails without a resource" do
    expect { described_class.assemble(PostgresResource.generate_uuid, service_name:) }.to raise_error RuntimeError, "No existing PostgresResource"
  end

  it "refuses resources outside AWS and GCP" do
    metal = create_postgres_resource(project:, location_id: Location::HETZNER_FSN1_ID)
    expect(details_of { described_class.assemble(metal.id, service_name:) }).to eq({service_name: "VPC endpoints are only supported on AWS and GCP"})
  end

  it "starts the GCP nexus for a GCP database, validating the service attachment first" do
    gcp_pg = create_gcp_postgres_resource(project:)
    expect(details_of { described_class.assemble(gcp_pg.id, service_name:) }.keys).to eq [:service_name]

    st = described_class.assemble(gcp_pg.id, service_name: "projects/chc-cell/regions/us-east1/serviceAttachments/chc-cell1", private_dns_zone: "us-east1.p.gcp.clickhouse-dev.com", dns_records: ["a.us-east1.p.gcp.clickhouse-dev.com"])
    ve = st.subject
    expect(st.prog).to eq "Postgres::Gcp::VpcEndpointNexus"
    expect(ve.aws_resource).to be_nil
    expect(ve.gcp_resource.region).to eq "us-east1"
    expect(ve.gcp_resource.gcp_subnet.region).to eq "us-east1"
    expect(ve.private_dns_zone.gcp_resource).not_to be_nil
    expect(ve.private_dns_zone.aws_resource).to be_nil
  end

  it "validates the service name and the private DNS before touching the database" do
    expect(details_of { assemble(service_name: "vpce-svc-0123456789abcdef0") }.keys).to eq [:service_name]
    expect(details_of { assemble(dns_records: ["a.vpce.clickhouse-dev.com"]) }.keys).to eq [:dns_records]
    expect(details_of { assemble(private_dns_zone: "vpce.clickhouse-dev.com") }.keys).to eq [:dns_records]
    expect(PostgresVpcEndpoint.count).to eq 0
  end

  it "refuses a database that is being deleted" do
    pg.incr_destroying
    expect(details_of { assemble }).to eq({service_name: "The database is being deleted"})
    pg.incr_destroy
    expect(details_of { assemble }).to eq({service_name: "The database is being deleted"})
    expect(PostgresVpcEndpoint.count).to eq 0
  end

  it "waits for the subnet's security groups" do
    pg.private_subnet.private_subnet_aws_resource.update(user_security_group_id: nil, mgmt_security_group_id: nil)
    expect(details_of { assemble }[:service_name]).to include("still being provisioned")
    expect(PostgresVpcEndpoint.count).to eq 0
  end

  it "caps endpoints per resource and refuses a second endpoint to the same service" do
    assemble
    expect(details_of { assemble }[:service_name]).to eq "An endpoint to #{service_name} already exists for this database"

    (PostgresVpcEndpoint::MAX_PER_RESOURCE - 1).times { |i| assemble(service_name: format("com.amazonaws.vpce.us-west-2.vpce-svc-%017x", i)) }
    expect(details_of { assemble(service_name: "com.amazonaws.vpce.us-west-2.vpce-svc-fffffffffffffffff") }[:service_name]).to eq "A database can have at most #{PostgresVpcEndpoint::MAX_PER_RESOURCE} VPC endpoints"
    expect(pg.vpc_endpoints_dataset.count).to eq PostgresVpcEndpoint::MAX_PER_RESOURCE
  end
end
