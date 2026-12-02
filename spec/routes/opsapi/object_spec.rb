# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Opsapi::App, "object" do
  let(:project) { Project.create(name: "opsapi-object", feature_flags: {"secret_flag" => true}) }
  let(:location) { Location.create(name: "us-east-1", display_name: "us-east-1", ui_name: "us-east-1", provider: "aws", visible: true) }

  before { opsapi_login }

  describe "GET /object/:ubid" do
    it "returns the exposed columns of a row, for a UBID or a UUID" do
      [project.ubid, project.id, project.id.upcase].each do |id|
        get "/object/#{id}"
        expect(opsapi_body.except("object")).to eq("ubid" => project.ubid, "uuid" => project.id, "prefix" => "pj", "model" => "Project", "status" => "found", "provider" => {})
        expect(opsapi_body["object"]).to include(
          "id" => project.id, "name" => "opsapi-object", "billing_info_id" => nil,
          "created_at" => project.created_at.getutc.iso8601, "feature_flags" => {"secret_flag" => true},
        )
        expect(opsapi_body["object"].keys).to match_array(Project.columns.map(&:to_s))
      end
    end

    it "returns a private subnet with its networks" do
      subnet = PrivateSubnet.create(name: "ps", location_id: location.id, project_id: project.id, net6: "fd10:9b0b:6b4b:8fbb::/64", net4: "10.0.0.0/26")
      get "/object/#{subnet.ubid}"
      expect(opsapi_body["object"]).to include("net4" => "10.0.0.0/26", "net6" => "fd10:9b0b:6b4b:8fbb::/64", "firewall_priority" => subnet.firewall_priority, "location_id" => location.id)
    end

    it "serializes network, integer and jsonb columns and leaves out redacted ones" do
      vm = create_vm(project_id: project.id, location_id: location.id, name: "object-vm", ephemeral_net6: "fd10:9b0b:6b4b:8fbb::/79")
      get "/object/#{vm.ubid}"
      expect(opsapi_body["model"]).to eq("Vm")
      expect(opsapi_body["object"]).to include("name" => "object-vm", "vcpus" => vm.vcpus, "display_state" => "running", "ephemeral_net6" => "fd10:9b0b:6b4b:8fbb::/79")
      expect(opsapi_body["object"].keys).to match_array((Vm.columns - [:public_key]).map(&:to_s))

      page = Page.create(summary: "down", tag: "object-page", details: {"related_resources" => [vm.ubid]})
      get "/object/#{page.ubid}"
      expect(opsapi_body["object"]).to include("summary" => "down", "tag" => "object-page", "severity" => "error", "details" => {"related_resources" => [vm.ubid]})
    end

    it "returns a Postgres timeline without its secret key" do
      timeline = create_postgres_timeline(location_id: location.id)
      timeline.update(access_key: "timeline-access", secret_key: "timeline-secret")

      get "/object/#{timeline.ubid}"

      expect(opsapi_body["object"]).to include("access_key" => "timeline-access", "location_id" => location.id)
      expect(opsapi_body["object"].keys).to match_array((PostgresTimeline.columns - [:secret_key]).map(&:to_s))
      expect(last_response.body).not_to include("timeline-secret")
    end

    it "returns the cloud-specific rows that share the id, keyed by class" do
      vm = create_vm(project_id: project.id, location_id: location.id, name: "object-vm")
      get "/object/#{vm.ubid}"
      expect(opsapi_body["provider"]).to eq({})

      AwsInstance.create_with_id(vm, instance_id: "i-0123456789abcdef0")
      get "/object/#{vm.ubid}"
      expect(opsapi_body["provider"].keys).to eq(["AwsInstance"])
      expect(opsapi_body["provider"]["AwsInstance"]).to include("id" => vm.id, "instance_id" => "i-0123456789abcdef0", "az_id" => nil)
    end

    it "serializes range, numeric and array columns" do
      firewall = Firewall.create(name: "object-fw", location_id: location.id, project_id: project.id)
      rule = FirewallRule.create(firewall_id: firewall.id, cidr: "1.2.3.0/24", port_range: Sequel.pg_range(22...23))
      get "/object/#{rule.ubid}"
      expect(opsapi_body["object"]).to include("cidr" => "1.2.3.0/24", "port_range" => {"begin" => 22, "end" => 23, "exclude_begin" => false, "exclude_end" => true})

      billing_rate_id = BillingRate.from_resource_properties("PostgresVCpu", "standard-standard", "hetzner-fsn1", false)["id"]
      record = BillingRecord.create(project_id: project.id, resource_id: project.id, resource_name: "pg", billing_rate_id:, amount: 2.5, resource_tags: Sequel.pg_jsonb({"slot" => "primary-vcpu"}))
      get "/object/#{record.ubid}"
      expect(opsapi_body["object"]).to include(
        "amount" => "2.5", "resource_tags" => {"slot" => "primary-vcpu"},
        "span" => {"begin" => record.span.begin.getutc.iso8601, "end" => nil, "exclude_begin" => false, "exclude_end" => true},
      )

      resource = create_postgres_resource(project:, location_id: location.id)
      endpoint = PostgresVpcEndpoint.create(postgres_resource_id: resource.id, service_name: "svc")
      PostgresVpcEndpointAwsResource.create_with_id(endpoint, service_region: "us-east-1", subnet_ids: Sequel.pg_array(["subnet-a", "subnet-b"], :text))
      get "/object/#{endpoint.ubid}"
      expect(opsapi_body["object"]).to include("service_name" => "svc", "postgres_resource_id" => resource.id)
      expect(opsapi_body["provider"]["PostgresVpcEndpointAwsResource"]).to include("service_region" => "us-east-1", "subnet_ids" => ["subnet-a", "subnet-b"])
    end

    it "decodes an id whose row does not exist, and says so" do
      ubid = Project.generate_ubid.to_s
      get "/object/#{ubid}"
      expect(opsapi_body).to eq("ubid" => ubid, "uuid" => UBID.to_uuid(ubid), "prefix" => "pj", "model" => "Project", "status" => "not_found", "object" => nil, "provider" => nil)
    end

    it "decodes the id of a class it does not expose, and of a type no class has, without the row" do
      resource = create_postgres_resource(project:, location_id: location.id)
      get "/object/#{resource.id}"
      expect(opsapi_body).to eq("ubid" => resource.ubid, "uuid" => resource.id, "prefix" => "pg", "model" => "PostgresResource", "status" => "not_exposed", "object" => nil, "provider" => nil)

      uuid = "00000000-0000-0000-0000-000000000000"
      get "/object/#{uuid}"
      expect(opsapi_body).to eq("ubid" => UBID.to_ubid(uuid), "uuid" => uuid, "prefix" => "00", "model" => nil, "status" => "not_exposed", "object" => nil, "provider" => nil)
    end

    it "returns 404 for an id that is not a UBID or a UUID" do
      # Characters 2 to 12 of a UBID carry a parity bit, and 0 and 1 differ
      # in one bit, so one of the two is not a UBID.
      bad_parity = %w[0 1].map { |c| project.ubid.dup.tap { it[12] = c } }.find { UBID.to_uuid(it).nil? }

      [bad_parity, "not-an-id", project.id.delete("-")].each do |id|
        get "/object/#{id}"
        expect(last_response.status).to eq(404)
        expect(opsapi_error["type"]).to eq("ResourceNotFound")
      end
    end

    it "admits admin and support, and not readonly or a caller without a token" do
      opsapi_providers(opsapi_provider(group_mapping: {"support" => ["dataplanectl-support"], "admin" => ["opsapi-admin"], "readonly" => ["engineering"]}))

      {"dataplanectl-support" => 200, "opsapi-admin" => 200, "engineering" => 403}.each do |group, status|
        opsapi_login(groups: [group])
        get "/object/#{project.ubid}"
        expect(last_response.status).to eq(status)
      end

      header "Authorization", nil
      get "/object/#{project.ubid}"
      expect(last_response.status).to eq(401)
    end
  end

  it "lists classes that are found by their own id, each with cloud-specific classes keyed by that id" do
    described_class::OBJECT_CLASSES.each do |name, companions|
      model = Object.const_get(name)
      expect(UBID.class_for_ubid(model.generate_ubid.to_s).name).to eq(name)

      parents = companions.map do |companion|
        Object.const_get(companion).association_reflections.each_value.find { it[:type] == :many_to_one && it[:key] == :id }&.associated_class&.name
      end
      expect(parents).to all(eq(name))
    end
  end
end
