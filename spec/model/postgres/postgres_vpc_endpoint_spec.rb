# frozen_string_literal: true

require_relative "../spec_helper"
require_relative "../../common/postgres_vpc_endpoint"

RSpec.describe PostgresVpcEndpoint do
  let(:project) { Project.create(name: "test-project") }
  let(:pg) { create_aws_postgres_resource(project:) }
  let(:service_name) { "com.amazonaws.vpce.us-west-2.vpce-svc-0123456789abcdef0" }
  let(:zone_name) { "vpce.clickhouse-dev.com" }
  let(:ve) { Prog::Postgres::PostgresVpcEndpointNexus.assemble(pg.id, service_name:, private_dns_zone: zone_name, dns_records: ["a.vpce.clickhouse-dev.com"]).subject }
  let(:bare) { Prog::Postgres::PostgresVpcEndpointNexus.assemble(pg.id, service_name: service_name.sub("0", "1")).subject }

  def semaphore_count(endpoint, name)
    Semaphore.where(strand_id: endpoint.id, name:).count
  end

  it "answers location and display state through its resource" do
    expect(ve.location).to eq pg.location
    expect(ve.display_location).to eq pg.display_location
    expect(ve.display_state).to eq "creating"
    ve.update(state: "available")
    expect(ve.display_state).to eq "available"
    ve.incr_destroy
    expect(ve.reload.display_state).to eq "deleting"
  end

  it "reports a deleting state once the destroying semaphore is set" do
    ve.incr_destroying
    expect(ve.reload.display_state).to eq "deleting"
  end

  it "reports desired DNS state while a detach is in flight" do
    expect(ve.display_private_dns_zone).to eq zone_name
    expect(ve.display_dns_records).to eq ["a.vpce.clickhouse-dev.com"]
    expect(bare.display_private_dns_zone).to be_nil
    expect(bare.display_dns_records).to eq []

    ve.incr_detach_private_dns_zone
    ve.reload
    expect(ve.display_private_dns_zone).to be_nil
    expect(ve.display_dns_records).to eq []
    expect(ve.dns_record_names).to eq ["a.vpce.clickhouse-dev.com"]
  end

  describe ".validate_private_dns" do
    it "allows neither zone nor records" do
      expect(described_class.validate_private_dns(pg, nil, nil)).to eq [nil, []]
      expect(described_class.validate_private_dns(pg, nil, [])).to eq [nil, []]
    end

    it "refuses records without a zone" do
      expect { described_class.validate_private_dns(pg, nil, ["a.vpce.clickhouse-dev.com"]) }.to raise_error(Validation::ValidationFailed) { expect(it.details).to eq({dns_records: "DNS records need a private DNS zone"}) }
    end

    it "normalizes the zone and records" do
      expect(described_class.validate_private_dns(pg, "VPCE.ClickHouse-dev.com.", ["01.a.VPCE.clickhouse-dev.com."])).to eq ["vpce.clickhouse-dev.com", ["01.a.vpce.clickhouse-dev.com"]]
    end
  end

  describe ".taken_dns_records" do
    it "lists names other endpoints of the zone own" do
      ve
      zone = ve.private_dns_zone
      expect(described_class.taken_dns_records(zone, ["a.vpce.clickhouse-dev.com", "b.vpce.clickhouse-dev.com"])).to eq ["a.vpce.clickhouse-dev.com"]
      expect(described_class.taken_dns_records(zone, ["a.vpce.clickhouse-dev.com"], except: ve)).to eq []
      expect { described_class.refuse_taken_dns_records(zone, ["a.vpce.clickhouse-dev.com"]) }.to raise_error(Validation::ValidationFailed) { expect(it.details).to eq({dns_records: "Already used by another endpoint of this zone: a.vpce.clickhouse-dev.com"}) }
      expect(described_class.refuse_taken_dns_records(zone, ["a.vpce.clickhouse-dev.com"], except: ve)).to be_nil
    end
  end

  describe "#replace_dns_records" do
    it "replaces the records within the zone and asks the nexus to apply them" do
      ve.replace_dns_records(["B.vpce.clickhouse-dev.com", "01.a.vpce.clickhouse-dev.com"])
      expect(ve.reload.dns_record_names).to eq ["b.vpce.clickhouse-dev.com", "01.a.vpce.clickhouse-dev.com"]
      expect(semaphore_count(ve, "update_dns_records")).to eq 1
    end

    it "refuses an endpoint without a zone" do
      expect { bare.replace_dns_records(["a.vpce.clickhouse-dev.com"]) }.to raise_error(Validation::ValidationFailed) { expect(it.details.keys).to eq [:dns_records] }
    end

    it "refuses names of sibling endpoints and a detach in flight" do
      ve
      other = Prog::Postgres::PostgresVpcEndpointNexus.assemble(pg.id, service_name: service_name.sub("0", "2"), private_dns_zone: zone_name, dns_records: ["c.vpce.clickhouse-dev.com"]).subject
      expect { other.replace_dns_records(["a.vpce.clickhouse-dev.com"]) }.to raise_error(Validation::ValidationFailed) { expect(it.details[:dns_records]).to include("Already used") }

      other.incr_detach_private_dns_zone
      expect { other.replace_dns_records(["d.vpce.clickhouse-dev.com"]) }.to raise_error(Validation::ValidationFailed) { expect(it.details[:private_dns_zone]).to include("in progress") }
      expect(other.reload.dns_record_names).to eq ["c.vpce.clickhouse-dev.com"]
    end
  end

  describe "#attach_private_dns_zone" do
    it "creates the zone and its aws resource for an endpoint without one" do
      bare.attach_private_dns_zone("Other.clickhouse-dev.com", ["x.other.clickhouse-dev.com"])
      bare.reload
      expect(bare.private_dns_zone.name).to eq "other.clickhouse-dev.com"
      expect(bare.private_dns_zone.aws_resource).not_to be_nil
      expect(bare.dns_record_names).to eq ["x.other.clickhouse-dev.com"]
      expect(semaphore_count(bare, "update_dns_records")).to eq 1
    end

    it "joins an existing zone of the resource and refuses taken names" do
      ve
      expect { bare.attach_private_dns_zone(zone_name, ["a.vpce.clickhouse-dev.com"]) }.to raise_error(Validation::ValidationFailed) { expect(it.details[:dns_records]).to include("Already used") }
      bare.attach_private_dns_zone(zone_name, ["b.vpce.clickhouse-dev.com"])
      expect(bare.reload.private_dns_zone_id).to eq ve.private_dns_zone_id
      expect(PostgresIntegrationPrivateDnsZone.count).to eq 1
    end

    it "replaces the records when the zone is the endpoint's own and refuses another zone" do
      ve.attach_private_dns_zone(zone_name, ["b.vpce.clickhouse-dev.com"])
      expect(ve.reload.dns_record_names).to eq ["b.vpce.clickhouse-dev.com"]
      expect { ve.attach_private_dns_zone("other.clickhouse-dev.com", ["x.other.clickhouse-dev.com"]) }.to raise_error(Validation::ValidationFailed) { expect(it.details[:private_dns_zone]).to include("detach it first") }
    end

    it "requires records with the zone" do
      expect { bare.attach_private_dns_zone(zone_name, nil) }.to raise_error(Validation::ValidationFailed) { expect(it.details.keys).to eq [:dns_records] }
    end

    it "refuses while a detach is in flight" do
      ve.incr_detach_private_dns_zone
      expect { ve.attach_private_dns_zone(zone_name, ["b.vpce.clickhouse-dev.com"]) }.to raise_error(Validation::ValidationFailed) { expect(it.details[:private_dns_zone]).to include("in progress") }
    end
  end

  describe "#request_private_dns_zone_detach" do
    it "raises the semaphore once and leaves the columns to the nexus" do
      ve.request_private_dns_zone_detach
      expect(semaphore_count(ve, "detach_private_dns_zone")).to eq 1
      expect(ve.reload.private_dns_zone_id).not_to be_nil
      expect { ve.request_private_dns_zone_detach }.to raise_error(Validation::ValidationFailed) { expect(it.details[:private_dns_zone]).to include("in progress") }
      expect(semaphore_count(ve, "detach_private_dns_zone")).to eq 1
    end

    it "refuses an endpoint without a zone" do
      expect { bare.request_private_dns_zone_detach }.to raise_error(Validation::ValidationFailed) { expect(it.details.keys).to eq [:private_dns_zone] }
    end
  end

  describe "provider dispatch" do
    it "answers the region and connection id per provider" do
      ve.aws_resource.update(vpc_endpoint_id: "vpce-0123456789abcdef0", dns_name: "vpce-0123456789abcdef0-abcd.vpce-svc-0123456789abcdef0.us-west-2.vpce.amazonaws.com")
      expect(ve.provider_region).to eq "us-west-2"
      expect(ve.provider_connection_id).to eq "vpce-0123456789abcdef0"
      expect(ve.provider_connection_target).to eq "vpce-0123456789abcdef0-abcd.vpce-svc-0123456789abcdef0.us-west-2.vpce.amazonaws.com"

      gcp_pg = create_gcp_postgres_resource(project:)
      gcp = Prog::Postgres::PostgresVpcEndpointNexus.assemble(gcp_pg.id, service_name: "projects/chc-cell/regions/us-east1/serviceAttachments/chc-cell1").subject
      expect(gcp.provider_region).to eq "us-east1"
      expect(gcp.provider_connection_id).to be_nil
      expect(gcp.provider_connection_target).to be_nil
      gcp.gcp_resource.update(psc_connection_id: "1234", address: "100.65.0.2")
      expect(gcp.provider_connection_id).to eq "1234"
      expect(gcp.provider_connection_target).to eq "100.65.0.2"
    end

    it "creates the zone's provider row for the database's provider" do
      gcp_pg = create_gcp_postgres_resource(project:)
      gcp = Prog::Postgres::PostgresVpcEndpointNexus.assemble(gcp_pg.id, service_name: "projects/chc-cell/regions/us-east1/serviceAttachments/chc-cell1").subject
      gcp.attach_private_dns_zone("us-east1.p.gcp.clickhouse-dev.com", ["a.us-east1.p.gcp.clickhouse-dev.com"])
      zone = gcp.reload.private_dns_zone
      expect(zone.gcp_resource).not_to be_nil
      expect(zone.aws_resource).to be_nil
      gcp.attach_private_dns_zone("us-east1.p.gcp.clickhouse-dev.com", ["b.us-east1.p.gcp.clickhouse-dev.com"])
      expect(PostgresIntegrationPrivateDnsZoneGcpResource.count).to eq 1
    end

    it "has no provider behaviour on metal" do
      metal_pg = create_postgres_resource(project:, location_id: Location::HETZNER_FSN1_ID)
      metal = described_class.new(postgres_resource_id: metal_pg.id, service_name:)
      expect { metal.ensure_private_dns_zone_provider_resource(nil) }.to raise_error(RuntimeError, /metal/)
      expect { metal.provider_region }.to raise_error(RuntimeError, /metal/)
      expect { metal.provider_connection_id }.to raise_error(RuntimeError, /metal/)
      expect { metal.provider_connection_target }.to raise_error(RuntimeError, /metal/)
    end
  end
end
