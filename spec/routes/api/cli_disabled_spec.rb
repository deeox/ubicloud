# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Clover, "api cli disabled" do
  before do
    allow(Config).to receive(:enable_cli).and_return(false)
  end

  it "returns 404 for POST /cli without a personal access token" do
    post("/cli", {"argv" => %w[version]}.to_json)
    expect(last_response.status).to eq(404)
  end

  it "returns 404 for POST /cli with a personal access token" do
    login_api
    project_with_default_policy(create_account)
    post("/cli", {"argv" => %w[version]}.to_json)
    expect(last_response.status).to eq(404)
  end
end
