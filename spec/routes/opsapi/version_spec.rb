# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Opsapi::App, "version" do
  describe "GET /version" do
    it "returns the deployed commit, to every group" do
      opsapi_providers(opsapi_provider(group_mapping: {"support" => ["dataplanectl-support"], "admin" => ["opsapi-admin"], "readonly" => ["engineering"]}))
      expect(Config).to receive(:git_commit_hash).exactly(3).times.and_return("v1.2.3-pgAwsAmi+456")

      %w[dataplanectl-support opsapi-admin engineering].each do |group|
        opsapi_login(groups: [group])
        get "/version"
        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)).to eq("commit" => "v1.2.3-pgAwsAmi+456")
      end
    end

    it "returns a null commit where the deployment does not set one" do
      opsapi_login
      expect(Config).to receive(:git_commit_hash).and_return(nil)
      get "/version"
      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)["commit"]).to be_nil
    end

    it "rejects a caller without a token" do
      get "/version"
      expect(last_response.status).to eq(401)
    end
  end
end
