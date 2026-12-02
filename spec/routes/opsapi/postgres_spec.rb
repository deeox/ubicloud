# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Opsapi::App, "postgres" do
  let(:project) { Project.create(name: "opsapi-pg") }
  let(:location) { Location.create(name: "us-east-1", display_name: "us-east-1", ui_name: "us-east-1", provider: "aws", visible: true) }
  let(:timeline) { create_postgres_timeline(location_id: location.id) }
  let(:resource) { create_postgres_resource(project:, location_id: location.id) }
  let(:vm) { create_vm(project_id: project.id, location_id: location.id, name: "pg-vm") }
  let(:server) { create_server(vm:) }

  def create_server(vm:, **)
    server = PostgresServer.create(
      timeline:, resource:, vm_id: vm.id, is_representative: true,
      synchronization_status: "ready", timeline_access: "push", version: "17", **,
    )
    Strand.create_with_id(server, prog: "Postgres::PostgresServerNexus", label: "wait", stack: [{"last_label_changed_at" => "2026-11-25 15:30:00.123456 +0530"}])
    server
  end

  before { opsapi_login }

  describe "GET /postgres/:ubid" do
    it "returns the resource with its servers and their AWS instances" do
      AwsInstance.create_with_id(vm, instance_id: "i-0123456789abcdef0")
      VmStorageVolume.create(vm_id: vm.id, size_gib: 20, boot: true, disk_index: 0)
      VmStorageVolume.create(vm_id: vm.id, size_gib: 64, boot: false, disk_index: 1)
      timeline.update(latest_backup_started_at: Time.utc(2026, 11, 25, 3))
      server.incr_restart
      resource.incr_refresh_dns_record
      resource.update(tags: [{"key" => "chc_org_id", "value" => "org-1"}])

      get "/postgres/#{resource.ubid}"

      expect(opsapi_body).to eq(
        "ubid" => resource.ubid,
        "name" => resource.name,
        "provider" => "aws",
        "location" => "us-east-1",
        "ha_type" => "none",
        "target_version" => resource.target_version,
        "target_vm_size" => "standard-2",
        "target_storage_size_gib" => 64,
        "strand_label" => resource.strand.label,
        "semaphores" => ["refresh_dns_record"],
        "tags" => [{"key" => "chc_org_id", "value" => "org-1"}],
        "created_at" => resource.created_at.getutc.iso8601,
        "requested" => {"kind" => "postgres_resource", "ubid" => resource.ubid},
        "wal_shadow" => nil,
        "servers" => [{
          "ubid" => server.ubid,
          "role" => "primary",
          "is_representative" => true,
          "strand_label" => "wait",
          "strand_changed_at" => "2026-11-25T10:00:00Z",
          "semaphores" => ["restart"],
          "timeline_access" => "push",
          "sync_status" => "ready",
          "version" => "17",
          "image_family" => "ubuntu-2204",
          "needs_recycling" => true,
          "created_at" => server.created_at.getutc.iso8601,
          "timeline" => {"ubid" => timeline.ubid, "latest_backup_started_at" => "2026-11-25T03:00:00Z"},
          "vm" => {
            "ubid" => vm.ubid, "name" => "pg-vm", "size" => "standard-2", "arch" => "x64", "family" => "standard", "vcpus" => 2,
            "memory_gib" => 8, "storage_size_gib" => 64, "instance_id" => "i-0123456789abcdef0",
          },
        }],
      )
    end

    it "resolves a server ubid to its resource" do
      get "/postgres/#{server.ubid}"
      expect(opsapi_body["ubid"]).to eq(resource.ubid)
      expect(opsapi_body["requested"]).to eq("kind" => "postgres_server", "ubid" => server.ubid)
    end

    it "resolves a walshadow ubid to its resource and includes the walshadow VM" do
      AwsInstance.create_with_id(vm, instance_id: "i-0fedcba9876543210")
      wal_shadow = PostgresWalShadow.create(project_id: project.id, postgres_resource_id: resource.id, base_ch_config: "{}", vm_id: vm.id, image_family: "ubuntu-2604")
      Strand.create_with_id(wal_shadow, prog: "Postgres::PostgresWalShadowNexus", label: "wait")

      get "/postgres/#{wal_shadow.ubid}"

      expect(opsapi_body["ubid"]).to eq(resource.ubid)
      expect(opsapi_body["requested"]).to eq("kind" => "postgres_wal_shadow", "ubid" => wal_shadow.ubid)
      expect(opsapi_body["servers"]).to eq([])
      expect(opsapi_body["wal_shadow"]).to include(
        "ubid" => wal_shadow.ubid, "strand_label" => "wait", "image_family" => "ubuntu-2604",
        "vm" => include("ubid" => vm.ubid, "instance_id" => "i-0fedcba9876543210"),
      )
    end

    it "accepts the UUID of a resource, server or walshadow and reports its UBID" do
      wal_shadow = PostgresWalShadow.create(project_id: project.id, postgres_resource_id: resource.id, base_ch_config: "{}")
      Strand.create_with_id(wal_shadow, prog: "Postgres::PostgresWalShadowNexus", label: "start")

      {resource => "postgres_resource", server => "postgres_server", wal_shadow => "postgres_wal_shadow"}.each do |object, kind|
        [object.id, object.id.upcase].each do |uuid|
          get "/postgres/#{uuid}"
          expect(opsapi_body["ubid"]).to eq(resource.ubid)
          expect(opsapi_body["requested"]).to eq("kind" => kind, "ubid" => object.ubid)
        end
      end
    end

    it "reports standbys, and servers of a resource whose representative is not a primary" do
      server
      standby = create_server(vm: create_vm(project_id: project.id, location_id: location.id, name: "pg-standby"), is_representative: false, timeline_access: "fetch")

      get "/postgres/#{resource.ubid}"
      expect(opsapi_body["servers"].to_h { [it["ubid"], it["role"]] }).to eq(server.ubid => "primary", standby.ubid => "standby")

      server.update(timeline_access: "fetch")
      get "/postgres/#{resource.ubid}"
      expect(opsapi_body["servers"].map { it["role"] }).to eq(["pitr", "pitr"])
    end

    it "returns nulls instead of failing for VMs and instances that do not exist yet" do
      server.strand.update(stack: [{}])
      PostgresWalShadow.create(project_id: project.id, postgres_resource_id: resource.id, base_ch_config: "{}").then {
        Strand.create_with_id(it, prog: "Postgres::PostgresWalShadowNexus", label: "start")
      }

      get "/postgres/#{resource.ubid}"

      expect(opsapi_body["servers"][0]).to include("strand_label" => "wait", "strand_changed_at" => nil)
      expect(opsapi_body["servers"][0]["timeline"]).to eq("ubid" => timeline.ubid, "latest_backup_started_at" => nil)
      expect(opsapi_body["servers"][0]["vm"]).to include("instance_id" => nil, "storage_size_gib" => 0)
      expect(opsapi_body["wal_shadow"]).to include("strand_label" => "start", "vm" => nil)
    end

    describe "on GCP" do
      let(:location) {
        loc = Location.create(name: "gcp-us-central1", display_name: "us-central1", ui_name: "us-central1", provider: "gcp", visible: true)
        LocationCredentialGcp.create_with_id(loc, project_id: "cell-project", service_account_email: "sa@cell-project.iam.gserviceaccount.com", credentials_json: "{}")
        loc
      }

      it "returns the instance name, project and zone" do
        VmGcpResource.create_with_id(vm, location_az_id: LocationAz.create(location_id: location.id, az: "b").id)
        get "/postgres/#{server.ubid}"
        expect(opsapi_body["provider"]).to eq("gcp")
        expect(opsapi_body["servers"][0]["vm"]).to include("instance_name" => "pg-vm", "project" => "cell-project", "zone" => "us-central1-b")
        expect(opsapi_body["servers"][0]["vm"]).not_to include("instance_id")
      end

      it "returns a null zone before the instance is placed" do
        get "/postgres/#{server.ubid}"
        expect(opsapi_body["servers"][0]["vm"]).to include("instance_name" => "pg-vm", "project" => "cell-project", "zone" => nil)
      end
    end

    it "returns no cloud fields on other providers" do
      location.update(provider: "ubicloud")
      get "/postgres/#{server.ubid}"
      expect(opsapi_body["servers"][0]["vm"].keys).to eq(%w[ubid name size arch family vcpus memory_gib storage_size_gib])
    end

    it "reports whether a server needs recycling, and null when it has no VM" do
      VmStorageVolume.create(vm_id: vm.id, size_gib: 64, boot: false, disk_index: 1)
      server.update(version: resource.target_version)

      get "/postgres/#{resource.ubid}"
      expect(opsapi_body["servers"][0]).to include("needs_recycling" => false, "vm" => include("size" => "standard-2"))

      server.incr_recycle
      get "/postgres/#{resource.ubid}"
      expect(opsapi_body["servers"][0]).to include("needs_recycling" => true)

      server.update(vm_id: nil)
      get "/postgres/#{resource.ubid}"
      expect(opsapi_body["servers"][0]).to include("needs_recycling" => nil, "vm" => nil)
    end

    it "returns 404 for ids that do not resolve to a resource" do
      [
        PostgresResource.generate_ubid, PostgresServer.generate_ubid, PostgresWalShadow.generate_ubid, Vm.generate_ubid,
        PostgresResource.generate_uuid, Vm.generate_uuid, "not-a-ubid", "#{resource.id}0", resource.id.delete("-"),
      ].each do |id|
        get "/postgres/#{id}"
        expect(last_response.status).to eq(404)
        expect(opsapi_error["type"]).to eq("ResourceNotFound")
      end
    end
  end

  describe "GET /postgres" do
    def tagged(name, value)
      create_postgres_resource(project:, location_id: location.id).update(name:, tags: [{"key" => "chc_org_id", "value" => value}, {"key" => "other", "value" => "org-1"}])
    end

    it "returns resources whose tag value starts with the prefix" do
      a = tagged("pg-a", "org-1")
      b = tagged("pg-b", "org-12")
      tagged("pg-c", "org-2")
      tagged("pg-d", "an-org-1")

      get "/postgres", tag_key: "chc_org_id", tag_value_prefix: "org-1"

      expect(opsapi_body).to eq("total" => 2, "items" => [
        {"ubid" => a.ubid, "name" => "pg-a", "location" => "us-east-1", "tags" => a.tags},
        {"ubid" => b.ubid, "name" => "pg-b", "location" => "us-east-1", "tags" => b.tags},
      ])
    end

    it "matches any value of the tag key without a prefix, and every resource without a filter" do
      a = tagged("pg-a", "org-1")
      b = tagged("pg-b", "org-2")
      c = create_postgres_resource(project:, location_id: location.id).update(name: "pg-c")

      get "/postgres", tag_key: "chc_org_id"
      expect(opsapi_body["items"].map { it["ubid"] }).to eq([a.ubid, b.ubid])

      get "/postgres"
      expect(opsapi_body["items"].map { it["ubid"] }).to eq([a.ubid, b.ubid, c.ubid])
    end

    it "filters by resource ids given as UBIDs or UUIDs" do
      a = tagged("pg-a", "org-1")
      b = tagged("pg-b", "org-1")
      tagged("pg-c", "org-1")

      get "/postgres", ubid: "#{b.ubid},#{a.id},#{PostgresResource.generate_ubid},#{server.ubid}"
      expect(opsapi_body["items"].map { it["ubid"] }).to eq([a.ubid, b.ubid])

      get "/postgres", ubid: a.ubid, tag_key: "chc_org_id", tag_value_prefix: "org-2"
      expect(opsapi_body).to eq("total" => 0, "items" => [])
    end

    it "filters by location and reports the total beyond the limit" do
      other = Location.create(name: "eu-west-1", display_name: "eu-west-1", ui_name: "eu-west-1", provider: "aws", visible: true)
      3.times { tagged("pg-#{it}", "org-1") }
      elsewhere = create_postgres_resource(project:, location_id: other.id)

      get "/postgres", location: "us-east-1", limit: 2
      expect(opsapi_body["total"]).to eq(3)
      expect(opsapi_body["items"].map { it["name"] }).to eq(["pg-0", "pg-1"])

      get "/postgres", location: "eu-west-1"
      expect(opsapi_body).to eq("total" => 1, "items" => [{"ubid" => elsewhere.ubid, "name" => elsewhere.name, "location" => "eu-west-1", "tags" => []}])

      get "/postgres", location: "nowhere"
      expect(opsapi_body).to eq("total" => 0, "items" => [])
    end

    it "treats LIKE wildcards in the prefix literally" do
      tagged("pg-a", "org-1")
      percent = tagged("pg-b", "100%_done")

      get "/postgres", tag_key: "chc_org_id", tag_value_prefix: "%"
      expect(opsapi_body["items"]).to eq([])

      get "/postgres", tag_key: "chc_org_id", tag_value_prefix: "100%_"
      expect(opsapi_body["items"].map { it["ubid"] }).to eq([percent.ubid])
    end

    it "honors the limit and rejects one above the maximum" do
      3.times { tagged("pg-#{it}", "org-1") }

      get "/postgres", tag_key: "chc_org_id", tag_value_prefix: "org", limit: 2
      expect(opsapi_body["items"].map { it["name"] }).to eq(["pg-0", "pg-1"])

      get "/postgres", tag_key: "chc_org_id", tag_value_prefix: "org", limit: 500
      expect(opsapi_body["items"].length).to eq(3)

      {"501" => /more than maximum/, "0" => /less than minimum/, "many" => /integer/}.each do |limit, message|
        get("/postgres", tag_key: "chc_org_id", tag_value_prefix: "org", limit:)
        expect(last_response.status).to eq(400)
        expect(opsapi_error).to include("code" => 400, "type" => "InvalidRequest", "message" => message)
      end
    end

    it "filters by cloud region across the locations in it" do
      private_location = Location.create(name: "us-east-1", display_name: "customer-aws", ui_name: "customer-aws", provider: "aws", visible: true, project_id: project.id)
      gcp = Location.create(name: "gcp-us-central1", display_name: "us-central1", ui_name: "us-central1", provider: "gcp", visible: true)
      a = create_postgres_resource(project:, location_id: location.id).update(name: "pg-a")
      b = create_postgres_resource(project:, location_id: private_location.id).update(name: "pg-b")
      c = create_postgres_resource(project:, location_id: gcp.id).update(name: "pg-c")

      get "/postgres", region: "us-east-1"
      expect(opsapi_body["items"].map { [it["ubid"], it["location"]] }).to eq([[a.ubid, "us-east-1"], [b.ubid, "customer-aws"]])

      get "/postgres", region: "us-central1"
      expect(opsapi_body["items"].map { it["ubid"] }).to eq([c.ubid])

      get "/postgres", region: "us-east-1", location: "customer-aws"
      expect(opsapi_body["items"].map { it["ubid"] }).to eq([b.ubid])

      get "/postgres", region: "eu-west-9"
      expect(opsapi_body).to eq("total" => 0, "items" => [])
    end

    it "rejects empty filters, a value prefix without a tag key, and malformed or too many ids" do
      ids = Array.new(101) { PostgresResource.generate_ubid }.join(",")
      [
        {tag_value_prefix: "org"}, {tag_key: "", tag_value_prefix: "org"}, {tag_key: "chc_org_id", tag_value_prefix: ""},
        {location: ""}, {region: ""}, {ubid: ""}, {ubid: "not-a-ubid"}, {ubid: "#{resource.ubid},"}, {ubid: ids},
      ].each do |params|
        get "/postgres", params
        expect(last_response.status).to eq(400)
        expect(opsapi_error).to include("code" => 400, "type" => "InvalidRequest")
      end

      get "/postgres", tag_value_prefix: "org"
      expect(opsapi_error["message"]).to eq("tag_value_prefix requires tag_key")
    end
  end
end
