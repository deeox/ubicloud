# frozen_string_literal: true

require_relative "../spec_helper"
RSpec.describe Clover, "postgres-location" do
  let(:user) { create_account }

  let(:project) { project_with_default_policy(user) }

  describe "unauthenticated" do
    it "list" do
      get "/project/#{project.id}/postgres-location"
      expect(last_response).to have_api_error(401, "must include personal access token in Authorization header")
    end
  end

  describe "authenticated" do
    before do
      login_api
      # postgres_project = Project.create(name: "default")
      # allow(Config).to receive(:postgres_service_project_id).and_return(postgres_project.id)
    end

    it "list" do
      get "/project/#{project.ubid}/postgres-location"
      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)).to include("items")
      expect(JSON.parse(last_response.body)["items"].length).to eq(3)
    end

    it "with aws vm sizes" do
      Location.create(name: "us-east-2", provider: "aws", ui_name: "AWS", display_name: "display-aws-region-1", visible: true)
      get "/project/#{project.ubid}/postgres-location"
      expect(last_response.status).to eq(200)
      response = JSON.parse(last_response.body)["items"]
      expect(response.length).to eq(4)

      expect(response).to include(hash_including("name" => "hetzner-fsn1"))
      expect(response).to include(hash_including("name" => "hetzner-hel1"))
      expect(response).to include(hash_including("name" => "leaseweb-wdc02"))
      expect(response).to include(hash_including(
        "name" => "us-east-2",
        "display_name" => "display-aws-region-1",
        "ui_name" => "AWS",
        "provider" => "aws",
        "visible" => true,
        "available_vm_families" => be_an_instance_of(Array),
        "available_postgres_versions" => be_an_instance_of(Array),
      ))
      aws = response.find { |loc| loc["name"] == "us-east-2" }
      aws_families = aws["available_vm_families"]
      expect(aws_families.find { |f| f["name"] == "m8gd" }).to match hash_including(
        "name" => "m8gd",
        "display_name" => "General Purpose, Graviton4",
        "category" => "general-purpose",
        "sizes" => be_an_instance_of(Array),
      )
      expect(aws_families.find { |f| f["name"] == "i8g" }).to match hash_including(
        "name" => "i8g",
        "display_name" => "Storage Optimized, Graviton4",
        "category" => "storage-optimized",
        "sizes" => be_an_instance_of(Array),
      )
      family_names = aws_families.map { |f| f["name"] }
      expect(family_names).to eq(family_names.uniq)
      expect(aws["available_postgres_versions"]).to contain_exactly("19", "18", "17", "16")
    end

    it "reports wal_listener_supported only where a wal-listener cluster is registered" do
      registered = Location.create(name: "us-east-2", provider: "aws", ui_name: "AWS", display_name: "AWS us-east-2", visible: true)
      Location.create(name: "us-west-2", provider: "aws", ui_name: "AWS", display_name: "AWS us-west-2", visible: true)
      PostgresWalListenerCluster.create_with_id(registered, cluster_name: "c")

      get "/project/#{project.ubid}/postgres-location"
      expect(last_response.status).to eq(200)
      supported = JSON.parse(last_response.body)["items"].to_h { [it["name"], it["wal_listener_supported"]] }
      expect(supported).to eq("hetzner-fsn1" => false, "hetzner-hel1" => false, "leaseweb-wdc02" => false, "us-east-2" => true, "us-west-2" => false)
    end

    it "skips AWS locations with no availability data" do
      Location.create(name: "ap-fake-1", provider: "aws", ui_name: "AWS", display_name: "Fake AWS", visible: true)
      get "/project/#{project.ubid}/postgres-location"
      expect(last_response.status).to eq(200)
      response = JSON.parse(last_response.body)["items"]
      expect(response.map { |l| l["name"] }).not_to include("ap-fake-1")
    end

    it "returns AWS locations as-is when accept_missing_provider_availability is true" do
      aws_location = Location.create(name: "ap-fake-1", provider: "aws", ui_name: "AWS", display_name: "Fake AWS", visible: true)
      pg_location = described_class::PostgresLocation.new(aws_location, ["17", "16"], [{name: "m8gd", sizes: []}])
      get "/project/#{project.ubid}/postgres-location"

      result = described_class.filter_with_availability([pg_location], accept_missing_provider_availability: true)
      expect(result.length).to eq(1)
      expect(result.first.location.name).to eq("ap-fake-1")
    end

    it "with gcp vm sizes" do
      Location.create(name: "gcp-us-east4", provider: "gcp", ui_name: "gcp-us-east4-cell-0", display_name: "GCP us-east4", visible: true)
      get "/project/#{project.ubid}/postgres-location"
      expect(last_response.status).to eq(200)
      response = JSON.parse(last_response.body)["items"]
      gcp = response.find { |loc| loc["name"] == "gcp-us-east4" }
      expect(gcp).to match hash_including("provider" => "gcp", "display_name" => "GCP us-east4")

      families = gcp["available_vm_families"]
      family_names = families.map { |f| f["name"] }
      expect(family_names).to include("c4a-standard-lssd", "c4a-highmem-lssd")
      # Flag-gated families stay hidden until the project opts in.
      expect(family_names).not_to include("c4-standard-lssd", "c4d-standard-lssd")

      available = OptionTreeFilter.filter(provider: "gcp", location: "gcp-us-east4").map { |e| [e[:family], e[:size]] }.to_set
      families.each do |family|
        expect(family["sizes"]).not_to be_empty
        family["sizes"].each do |size|
          expect(available).to include([family["name"], size["name"]])
        end
      end
    end

    it "skips GCP locations with no availability data" do
      Location.create(name: "gcp-fake-1", provider: "gcp", ui_name: "GCP", display_name: "Fake GCP", visible: true)
      get "/project/#{project.ubid}/postgres-location"
      expect(last_response.status).to eq(200)
      response = JSON.parse(last_response.body)["items"]
      expect(response.map { |l| l["name"] }).not_to include("gcp-fake-1")
    end

    it "filters out families with no available sizes" do
      Location.create(name: "us-east-2", provider: "aws", ui_name: "AWS", display_name: "display-aws-region-1", visible: true)

      get "/project/#{project.ubid}/postgres-location"
      expect(last_response.status).to eq(200)
      response = JSON.parse(last_response.body)["items"]
      aws = response.find { |loc| loc["name"] == "us-east-2" }
      # All returned families should have at least one size
      aws["available_vm_families"].each do |family|
        expect(family["sizes"]).not_to be_empty
      end
    end

    describe "network storage" do
      let(:m8gd_sizes) {
        get "/project/#{project.ubid}/postgres-location"
        expect(last_response.status).to eq(200)
        aws = JSON.parse(last_response.body)["items"].find { |loc| loc["name"] == "us-east-2" }
        aws["available_vm_families"].find { |f| f["name"] == "m8gd" }["sizes"].to_h { [it["name"], it] }
      }

      before do
        Location.create(name: "us-east-2", provider: "aws", ui_name: "AWS", display_name: "display-aws-region-1", visible: true)
      end

      it "offers only local NVMe in sizes without the flag" do
        expect(m8gd_sizes["m8gd.large"]).to eq("name" => "m8gd.large", "vcpu" => 2, "memory_gib" => 8, "storage_size_gib" => 118, "offered_with_nvme_storage" => true, "offered_with_network_storage" => false)
      end

      it "offers network storage and its profile in sizes with the flag" do
        project.set_ff_postgres_network_backed_storage(true)

        expect(m8gd_sizes["m8gd.large"]).to eq(
          "name" => "m8gd.large",
          "vcpu" => 2,
          "memory_gib" => 8,
          "storage_size_gib" => 118,
          "offered_with_nvme_storage" => true,
          "offered_with_network_storage" => true,
          "network_storage" => {"volume_type" => "gp3", "iops" => 3600, "throughput_mibps" => 125, "min_size_gib" => 118, "max_size_gib" => 1888},
        )
      end

      it "does not offer local NVMe in sizes of a network-only family" do
        project.set_ff_postgres_network_backed_storage(true)
        stub_family_storage("m8gd", offered_with_nvme_storage: false)

        expect(m8gd_sizes["m8gd.large"].slice("offered_with_nvme_storage", "offered_with_network_storage")).to eq("offered_with_nvme_storage" => false, "offered_with_network_storage" => true)
      end

      it "offers no storage in sizes of a network-only family without the flag" do
        stub_family_storage("m8gd", offered_with_nvme_storage: false)

        expect(m8gd_sizes["m8gd.large"]).to include("offered_with_nvme_storage" => false, "offered_with_network_storage" => false)
        expect(m8gd_sizes["m8gd.large"]).not_to have_key("network_storage")
      end
    end
  end
end
