# frozen_string_literal: true

require_relative "../../spec_helper"
require_relative "../../../../common/postgres_vpc_endpoint"

RSpec.describe Clover, "postgres vpc-endpoint" do
  let(:user) { create_account }
  let(:project) { project_with_default_policy(user) }
  let(:pg) do
    pg = create_aws_postgres_resource(project:)
    create_postgres_server(resource: pg)
    pg
  end
  let(:service_name) { "com.amazonaws.vpce.us-west-2.vpce-svc-0123456789abcdef0" }

  def base
    "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/vpc-endpoint"
  end

  def assemble(**kwargs)
    Prog::Postgres::PostgresVpcEndpointNexus.assemble(pg.id, service_name:, **kwargs).subject
  end

  def semaphore_count(ve, name)
    Semaphore.where(strand_id: ve.id, name:).count
  end

  describe "unauthenticated" do
    it "cannot perform authenticated operations" do
      ve = assemble
      [
        [:get, base],
        [:post, base],
        [:get, "#{base}/#{ve.ubid}"],
        [:patch, "#{base}/#{ve.ubid}"],
        [:post, "#{base}/#{ve.ubid}/refresh"],
        [:delete, "#{base}/#{ve.ubid}"],
      ].each do |method, path|
        send method, path
        expect(last_response).to have_api_error(401, "must include personal access token in Authorization header")
      end
    end
  end

  describe "authenticated" do
    before do
      login_api
    end

    it "returns 404 when the project opted out through the feature flag" do
      project.set_ff_postgres_vpc_endpoint(false)
      get base
      expect(last_response).to have_api_error(404, "VPC endpoints are not enabled for this database")
    end

    it "returns 404 for a database outside AWS and GCP" do
      metal_pg = create_postgres_resource(project:, location_id: Location::HETZNER_FSN1_ID)
      create_postgres_server(resource: metal_pg)
      get "/project/#{project.ubid}/location/#{metal_pg.display_location}/postgres/#{metal_pg.name}/vpc-endpoint"
      expect(last_response).to have_api_error(404, "VPC endpoints are not enabled for this database")
    end

    it "lists the endpoints of the database" do
      ve = assemble
      get base

      expect(last_response.status).to eq 200
      body = JSON.parse(last_response.body)
      expect(body["count"]).to eq 1
      expect(body["items"].first["id"]).to eq ve.ubid
    end

    it "creates an endpoint with private DNS" do
      post base, {service_name:, private_dns_zone: "VPCE.clickhouse-dev.com", dns_records: ["a.vpce.clickhouse-dev.com", "01.b.vpce.clickhouse-dev.com"]}.to_json

      expect(last_response.status).to eq 200
      body = JSON.parse(last_response.body)
      expect(body["postgres_id"]).to eq pg.ubid
      expect(body["state"]).to eq "creating"
      expect(body["service_name"]).to eq service_name
      expect(body["private_dns_zone"]).to eq "vpce.clickhouse-dev.com"
      expect(body["dns_records"]).to eq ["a.vpce.clickhouse-dev.com", "01.b.vpce.clickhouse-dev.com"]
      expect(body["aws"]["service_region"]).to eq "us-west-2"
      expect(pg.vpc_endpoints.count).to eq 1
    end

    it "creates an endpoint without private DNS" do
      post base, {service_name:}.to_json

      expect(last_response.status).to eq 200
      body = JSON.parse(last_response.body)
      expect(body["private_dns_zone"]).to be_nil
      expect(body["dns_records"]).to eq []
    end

    it "rejects invalid input" do
      post base, {service_name: "vpce-svc-0123456789abcdef0"}.to_json
      expect(last_response).to have_api_error(400, "Validation failed for following fields: service_name")

      post base, {service_name:, dns_records: ["a.vpce.clickhouse-dev.com"]}.to_json
      expect(last_response).to have_api_error(400, "Validation failed for following fields: dns_records")
      expect(pg.vpc_endpoints.count).to eq 0
    end

    it "shows an endpoint and 404s on an unknown one" do
      ve = assemble
      get "#{base}/#{ve.ubid}"
      expect(last_response.status).to eq 200
      expect(JSON.parse(last_response.body)["id"]).to eq ve.ubid

      get "#{base}/#{PostgresVpcEndpoint.generate_ubid}"
      expect(last_response.status).to eq 404
    end

    describe "patch" do
      it "replaces the records within the zone" do
        ve = assemble(private_dns_zone: "vpce.clickhouse-dev.com", dns_records: ["a.vpce.clickhouse-dev.com"])
        patch "#{base}/#{ve.ubid}", {dns_records: ["b.vpce.clickhouse-dev.com"]}.to_json

        expect(last_response.status).to eq 200
        expect(JSON.parse(last_response.body)["dns_records"]).to eq ["b.vpce.clickhouse-dev.com"]
        expect(semaphore_count(ve, "update_dns_records")).to eq 1
      end

      it "attaches a zone to an endpoint without one" do
        ve = assemble
        patch "#{base}/#{ve.ubid}", {private_dns_zone: "vpce.clickhouse-dev.com", dns_records: ["a.vpce.clickhouse-dev.com"]}.to_json

        expect(last_response.status).to eq 200
        body = JSON.parse(last_response.body)
        expect(body["private_dns_zone"]).to eq "vpce.clickhouse-dev.com"
        expect(body["dns_records"]).to eq ["a.vpce.clickhouse-dev.com"]
      end

      it "detaches the zone with an empty private_dns_zone" do
        ve = assemble(private_dns_zone: "vpce.clickhouse-dev.com", dns_records: ["a.vpce.clickhouse-dev.com"])
        patch "#{base}/#{ve.ubid}", {private_dns_zone: ""}.to_json

        expect(last_response.status).to eq 200
        body = JSON.parse(last_response.body)
        expect(body["private_dns_zone"]).to be_nil
        expect(body["dns_records"]).to eq []
        expect(semaphore_count(ve, "detach_private_dns_zone")).to eq 1
        expect(ve.reload.private_dns_zone_id).not_to be_nil
      end

      it "refuses records together with a detach" do
        ve = assemble(private_dns_zone: "vpce.clickhouse-dev.com", dns_records: ["a.vpce.clickhouse-dev.com"])
        patch "#{base}/#{ve.ubid}", {private_dns_zone: "", dns_records: ["b.vpce.clickhouse-dev.com"]}.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: dns_records")
        expect(semaphore_count(ve, "detach_private_dns_zone")).to eq 0
      end

      it "changes nothing for an empty body" do
        ve = assemble
        patch "#{base}/#{ve.ubid}", {}.to_json
        expect(last_response.status).to eq 200
        expect(JSON.parse(last_response.body)["id"]).to eq ve.ubid
      end
    end

    it "asks a failed endpoint to retry" do
      ve = assemble
      ve.update(state: "failed", error: "not authorized")
      post "#{base}/#{ve.ubid}/refresh"

      expect(last_response.status).to eq 200
      expect(JSON.parse(last_response.body)["state"]).to eq "failed"
      expect(semaphore_count(ve, "refresh_state")).to eq 1
    end

    it "creates a Private Service Connect endpoint for a GCP database" do
      gcp_pg = create_gcp_postgres_resource(project:)
      create_gcp_postgres_server(gcp_pg)
      gcp_base = "/project/#{project.ubid}/location/#{gcp_pg.display_location}/postgres/#{gcp_pg.name}/vpc-endpoint"

      post gcp_base, {service_name: "projects/chc-cell/regions/us-east1/serviceAttachments/chc-cell1", private_dns_zone: "us-east1.p.gcp.clickhouse-dev.com", dns_records: ["a.us-east1.p.gcp.clickhouse-dev.com"]}.to_json

      expect(last_response.status).to eq 200
      body = JSON.parse(last_response.body)
      expect(body["aws"]).to be_nil
      expect(body["gcp"]).to include("region" => "us-east1", "psc_connection_id" => nil, "subnet_cidr" => nil)

      post gcp_base, {service_name:}.to_json
      expect(last_response).to have_api_error(400, "Validation failed for following fields: service_name")
    end

    it "deletes an endpoint and answers 204 for an unknown one" do
      ve = assemble
      delete "#{base}/#{ve.ubid}"
      expect(last_response.status).to eq 204
      expect(semaphore_count(ve, "destroy")).to eq 1

      delete "#{base}/#{PostgresVpcEndpoint.generate_ubid}"
      expect(last_response.status).to eq 204
    end
  end
end
