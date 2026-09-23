# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe Serializers::PostgresWalShadow do
  let(:project) { Project.create(name: "test-project") }
  let(:location_id) { Location::HETZNER_FSN1_ID }
  let(:postgres_resource) { create_postgres_resource(project:, location_id:) }
  let(:ws) { Prog::Postgres::PostgresWalShadowNexus.assemble(postgres_resource.id, ch_config: "[ch]\n").subject }

  it "serializes the base view" do
    data = described_class.serialize(ws)
    expect(data).to eq({
      id: ws.ubid,
      postgres_id: postgres_resource.ubid,
      location: postgres_resource.display_location,
      state: "creating",
      vm_size: "standard-2",
      storage_size_gib: PostgresWalShadow::DEFAULT_STORAGE_SIZE_GIB,
      data_on_boot_volume: false,
      created_at: ws.created_at.iso8601,
      clickhouse: {host: nil, port: nil, database: nil, user: nil, secure: nil},
    })
  end

  it "serializes the clickhouse target from the config, before any status" do
    ws.update(base_ch_config: "[ch]\nhost = \"ch.example.com\"\nport = 9440\ndatabase = \"default\"\nuser = \"default\"\npassword = \"s\"\nsecure = true\n")
    data = described_class.serialize(ws)
    expect(data[:clickhouse]).to eq({host: "ch.example.com", port: 9440, database: "default", user: "default", secure: true})
  end

  it "serializes the detailed view with config and cached status" do
    ws.update(
      api_ch_config: JSON.generate({"ch" => {"url" => "u", "password" => "s"}}),
      status: {"paused" => true, "rows_synced" => 7},
      status_at: Time.now,
    )
    data = described_class.serialize(ws, {detailed: true})
    expect(data[:config]).to eq({"ch" => {"url" => "u", "password" => "s"}})
    expect(data[:status][:paused]).to be true
    expect(data[:status][:rows_synced]).to eq 7
    expect(data[:status][:refreshed_at]).not_to be_nil
  end

  it "serializes null status fields before the first refresh" do
    data = described_class.serialize_status(ws)
    expect(data.keys).to eq(described_class::STATUS_KEYS.map(&:to_sym) + [:refreshed_at])
    expect(data.values.compact).to be_empty
  end

  it "serializes a status poll failure alongside the stale counters" do
    error_at = (Time.now - 60).iso8601
    ws.update(status: {"rows_synced" => 7, "error" => "walshadow.service failed", "error_at" => error_at, "error_count" => 6}, status_at: Time.now - 300)
    data = described_class.serialize_status(ws)
    expect(data[:rows_synced]).to eq 7
    expect(data[:error]).to eq "walshadow.service failed"
    expect(data[:error_at]).to eq error_at
    expect(data[:error_count]).to eq 6
    expect(data[:refreshed_at]).to eq ws.status_at.iso8601
  end

  it "stops reporting a failure nothing is re-observing, while keeping the counters" do
    ws.update(status: {"rows_synced" => 7, "error" => "walshadow.service failed", "error_detail" => "d", "error_count" => 6,
                       "daemon_state" => "failed", "daemon_result" => "exit-code", "daemon_restarts" => 6,
                       "error_at" => (Time.now - PostgresWalShadow::STATUS_ERROR_MAX_AGE - 60).iso8601}, status_at: Time.now - 300)
    data = described_class.serialize_status(ws)
    expect(data[:rows_synced]).to eq 7
    described_class::ERROR_KEYS.each { expect(data[it.to_sym]).to be_nil }
  end

  it "serializes the full status field set" do
    tables = [{"cdc" => true, "destination_table" => "walshadow.users", "initial_load" => "copy", "source_table" => "postgres.public.users"}]
    ws.update(status: {"tables" => tables, "ch_host" => "h", "promotion_ready" => false, "target_replay_lsn" => "0/0"}, status_at: Time.now)
    data = described_class.serialize_status(ws)
    expect(data[:tables]).to eq [{source_table: "postgres.public.users", destination_table: "walshadow.users", initial_load: "copy", cdc: true}]
    expect(data[:ch_host]).to eq "h"
    expect(data[:promotion_ready]).to be false
    expect(data[:target_replay_lsn]).to eq "0/0"
  end

  it "reduces each status table to the reported fields" do
    ws.update(status: {"tables" => [
      {"source_table" => "postgres.shop.items", "rows" => 12},
      "postgres.public.users",
    ]}, status_at: Time.now)
    expect(described_class.serialize_status(ws)[:tables]).to eq [
      {source_table: "postgres.shop.items", destination_table: nil, initial_load: nil, cdc: nil},
    ]
  end

  it "reports no status tables before the first refresh" do
    expect(described_class.serialize_status(ws)[:tables]).to be_nil
  end
end
