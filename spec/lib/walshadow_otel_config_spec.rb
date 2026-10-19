# frozen_string_literal: true

require "spec_helper"
require "walshadow_otel_config"

RSpec.describe WalshadowOtelConfig do
  let(:params) {
    {
      instance: "pwabc123def",
      postgres_server_ubid: "pxserver123",
      postgres_resource_ubid: "pgabc123def",
      postgres_resource_uuid: "11111111-1111-1111-1111-111111111111",
      location_name: "us-west-2",
      logs_endpoint: "https://logs.example:4317",
      metrics_endpoint: "https://metrics.example:4317",
      auth:,
    }
  }
  let(:auth) { true }
  let(:parsed) { YAML.safe_load(described_class.new(**params).to_config) }

  describe ".base_config" do
    it "resets the base config to nop-only pipelines" do
      base = YAML.safe_load(described_class.base_config)
      expect(base["receivers"]).to eq({"nop" => nil})
      expect(base["exporters"]).to eq({"nop" => nil})
      expect(base["service"]["pipelines"]["traces"]).to eq({"receivers" => ["nop"], "exporters" => ["nop"]})
    end
  end

  it "reads only the walshadow journald unit and both prometheus targets" do
    expect(parsed["receivers"]["journald"]["units"]).to eq(["walshadow.service"])
    expect(parsed["receivers"]["prometheus/node"]["config"]["scrape_configs"][0]["static_configs"][0]["targets"]).to eq(["localhost:9100"])
    expect(parsed["receivers"]["prometheus/walshadow"]["config"]["scrape_configs"][0]["static_configs"][0]["targets"]).to eq(["localhost:9484"])
  end

  it "exports logs and metrics to the destination endpoints with zstd + persistent queue" do
    logs = parsed["exporters"]["otlp/export_logs"]
    metrics = parsed["exporters"]["otlp/export_metrics"]
    expect(logs["endpoint"]).to eq("https://logs.example:4317")
    expect(metrics["endpoint"]).to eq("https://metrics.example:4317")
    expect(logs["compression"]).to eq("zstd")
    expect(logs["sending_queue"]).to include("storage" => "file_storage/state", "queue_size" => 5000)
    expect(metrics["sending_queue"]["queue_size"]).to eq(1000)
  end

  it "stamps resource metadata for the walshadow and its parent" do
    attrs = parsed["processors"]["resource/ubiMetadata"]["attributes"].to_h { |a| [a["key"], a["value"]] }
    expect(attrs).to include(
      "ubi.postgres_wal_shadow_ubid" => "pwabc123def",
      "ubi.postgres_server_ubid" => "pxserver123",
      "ubi.postgres_server_role" => "walshadow",
      "ubi.postgres_resource_ubid" => "pgabc123def",
      "ubi.location_name" => "us-west-2",
    )
  end

  it "wires the logs and metrics pipelines" do
    expect(parsed["service"]["pipelines"]["logs/from_node_logs"]["exporters"]).to eq(["otlp/export_logs"])
    expect(parsed["service"]["pipelines"]["metrics"]["receivers"]).to eq(["prometheus/node", "prometheus/walshadow"])
    expect(parsed["service"]["pipelines"]["metrics"]["exporters"]).to eq(["otlp/export_metrics"])
  end

  context "with auth enabled" do
    let(:auth) { true }

    it "adds the bearer token authenticator to extensions and exporters" do
      expect(parsed["extensions"]).to have_key("bearertokenauth/otlp-export")
      expect(parsed["service"]["extensions"]).to include("bearertokenauth/otlp-export")
      expect(parsed["exporters"]["otlp/export_logs"]["auth"]).to eq({"authenticator" => "bearertokenauth/otlp-export"})
    end
  end

  context "with auth disabled" do
    let(:auth) { false }

    it "omits the bearer token authenticator" do
      expect(parsed["extensions"]).not_to have_key("bearertokenauth/otlp-export")
      expect(parsed["service"]["extensions"]).not_to include("bearertokenauth/otlp-export")
      expect(parsed["exporters"]["otlp/export_logs"]).not_to have_key("auth")
    end
  end
end
