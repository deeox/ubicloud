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

  def body
    expect(last_response.status).to eq(200)
    JSON.parse(last_response.body)
  end

  before { opsapi_login }

  describe "GET /postgres/:ubid" do
    it "returns the resource with its servers and their AWS instances" do
      AwsInstance.create_with_id(vm, instance_id: "i-0123456789abcdef0")
      VmStorageVolume.create(vm_id: vm.id, size_gib: 20, boot: true, disk_index: 0)
      VmStorageVolume.create(vm_id: vm.id, size_gib: 64, boot: false, disk_index: 1)
      timeline.update(latest_backup_started_at: Time.utc(2026, 11, 25, 3))
      server.incr_restart
      resource.update(tags: [{"key" => "chc_org_id", "value" => "org-1"}])

      get "/postgres/#{resource.ubid}"

      expect(body).to eq(
        "ubid" => resource.ubid,
        "name" => resource.name,
        "provider" => "aws",
        "location" => "us-east-1",
        "ha_type" => "none",
        "target_version" => resource.target_version,
        "target_vm_size" => "standard-2",
        "target_storage_size_gib" => 64,
        "strand_label" => resource.strand.label,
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
      expect(body["ubid"]).to eq(resource.ubid)
      expect(body["requested"]).to eq("kind" => "postgres_server", "ubid" => server.ubid)
    end

    it "resolves a walshadow ubid to its resource and includes the walshadow VM" do
      AwsInstance.create_with_id(vm, instance_id: "i-0fedcba9876543210")
      wal_shadow = PostgresWalShadow.create(project_id: project.id, postgres_resource_id: resource.id, base_ch_config: "{}", vm_id: vm.id, image_family: "ubuntu-2604")
      Strand.create_with_id(wal_shadow, prog: "Postgres::PostgresWalShadowNexus", label: "wait")

      get "/postgres/#{wal_shadow.ubid}"

      expect(body["ubid"]).to eq(resource.ubid)
      expect(body["requested"]).to eq("kind" => "postgres_wal_shadow", "ubid" => wal_shadow.ubid)
      expect(body["servers"]).to eq([])
      expect(body["wal_shadow"]).to include(
        "ubid" => wal_shadow.ubid, "strand_label" => "wait", "image_family" => "ubuntu-2604",
        "vm" => include("ubid" => vm.ubid, "instance_id" => "i-0fedcba9876543210"),
      )
    end

    it "reports standbys, and servers of a resource whose representative is not a primary" do
      server
      standby = create_server(vm: create_vm(project_id: project.id, location_id: location.id, name: "pg-standby"), is_representative: false, timeline_access: "fetch")

      get "/postgres/#{resource.ubid}"
      expect(body["servers"].to_h { [it["ubid"], it["role"]] }).to eq(server.ubid => "primary", standby.ubid => "standby")

      server.update(timeline_access: "fetch")
      get "/postgres/#{resource.ubid}"
      expect(body["servers"].map { it["role"] }).to eq(["pitr", "pitr"])
    end

    it "returns nulls instead of failing for VMs and instances that do not exist yet" do
      server.strand.update(stack: [{}])
      PostgresWalShadow.create(project_id: project.id, postgres_resource_id: resource.id, base_ch_config: "{}").then {
        Strand.create_with_id(it, prog: "Postgres::PostgresWalShadowNexus", label: "start")
      }

      get "/postgres/#{resource.ubid}"

      expect(body["servers"][0]).to include("strand_label" => "wait", "strand_changed_at" => nil)
      expect(body["servers"][0]["timeline"]).to eq("ubid" => timeline.ubid, "latest_backup_started_at" => nil)
      expect(body["servers"][0]["vm"]).to include("instance_id" => nil, "storage_size_gib" => 0)
      expect(body["wal_shadow"]).to include("strand_label" => "start", "vm" => nil)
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
        expect(body["provider"]).to eq("gcp")
        expect(body["servers"][0]["vm"]).to include("instance_name" => "pg-vm", "project" => "cell-project", "zone" => "us-central1-b")
        expect(body["servers"][0]["vm"]).not_to include("instance_id")
      end

      it "returns a null zone before the instance is placed" do
        get "/postgres/#{server.ubid}"
        expect(body["servers"][0]["vm"]).to include("instance_name" => "pg-vm", "project" => "cell-project", "zone" => nil)
      end
    end

    it "returns no cloud fields on other providers" do
      location.update(provider: "ubicloud")
      get "/postgres/#{server.ubid}"
      expect(body["servers"][0]["vm"].keys).to eq(%w[ubid name size arch family vcpus memory_gib storage_size_gib])
    end

    it "reports whether a server needs recycling, and null when it has no VM" do
      VmStorageVolume.create(vm_id: vm.id, size_gib: 64, boot: false, disk_index: 1)
      server.update(version: resource.target_version)

      get "/postgres/#{resource.ubid}"
      expect(body["servers"][0]).to include("needs_recycling" => false, "vm" => include("size" => "standard-2"))

      server.incr_recycle
      get "/postgres/#{resource.ubid}"
      expect(body["servers"][0]).to include("needs_recycling" => true)

      server.update(vm_id: nil)
      get "/postgres/#{resource.ubid}"
      expect(body["servers"][0]).to include("needs_recycling" => nil, "vm" => nil)
    end

    it "returns 404 for ids that do not resolve to a resource" do
      [PostgresResource.generate_ubid, PostgresServer.generate_ubid, PostgresWalShadow.generate_ubid, Vm.generate_ubid, "not-a-ubid"].each do |id|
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

      expect(body).to eq("items" => [
        {"ubid" => a.ubid, "name" => "pg-a", "location" => "us-east-1", "tags" => a.tags},
        {"ubid" => b.ubid, "name" => "pg-b", "location" => "us-east-1", "tags" => b.tags},
      ])
    end

    it "treats LIKE wildcards in the prefix literally" do
      tagged("pg-a", "org-1")
      percent = tagged("pg-b", "100%_done")

      get "/postgres", tag_key: "chc_org_id", tag_value_prefix: "%"
      expect(body["items"]).to eq([])

      get "/postgres", tag_key: "chc_org_id", tag_value_prefix: "100%_"
      expect(body["items"].map { it["ubid"] }).to eq([percent.ubid])
    end

    it "honors the limit and rejects one above the maximum" do
      3.times { tagged("pg-#{it}", "org-1") }

      get "/postgres", tag_key: "chc_org_id", tag_value_prefix: "org", limit: 2
      expect(body["items"].map { it["name"] }).to eq(["pg-0", "pg-1"])

      get "/postgres", tag_key: "chc_org_id", tag_value_prefix: "org", limit: 500
      expect(body["items"].length).to eq(3)

      {"501" => /more than maximum/, "0" => /less than minimum/, "many" => /integer/}.each do |limit, message|
        get("/postgres", tag_key: "chc_org_id", tag_value_prefix: "org", limit:)
        expect(last_response.status).to eq(400)
        expect(opsapi_error).to include("code" => 400, "type" => "InvalidRequest", "message" => message)
      end
    end

    it "requires a non-empty tag key and value prefix" do
      [{tag_key: "chc_org_id"}, {tag_value_prefix: "org"}, {tag_key: "", tag_value_prefix: "org"}, {tag_key: "chc_org_id", tag_value_prefix: ""}].each do |params|
        get "/postgres", params
        expect(last_response.status).to eq(400)
        expect(opsapi_error).to include("code" => 400, "type" => "InvalidRequest")
      end
    end
  end
end
