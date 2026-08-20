# frozen_string_literal: true

require "spec_helper"
require "tempfile"

RSpec.describe NetworkMetering::GcpTierMap do
  before { described_class.reset! }
  after { described_class.reset! }

  it "returns {} when the config path is unset" do
    expect(Config).to receive(:pg_network_metering_gcp_tier_map_path).and_return(nil)
    expect(described_class.load).to eq({})
  end

  it "returns {} when the config path is empty" do
    expect(Config).to receive(:pg_network_metering_gcp_tier_map_path).and_return("")
    expect(described_class.load).to eq({})
  end

  it "loads and memoizes the YAML at the configured path" do
    tempfile = Tempfile.new(["gcp_tier_map", ".yml"])
    tempfile.write(<<~YAML)
      regions_to_continents:
        us-east1: northamerica
        europe-west1: europe
      continents_to_continents_to_tiers:
        northamerica:
          northamerica: 1
          europe: 2
    YAML
    tempfile.close
    expect(Config).to receive(:pg_network_metering_gcp_tier_map_path).twice.and_return(tempfile.path)
    expect(YAML).to receive(:safe_load_file).with(tempfile.path).once.and_call_original
    first = described_class.load
    second = described_class.load
    expect(first).to eq(second)
    expect(first["regions_to_continents"]).to eq({"us-east1" => "northamerica", "europe-west1" => "europe"})
    expect(first["continents_to_continents_to_tiers"]).to eq({"northamerica" => {"northamerica" => 1, "europe" => 2}})
  ensure
    tempfile&.unlink
  end

  it "matches the canonical fork YAML at config/gcp_tier_map.yml" do
    expect(Config).to receive(:pg_network_metering_gcp_tier_map_path).and_return(File.expand_path("../../../../config/gcp_tier_map.yml", __FILE__))
    map = described_class.load
    expect(map["regions_to_continents"]).to include("us-east1" => "northamerica", "europe-west1" => "europe", "australia-southeast1" => "oceania")
    expect(map["continents_to_continents_to_tiers"]["northamerica"]["europe"]).to eq(2)
    expect(map["continents_to_continents_to_tiers"]["northamerica"]["africa"]).to eq(4)
  end

  it "falls back to {} and logs when the file is missing" do
    expect(Config).to receive(:pg_network_metering_gcp_tier_map_path).and_return("/nonexistent/gcp_tier_map.yml")
    expect(Clog).to receive(:emit).with("gcp tier map load failed, falling back to flat pricing", anything)
    expect(described_class.load).to eq({})
  end

  it "falls back to {} and logs on YAML syntax error" do
    tempfile = Tempfile.new(["gcp_tier_map", ".yml"])
    tempfile.write("not: valid: yaml: [")
    tempfile.close
    expect(Config).to receive(:pg_network_metering_gcp_tier_map_path).and_return(tempfile.path)
    expect(Clog).to receive(:emit).with("gcp tier map load failed, falling back to flat pricing", anything)
    expect(described_class.load).to eq({})
  ensure
    tempfile&.unlink
  end

  it "falls back to {} on empty YAML (nil result)" do
    tempfile = Tempfile.new(["gcp_tier_map", ".yml"])
    tempfile.write("")
    tempfile.close
    expect(Config).to receive(:pg_network_metering_gcp_tier_map_path).and_return(tempfile.path)
    expect(described_class.load).to eq({})
  ensure
    tempfile&.unlink
  end

  it "falls back to {} and logs when required top-level keys are missing" do
    tempfile = Tempfile.new(["gcp_tier_map", ".yml"])
    tempfile.write("something_else: 1\n")
    tempfile.close
    expect(Config).to receive(:pg_network_metering_gcp_tier_map_path).and_return(tempfile.path)
    expect(Clog).to receive(:emit).with("gcp tier map schema invalid, falling back to flat pricing", anything)
    expect(described_class.load).to eq({})
  ensure
    tempfile&.unlink
  end
end
