# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Opsapi::App, "openapi" do
  let(:project) { Project.create(name: "opsapi-openapi") }
  let(:location) { Location.create(name: "us-east-1", display_name: "us-east-1", ui_name: "us-east-1", provider: "aws", visible: true) }
  let(:resource) { create_postgres_resource(project:, location_id: location.id) }

  before do
    opsapi_providers(opsapi_provider(group_mapping: {"support" => ["dataplanectl-support"], "admin" => ["opsapi-admin"]}))
    opsapi_login(groups: ["dataplanectl-support", "opsapi-admin"])
  end

  verbs = %w[get put post delete patch].freeze
  described_class::OPENAPI.paths.path.each do |path, item|
    verbs.each do |verb|
      next unless item.public_send(verb)

      it "has a route for #{verb.upcase} #{path}" do
        expect(Clog).to receive(:emit).with("opsapi request authorized", anything).and_call_original
        public_send(verb, path.gsub(/\{\w+\}/, PostgresResource.generate_ubid.to_s))
      end
    end
  end

  describe "GET /openapi" do
    it "returns the OpenAPI document as YAML, to every group" do
      opsapi_providers(opsapi_provider(group_mapping: {"support" => ["dataplanectl-support"], "admin" => ["opsapi-admin"], "readonly" => ["engineering"]}))

      %w[dataplanectl-support opsapi-admin engineering].each do |group|
        opsapi_login(groups: [group])
        get "/openapi"
        expect(last_response.status).to eq(200)
        expect(last_response.headers["content-type"]).to eq("application/yaml")
        expect(last_response.body).to eq(File.read("opsapi/openapi.yml"))
      end
    end

    it "rejects a caller without a token" do
      header "Authorization", nil
      get "/openapi"
      expect(last_response.status).to eq(401)
    end
  end

  it "does not run a route that is not in openapi.yml" do
    expect { get "/test/not-in-openapi" }.to raise_error(RuntimeError, "GET /test/not-in-openapi is not in opsapi/openapi.yml")
  end

  describe "a response that does not match openapi.yml" do
    before { resource.update(tags: [{"key" => "k", "value" => "v", "undocumented" => "x"}]) }

    it "fails in the test environment" do
      expect { get "/postgres/#{resource.ubid}" }.to raise_error(Committee::InvalidResponse, /undocumented/)
    end

    it "is logged and still sent elsewhere" do
      expect(Config).to receive(:opsapi_strict_responses).and_return(false)
      expect(Clog).to receive(:emit).with("opsapi request authorized", anything).and_call_original
      expect(Clog).to receive(:emit).with("opsapi response does not match openapi", hash_including(method: "GET", path: "/postgres/#{resource.ubid}", exception: hash_including(message: /undocumented/))).and_call_original

      get "/postgres/#{resource.ubid}"

      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)["tags"]).to eq(resource.tags)
    end
  end
end
