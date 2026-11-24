# frozen_string_literal: true

require_relative "../../spec_helper"

RSpec.describe Clover, "postgres wal-shadow" do
  let(:user) { create_account }

  let(:project) { project_with_default_policy(user) }

  let(:pg) do
    Prog::Postgres::PostgresResourceNexus.assemble(
      project_id: project.id,
      location_id: Location::HETZNER_FSN1_ID,
      name: "pg-ws",
      target_vm_size: "standard-2",
      target_storage_size_gib: 64,
      target_version: "17",
    ).subject
  end

  let(:ch_config) { "[ch]\nhost = \"ch.example.com\"\nport = 9440\ndatabase = \"default\"\nuser = \"default\"\npassword = \"s3cret\"\nsecure = true\n" }

  def base
    "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/wal-shadow"
  end

  def assemble_wal_shadow
    Prog::Postgres::PostgresWalShadowNexus.assemble(pg.id, ch_config:).subject
  end

  describe "unauthenticated" do
    it "cannot perform authenticated operations" do
      postgres_project = Project.create(name: "default")
      allow(Config).to receive(:postgres_service_project_id).and_return(postgres_project.id)

      [
        [:post, base],
        [:get, base],
        [:delete, base],
        [:get, "#{base}/status"],
        [:get, "#{base}/config"],
      ].each do |method, path|
        send method, path
        expect(last_response).to have_api_error(401, "must include personal access token in Authorization header")
      end
    end
  end

  describe "authenticated" do
    before do
      login_api
      postgres_project = Project.create(name: "default")
      allow(Config).to receive(:postgres_service_project_id).and_return(postgres_project.id)
      project.set_ff_postgres_wal_shadow(true)
    end

    describe "when the feature flag is disabled" do
      before { project.set_ff_postgres_wal_shadow(false) }

      it "returns 404" do
        get base
        expect(last_response).to have_api_error(404, "walshadow is not enabled for this project")
      end
    end

    describe "create" do
      it "creates a walshadow" do
        post base, {ch_config:}.to_json

        expect(last_response.status).to eq(200)
        body = JSON.parse(last_response.body)
        expect(body["postgres_id"]).to eq pg.ubid
        expect(body["state"]).to eq "creating"
        expect(body["config"]).to eq({})
        expect(body["clickhouse"]).to eq({"host" => "ch.example.com", "port" => 9440, "database" => "default", "user" => "default", "secure" => true})
        ws = pg.reload.postgres_wal_shadow
        expect(ws.base_ch_config).to eq ch_config
        expect(ws.strand.stack.first["vm_size"]).to eq "standard-2"
      end

      it "accepts and ignores deprecated boot_image and git_ref" do
        post base, {ch_config:, boot_image: "ami-legacy", git_ref: "main"}.to_json

        expect(last_response.status).to eq(200)
        expect(pg.reload.postgres_wal_shadow.strand.stack.first).not_to have_key("boot_image")
      end

      it "accepts explicit sizing and a data volume size" do
        post base, {ch_config:, vm_size: "standard-4", storage_size_gib: 80}.to_json

        expect(last_response.status).to eq(200)
        ws = pg.reload.postgres_wal_shadow
        expect(ws.strand.stack.first["vm_size"]).to eq "standard-4"
        expect(ws.strand.stack.first["storage_size_gib"]).to eq 80
      end

      it "defaults the data volume size" do
        post base, {ch_config:, vm_size: "standard-4"}.to_json

        expect(last_response.status).to eq(200)
        ws = pg.reload.postgres_wal_shadow
        expect(ws.strand.stack.first["vm_size"]).to eq "standard-4"
        expect(ws.strand.stack.first["storage_size_gib"]).to eq PostgresWalShadow::DEFAULT_STORAGE_SIZE_GIB
      end

      it "rejects a size the location does not offer" do
        post base, {ch_config:, vm_size: "m8gd.xlarge"}.to_json

        expect(last_response.status).to eq(400)
        expect(JSON.parse(last_response.body).dig("error", "details", "location")).to eq "Resource family m8gd is not available in location #{pg.location.display_name}"
      end

      it "accepts and ignores the deprecated data_on_boot_volume" do
        post base, {ch_config:, vm_size: "standard-4", storage_size_gib: 80, data_on_boot_volume: true}.to_json

        expect(last_response.status).to eq(200)
        expect(pg.reload.postgres_wal_shadow).not_to be_nil
        expect(JSON.parse(last_response.body)).not_to have_key "data_on_boot_volume"
      end

      it "rejects a second walshadow" do
        assemble_wal_shadow
        post base, {ch_config:}.to_json
        expect(last_response).to have_api_error(400, "walshadow already exists for this database")
      end
    end

    describe "create with an invalid ch_config" do
      it "rejects a ch_config that is not valid TOML" do
        post base, {ch_config: "[ch\nhost = "}.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: ch_config")
      end

      it "rejects a ch_config without a [ch] section" do
        post base, {ch_config: "host = \"ch.example.com\"\n"}.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: ch_config")
      end
    end

    describe "show" do
      it "returns the serialized walshadow" do
        ws = assemble_wal_shadow
        get base
        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["id"]).to eq ws.ubid
      end

      it "returns 404 when missing" do
        get base
        expect(last_response.status).to eq(404)
      end
    end

    describe "delete" do
      it "schedules destruction" do
        ws = assemble_wal_shadow
        delete base
        expect(last_response.status).to eq(204)
        expect(SemSnap.new(ws.id).set?("destroy")).to be true
      end

      it "is a no-op when missing" do
        delete base
        expect(last_response.status).to eq(204)
      end
    end

    describe "status" do
      it "returns the cached status snapshot" do
        ws = assemble_wal_shadow
        ws.update(status: {"paused" => true, "rows_synced" => 10, "backfills_pending" => 0, "lag_bytes" => 5, "lag_seconds" => 1, "uptime_secs" => 99}, status_at: Time.now)
        get "#{base}/status"
        expect(last_response.status).to eq(200)
        body = JSON.parse(last_response.body)
        expect(body["paused"]).to be true
        expect(body["rows_synced"]).to eq 10
        expect(body["refreshed_at"]).not_to be_nil
      end

      it "returns the per-table snapshot the daemon reports" do
        ws = assemble_wal_shadow
        ws.update(status: {"tables" => [
          {"cdc" => true, "destination_table" => "walshadow.users", "initial_load" => "copy", "source_table" => "postgres.public.users"},
          {"cdc" => true, "destination_table" => "walshadow.line_items", "initial_load" => "copy", "source_table" => "postgres.shop.items"},
        ]}, status_at: Time.now)
        get "#{base}/status"
        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["tables"]).to eq [
          {"cdc" => true, "destination_table" => "walshadow.users", "initial_load" => "copy", "source_table" => "postgres.public.users"},
          {"cdc" => true, "destination_table" => "walshadow.line_items", "initial_load" => "copy", "source_table" => "postgres.shop.items"},
        ]
      end

      it "returns null fields before the first refresh" do
        assemble_wal_shadow
        get "#{base}/status"
        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["paused"]).to be_nil
      end

      it "returns 404 when missing" do
        get "#{base}/status"
        expect(last_response.status).to eq(404)
      end
    end

    describe "config" do
      it "returns the config" do
        ws = assemble_wal_shadow
        ws.update(api_ch_config: JSON.generate({"ch" => {"url" => "http://ch", "password" => "secret"}}))
        get "#{base}/config"
        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)).to eq({"config" => {"ch" => {"url" => "http://ch", "password" => "secret"}}})
      end

      it "returns 404 when missing" do
        get "#{base}/config"
        expect(last_response.status).to eq(404)
      end

      it "deep-merges a config" do
        ws = assemble_wal_shadow
        patch "#{base}/config", {config: {ch: {url: "http://ch", password: "secret", compression: "lz4"}}}.to_json
        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)).to eq({"config" => {"ch" => {"url" => "http://ch", "password" => "secret", "compression" => "lz4"}}})
        expect(ws.reload.api_config_hash["ch"]["password"]).to eq "secret"
        expect(SemSnap.new(ws.id).set?("update_config")).to be true
      end

      it "rejects a patch whose ch is not a config section" do
        assemble_wal_shadow
        patch "#{base}/config", {config: {ch: "ch.example.com"}}.to_json
        expect(last_response).to have_api_error(400, "walshadow [ch] must be a config section")
      end

      it "repoints the ClickHouse endpoint" do
        ws = assemble_wal_shadow
        patch "#{base}/config", {config: {ch: {host: "other.example.com", port: 8123}}}.to_json
        expect(last_response.status).to eq(200)
        expect(ws.reload.clickhouse_info).to include(host: "other.example.com", port: 8123)
      end

      it "accepts a patch outside [ch]" do
        assemble_wal_shadow
        patch "#{base}/config", {config: {stream: {replicate_all: true}}}.to_json
        expect(last_response.status).to eq(200)
      end

      it "accepts arrays of scalars and of tables" do
        ws = assemble_wal_shadow
        tee = [{"table" => "orders_audit", "engine" => "MergeTree", "order_by" => ["id", "_lsn"]}]
        patch "#{base}/config", {config: {table: {public: {orders: {replicate: true, tee:}}}}}.to_json
        expect(last_response.status).to eq(200)
        expect(ws.reload.api_config_toml).to eq <<~TOML
          [table.public.orders]
          replicate = true
          [[table.public.orders.tee]]
          engine = "MergeTree"
          order_by = ["id", "_lsn"]
          table = "orders_audit"
        TOML
      end

      it "rejects null values" do
        assemble_wal_shadow
        patch "#{base}/config", {config: {ch: {host: nil}}}.to_json
        expect(last_response).to have_api_error(400, "walshadow config values must be strings, numbers, booleans, or arrays of them or of tables")
      end

      it "rejects nested arrays" do
        assemble_wal_shadow
        patch "#{base}/config", {config: {ch: {hosts: [[1, 2]]}}}.to_json
        expect(last_response).to have_api_error(400, "walshadow config values must be strings, numbers, booleans, or arrays of them or of tables")
      end

      it "returns 404 on patch when missing" do
        patch "#{base}/config", {config: {ch: {url: "x"}}}.to_json
        expect(last_response.status).to eq(404)
      end

      it "unsets keys" do
        ws = assemble_wal_shadow
        ws.update(api_ch_config: JSON.generate({"ch" => {"url" => "http://ch"}, "stream" => {"paused" => true}}))
        delete "#{base}/config", {keys: ["stream.paused"]}.to_json
        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)).to eq({"config" => {"ch" => {"url" => "http://ch"}}})
      end

      it "is a no-op unset when missing" do
        delete "#{base}/config", {keys: ["stream.paused"]}.to_json
        expect(last_response.status).to eq(204)
      end
    end
  end
end
