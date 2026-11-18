# frozen_string_literal: true

require_relative "../../spec_helper"

RSpec.describe Clover, "storage plan" do
  let(:user) { create_account }
  let(:project) { project_with_default_policy(user) }

  def plan(kind, **params)
    post "/project/#{project.ubid}/location/aws-us-west-2/storage-plan/#{kind}", {size: "m8gd.16xlarge", storage_type: "gp3", network_volume_size_gib: 8000, **params}.to_json
    JSON.parse(last_response.body)
  end

  def volumes(configuration) = configuration.fetch("volumes").select { it["kind"] == "network_volume" }.map { it.slice("size_gib", "iops", "throughput_mibps") }

  def data_device(configuration) = PostgresStorageConfiguration.data_device_spec(configuration)

  before do
    login_api
    project.set_ff_postgres_network_backed_storage(true)
    project.set_ff_postgres_jolt_cache(true)
    create_private_location(project:)
  end

  describe "postgres-jolt" do
    it "plans the default layout for the instance, with no generation" do
      configuration = plan("postgres-jolt")

      expect(last_response.status).to eq(200)
      expect(configuration.keys).not_to include("id", "created_at")
      # A plan lays out the 32 stripes m8gd.16xlarge's baseline takes, past
      # the 16 the image assembles.
      expect(volumes(configuration)).to eq(Array.new(32) { {"size_gib" => 250, "iops" => 4532, "throughput_mibps" => 136} })
      # m8gd.16xlarge's 2,850 GB of cache holds under 0.9 of 8,000 GiB.
      expect(data_device(configuration).slice("kind", "profile", "chunk_n")).to eq({"kind" => "jolt", "profile" => "unordered_writeback", "chunk_n" => 2})
      expect(PostgresStorageConfiguration.count).to eq(0)
    end

    it "takes the stripes, chunk size, mode and provisioning a request names" do
      configuration = plan("postgres-jolt", stripes: 2, chunk_n: 16, mode: "ordered", network_volume_iops: 20_000)

      expect(last_response.status).to eq(200)
      expect(volumes(configuration).map { it.slice("size_gib", "iops") }).to eq(Array.new(2) { {"size_gib" => 4000, "iops" => 10_000} })
      expect(data_device(configuration).slice("profile", "chunk_n")).to eq({"profile" => "ordered_writeback", "chunk_n" => 16})
    end

    it "refuses a mode, stripe count or chunk size jolt does not take" do
      plan("postgres-jolt", mode: "sideways")
      expect(last_response).to have_api_error(400, "Validation failed for following fields: mode")

      plan("postgres-jolt", stripes: 3)
      expect(last_response).to have_api_error(400, "Validation failed for following fields: stripes", {"stripes" => "jolt stripes across 1, 2, 4, 8, 16, 32 or 64 volumes, not 3"})

      plan("postgres-jolt", stripes: 0)
      expect(last_response).to have_api_error(400, "Validation failed for following fields: stripes", {"stripes" => "jolt stripes across 1, 2, 4, 8, 16, 32 or 64 volumes, not 0"})

      plan("postgres-jolt", chunk_n: 128)
      expect(last_response).to have_api_error(400, "Validation failed for following fields: chunk_n", {"chunk_n" => "jolt's chunk size is 2, 8, 16, 32 or 64, not 128"})
    end

    it "refuses jolt where the project lacks the jolt flag" do
      project.set_ff_postgres_jolt_cache(false)
      plan("postgres-jolt")
      expect(last_response).to have_api_error(400, "Validation failed for following fields: tags")
    end
  end

  describe "postgres-bcache" do
    it "plans bcache in front of one volume" do
      configuration = plan("postgres-bcache")

      expect(last_response.status).to eq(200)
      expect(volumes(configuration)).to eq([{"size_gib" => 8000, "iops" => nil, "throughput_mibps" => nil}])
      expect(data_device(configuration)["kind"]).to eq("bcache")
    end
  end

  it "refuses a size it does not offer" do
    plan("postgres-jolt", size: "m8gd.huge")
    expect(last_response).to have_api_error(400, "Validation failed for following fields: size")
  end

  it "refuses a size the location does not offer" do
    plan("postgres-jolt", size: "standard-2")
    expect(last_response).to have_api_error(400, "Validation failed for following fields: size")
  end

  it "names a location that offers no PostgreSQL rather than the size" do
    post "/project/#{project.ubid}/location/eu-north-h1/storage-plan/postgres-jolt", {size: "m8gd.16xlarge", storage_type: "gp3", network_volume_size_gib: 8000}.to_json
    expect(last_response).to have_api_error(400, "Validation failed for following fields: location")
  end

  it "refuses a location without network storage before the storage type" do
    post "/project/#{project.ubid}/location/eu-central-h1/storage-plan/postgres-jolt", {size: "standard-2", storage_type: "local-nvme", network_volume_size_gib: 100}.to_json
    expect(last_response).to have_api_error(400, "Validation failed for following fields: location")
    expect(JSON.parse(last_response.body).dig("error", "details", "location")).to eq("eu-central-h1 offers no network storage, so there is no storage to plan")
  end

  it "refuses local storage, which has nothing to plan" do
    plan("postgres-jolt", storage_type: "local-nvme")
    expect(last_response).to have_api_error(400, "Validation failed for following fields: storage_type")
  end
end
