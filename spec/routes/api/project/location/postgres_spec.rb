# frozen_string_literal: true

require_relative "../../spec_helper"

RSpec.describe Clover, "postgres" do
  let(:user) { create_account }

  let(:project) { project_with_default_policy(user) }

  let(:pg) do
    Prog::Postgres::PostgresResourceNexus.assemble(
      project_id: project.id,
      location_id: Location::HETZNER_FSN1_ID,
      name: "pg-with-permission",
      target_vm_size: "standard-2",
      target_storage_size_gib: 128,
      target_version: "16",
    ).subject
  end

  describe "unauthenticated" do
    it "cannot perform authenticated operations" do
      postgres_project = Project.create(name: "default")
      allow(Config).to receive(:postgres_service_project_id).and_return(postgres_project.id)

      [
        [:get, "/project/#{project.ubid}/location/#{pg.display_location}/postgres"],
        [:post, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/test-postgres"],
        [:delete, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}"],
        [:delete, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}"],
        [:get, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}"],
        [:get, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}"],
        [:post, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}/read-replica"],
        [:post, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}/promote-read-replica"],
        [:post, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}/promote"],
        [:post, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/firewall-rule"],
        [:delete, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/firewall-rule/foo_ubid"],
        [:post, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/restore"],
        [:post, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}/restore"],
        [:post, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/reset-superuser-password"],
        [:post, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}/reset-superuser-password"],
        [:get, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/ca-certificates"],
        [:post, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/create-client-cert-keypart"],
        [:get, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metrics"],
        [:post, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/upgrade"],
        [:get, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/backup"],
        [:get, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/extensions"],
        [:post, "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/set-backup-schedule"],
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
    end

    describe "list" do
      it "empty" do
        get "/project/#{project.ubid}/location/#{TEST_LOCATION}/postgres"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["items"]).to eq([])
      end

      it "success single" do
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["items"].length).to eq(1)
      end

      it "success multiple" do
        Prog::Postgres::PostgresResourceNexus.assemble(
          project_id: project.id,
          location_id: Location::HETZNER_FSN1_ID,
          name: "pg-test-2",
          target_vm_size: "standard-2",
          target_storage_size_gib: 128,
        )

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["items"].length).to eq(2)
      end
    end

    describe "create" do
      # Serializing the restore point lists the timeline's backup bucket.
      def stub_backups
        s3 = instance_double(Aws::S3::Client)
        allow(Aws::S3::Client).to receive(:new).and_return(s3)
        allow(s3).to receive(:list_objects_v2).and_return(instance_double(Aws::S3::Types::ListObjectsV2Output, contents: [], is_truncated: false))
      end

      it "with a private subnet IPv4 range" do
        post "/project/#{project.ubid}/location/eu-central-h1/postgres/test-postgres-range", {
          size: "standard-2",
          storage_size: 64,
          private_subnet_ipv4_range: "172.17.0.0/20",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(PostgresResource.first(name: "test-postgres-range").private_subnet.net4.to_s).to eq("172.17.0.0/20")
      end

      it "with an invalid private subnet IPv4 range" do
        post "/project/#{project.ubid}/location/eu-central-h1/postgres/test-postgres-range", {
          size: "standard-2",
          storage_size: 64,
          private_subnet_ipv4_range: "8.8.8.0/24",
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: private_subnet_ipv4_range")
        expect(PostgresResource.where(name: "test-postgres-range").count).to eq(0)
      end

      it "success" do
        post "/project/#{project.ubid}/location/eu-central-h1/postgres/test-postgres-no-ha", {
          size: "standard-2",
          storage_size: 64,
          ha_type: "none",
        }.to_json

        expect(last_response.status).to eq(200)
        response = JSON.parse(last_response.body)
        expect(response["name"]).to eq("test-postgres-no-ha")
        expect(response).to have_key("created_at")
        expect(response["created_at"]).to match(/\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}[Z+-]/)

        post "/project/#{project.ubid}/location/eu-central-h1/postgres/test-postgres-async", {
          size: "standard-2",
          storage_size: 64,
          ha_type: "async",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["name"]).to eq("test-postgres-async")

        post "/project/#{project.ubid}/location/eu-central-h1/postgres/test-postgres-sync", {
          size: "standard-2",
          storage_size: 64,
          ha_type: "sync",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["name"]).to eq("test-postgres-sync")

        post "/project/#{project.ubid}/location/eu-central-h1/postgres/test-postgres-config", {
          size: "standard-2",
          storage_size: 64,
          ha_type: "none",
          pg_config: {"wal_level" => "logical"},
        }.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["name"]).to eq("test-postgres-config")

        get "/project/#{project.ubid}/location/eu-central-h1/postgres/test-postgres-config"
        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["name"]).to eq("test-postgres-config")

        get "/project/#{project.ubid}/location/eu-central-h1/postgres/test-postgres-config/config"
        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["pg_config"]).to eq({"wal_level" => "logical"})
      end

      # sync_wal_listener stays in the advertised option list either way; only the create
      # and modify paths are gated, so an un-flagged project sees it offered and
      # is refused when it asks for it.
      it "refuses sync_wal_listener ha_type unless the project is flagged" do
        post "/project/#{project.ubid}/location/eu-central-h1/postgres/test-pg-sync-wal-listener", {
          size: "standard-2",
          storage_size: 64,
          ha_type: "sync_wal_listener",
        }.to_json

        expect(last_response.status).to eq(400)
        expect(JSON.parse(last_response.body).dig("error", "details", "ha_type")).to eq("sync_wal_listener HA is not enabled for this project")
        expect(PostgresResource[name: "test-pg-sync-wal-listener"]).to be_nil
      end

      it "creates a sync_wal_listener postgres when the project is flagged" do
        project.set_ff_chc_postgres_sync_wal_listener(true)
        PostgresWalListenerCluster.create_with_id(Location[Location::HETZNER_FSN1_ID], cluster_name: "cell-cluster")

        post "/project/#{project.ubid}/location/eu-central-h1/postgres/test-pg-sync-wal-listener", {
          size: "standard-2",
          storage_size: 64,
          ha_type: "sync_wal_listener",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(PostgresResource[name: "test-pg-sync-wal-listener"].ha_type).to eq("sync_wal_listener")
      end

      it "refuses sync_wal_listener ha_type in a location without a listener cluster" do
        project.set_ff_chc_postgres_sync_wal_listener(true)

        post "/project/#{project.ubid}/location/eu-central-h1/postgres/test-pg-sync-wal-listener", {
          size: "standard-2",
          storage_size: 64,
          ha_type: "sync_wal_listener",
        }.to_json

        expect(last_response.status).to eq(400)
        expect(JSON.parse(last_response.body).dig("error", "details", "ha_type")).to eq("sync_wal_listener HA is not available in this location")
        expect(PostgresResource[name: "test-pg-sync-wal-listener"]).to be_nil
      end

      # Publicly signed certificates mean no per-resource root CA is generated, and
      # the listener's control channel has nothing to verify the endpoint against.
      it "refuses sync_wal_listener ha_type when the resource would get publicly signed certificates" do
        project.set_ff_chc_postgres_sync_wal_listener(true)
        PostgresWalListenerCluster.create_with_id(Location[Location::HETZNER_FSN1_ID], cluster_name: "cell-cluster")
        expect(PostgresCertificateMode).to receive(:publicly_signed?).and_return(true)

        post "/project/#{project.ubid}/location/eu-central-h1/postgres/test-pg-sync-wal-listener", {
          size: "standard-2",
          storage_size: 64,
          ha_type: "sync_wal_listener",
        }.to_json

        expect(last_response.status).to eq(400)
        expect(JSON.parse(last_response.body).dig("error", "details", "ha_type")).to eq("sync_wal_listener HA is not supported for resources with publicly signed certificates")
        expect(PostgresResource[name: "test-pg-sync-wal-listener"]).to be_nil
      end

      it "ignores submitted flavor" do
        post "/project/#{project.ubid}/location/eu-central-h1/postgres/test-postgres-config", {
          size: "standard-2",
          storage_size: 64,
          flavor: "invalid",
        }.to_json
        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["name"]).to eq("test-postgres-config")
        expect(JSON.parse(last_response.body)["flavor"]).to eq("standard")
      end

      it "fails for a network storage type when not available" do
        post "/project/#{project.ubid}/location/eu-central-h1/postgres/test-postgres-ebs", {
          size: "standard-2",
          storage_size: 64,
          storage_type: "gp3",
        }.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: storage_type", {"storage_type" => "Invalid storage type. Available options: local-nvme"})
      end

      it "rejects volume settings on the local drive" do
        post "/project/#{project.ubid}/location/eu-central-h1/postgres/test-postgres-none", {
          size: "standard-2",
          storage_size: 64,
          network_volume_size_gib: 64,
        }.to_json
        expect(last_response.status).to eq(400)
      end

      it "fails for data volume configuration on the local drive" do
        post "/project/#{project.ubid}/location/eu-central-h1/postgres/test-postgres-config-instance", {
          size: "standard-2",
          storage_size: 64,
          network_volume_iops: 16000,
        }.to_json
        expect(last_response.status).to eq(400)
      end

      it "fails where the volume type is offered but the feature flag is not set" do
        create_private_location(project:)

        post "/project/#{project.ubid}/location/aws-us-west-2/postgres/test-postgres-flag-off", {
          size: "m8gd.large",
          storage_size: 118,
          storage_type: "gp3",
          network_volume_size_gib: 64,
        }.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: storage_type", {"storage_type" => "Network storage is not available for this project"})
      end

      it "requires a network volume size for network storage" do
        project.set_ff_postgres_network_backed_storage(true)
        create_private_location(project:)

        post "/project/#{project.ubid}/location/aws-us-west-2/postgres/test-postgres-no-size", {
          size: "m8gd.large",
          storage_size: 118,
          storage_type: "gp3",
        }.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: network_volume_size_gib")
      end

      it "fails for hyperdisk volume types on aws locations" do
        project.set_ff_postgres_network_backed_storage(true)
        create_private_location(project:)

        post "/project/#{project.ubid}/location/aws-us-west-2/postgres/test-postgres-hyperdisk-aws", {
          size: "m8gd.large",
          storage_size: 118,
          storage_type: "hyperdisk-balanced",
          network_volume_size_gib: 4096,
        }.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: storage_type")
      end

      it "persists the requested configuration as one object" do
        project.set_ff_postgres_network_backed_storage(true)
        create_private_location(project:)
        stub_backups

        post "/project/#{project.ubid}/location/aws-us-west-2/postgres/test-postgres-config", {
          size: "m8gd.large",
          storage_size: 118,
          storage_type: "gp3",
          network_volume_size_gib: 4096,
          network_volume_iops: 16000,
          network_volume_throughput_mibps: 500,
        }.to_json

        expect(last_response.status).to eq(200)
        pg = PostgresResource.first(name: "test-postgres-config")
        expect(pg.storage_type).to eq("gp3")
        expect(pg.network_volume_size_gib).to eq(4096)
        expect(pg.network_volume_iops).to eq(16000)
        expect(pg.network_volume_throughput_mibps).to eq(500)
        expect(PostgresStorageConfiguration[pg.storage_configuration_id].owner_id).to eq(pg.id)
      end

      describe "with the jolt cache" do
        def create_on_gp3(name, **params)
          post "/project/#{project.ubid}/location/aws-us-west-2/postgres/#{name}", {size: "m8gd.large", storage_size: 118, storage_type: "gp3", network_volume_size_gib: 4096, **params}.to_json
        end

        before do
          project.set_ff_postgres_network_backed_storage(true)
          create_private_location(project:)
          stub_backups
        end

        describe "taking a storage plan" do
          def storage_plan(**params)
            post "/project/#{project.ubid}/location/aws-us-west-2/storage-plan/postgres-jolt", {size: "m8gd.large", storage_type: "gp3", network_volume_size_gib: 4096, **params}.to_json
            JSON.parse(last_response.body)
          end

          def create_from(plan, **params)
            post "/project/#{project.ubid}/location/aws-us-west-2/postgres/test-postgres-plan", {size: "m8gd.large", storage_size: 118, storage_configuration: plan, **params}.to_json
          end

          def patch_with(plan, **params)
            patch "/project/#{project.ubid}/location/aws-us-west-2/postgres/test-postgres-plan", {storage_configuration: plan, **params}.to_json
          end

          def dat(configuration) = PostgresStorageConfiguration.data_device_spec(configuration)

          let(:plan) { storage_plan(stripes: 2, chunk_n: 16, mode: "ordered") }

          it "creates a resource on the plan, storing its own copy with a generation" do
            create_from(plan)

            expect(last_response.status).to eq(200)
            pg = PostgresResource.first(name: "test-postgres-plan")
            expect(PostgresStorageConfiguration.same_devices?(pg.target_storage_configuration, plan)).to be true
            expect([pg.network_volume_count, pg.jolt_chunk_n, pg.storage_cache]).to eq([2, 16, "jolt_ordered"])
            expect(PostgresStorageConfiguration[pg.storage_configuration_id].owner_id).to eq(pg.id)
          end

          it "refuses a plan alongside the fields it replaces, or a storage cache tag naming another cache" do
            create_from(plan, network_volume_size_gib: 4096)
            expect(last_response).to have_api_error(400, "Validation failed for following fields: storage_configuration", {"storage_configuration" => "storage_configuration replaces storage_type and the network_volume fields; give one or the other"})

            create_from(plan, tags: [{key: "chc_postgres_storage_cache", value: "jolt"}])
            expect(last_response).to have_api_error(400, "Validation failed for following fields: tags", {"tags" => "chc_postgres_storage_cache names jolt, but storage_configuration is jolt_ordered"})
          end

          it "takes a plan with a storage cache tag naming its cache, by any of its names" do
            create_from(plan, tags: [{key: "chc_postgres_storage_cache", value: "jolt_ordered"}])
            expect(last_response.status).to eq(200)
            expect(PostgresResource.first(name: "test-postgres-plan").storage_cache).to eq("jolt_ordered")

            # jolt_unordered names jolt's cache; the tag keeps the name the client gave.
            post "/project/#{project.ubid}/location/aws-us-west-2/postgres/test-postgres-plan-2", {size: "m8gd.large", storage_size: 118, storage_configuration: storage_plan(stripes: 2), tags: [{key: "chc_postgres_storage_cache", value: "jolt_unordered"}]}.to_json
            expect(last_response.status).to eq(200)
            expect(PostgresResource.first(name: "test-postgres-plan-2").tags).to eq([{"key" => "chc_postgres_storage_cache", "value" => "jolt_unordered"}])
          end

          it "rewrites a read replica's storage cache tag to the configuration it copies" do
            create_from(plan)
            expect(PostgresTimeline).to receive(:earliest_restore_time).and_return(true)
            post "/project/#{project.ubid}/location/aws-us-west-2/postgres/test-postgres-plan/read-replica", {name: "test-postgres-plan-replica", tags: [{key: "chc_postgres_storage_cache", value: "bcache"}]}.to_json
            expect(last_response.status).to eq(200)
            replica = PostgresResource.first(name: "test-postgres-plan-replica")
            expect([replica.storage_cache, replica.tags]).to eq(["jolt_ordered", [{"key" => "chc_postgres_storage_cache", "value" => "jolt_ordered"}]])
          end

          it "rewrites the storage cache tag to the plan's cache, so tags read back and resent keep it" do
            post "/project/#{project.ubid}/location/aws-us-west-2/postgres/test-postgres-plan", {size: "m8gd.large", storage_size: 118, storage_type: "gp3", network_volume_size_gib: 4096, tags: [{key: "env", value: "staging"}, {key: "chc_postgres_storage_cache", value: "jolt"}]}.to_json
            pg = PostgresResource.first(name: "test-postgres-plan")
            patch_with(plan)
            expect(last_response.status).to eq(200)
            expect(pg.reload.tags).to eq([{"key" => "env", "value" => "staging"}, {"key" => "chc_postgres_storage_cache", "value" => "jolt_ordered"}])

            # A read-modify-write update resends the tags it read with another change.
            patch "/project/#{project.ubid}/location/aws-us-west-2/postgres/test-postgres-plan", {tags: pg.tags, network_volume_size_gib: 4096}.to_json
            expect(last_response.status).to eq(200)
            expect(pg.reload.storage_cache).to eq("jolt_ordered")
          end

          it "refuses a configuration Clover would not build for the size" do
            create_from(plan.merge("volumes" => plan["volumes"].map { (it["id"] == "data-1") ? it.merge("iops" => 4000) : it }))
            expect(last_response).to have_api_error(400, "Validation failed for following fields: storage_configuration", {"storage_configuration" => "storage_configuration is not a network storage configuration as Clover builds one; plan one with storage-plan"})

            create_from(plan.merge("partitions" => []))
            expect(last_response).to have_api_error(400, "Validation failed for following fields: storage_configuration", {"storage_configuration" => "storage_configuration differs from what Clover builds for m8gd.large with its settings; plan one with storage-plan"})
          end

          it "refuses a stripe count or chunk size jolt does not take" do
            four = storage_plan(stripes: 4)
            three = four.merge(
              "volumes" => four["volumes"].reject { it["id"] == "data-3" },
              "logical_volumes" => four["logical_volumes"].map { (it == dat(four)) ? it.merge("volume_ids" => %w[data-0 data-1 data-2]) : it },
            )
            create_from(three)
            expect(last_response).to have_api_error(400, "Validation failed for following fields: storage_configuration", {"storage_configuration" => "stripes: jolt stripes across 1, 2, 4, 8, 16, 32 or 64 volumes, not 3"})

            create_from(plan.merge("logical_volumes" => plan["logical_volumes"].map { (it == dat(plan)) ? it.merge("chunk_n" => 128) : it }))
            expect(last_response).to have_api_error(400, "Validation failed for following fields: storage_configuration", {"storage_configuration" => "chunk_n: jolt's chunk size is 2, 8, 16, 32 or 64, not 128"})
          end

          it "refuses a plan past the volumes the instance can attach" do
            storage_plan(stripes: 32)
            expect(last_response).to have_api_error(400, "Validation failed for following fields: size", {"size" => "m8gd.large attaches at most 31 network volumes, not the 32 this layout takes"})
          end

          it "creates a resource on a plan past 16 stripes" do
            create_from(storage_plan(size: "m8gd.16xlarge", stripes: 32), size: "m8gd.16xlarge", storage_size: 3800)
            expect(last_response.status).to eq(200)
            expect(PostgresResource.first(name: "test-postgres-plan").network_volume_count).to eq(32)
          end

          it "refuses to move a 32-stripe resource onto an instance that attaches fewer volumes" do
            create_from(storage_plan(size: "m8gd.16xlarge", stripes: 32), size: "m8gd.16xlarge", storage_size: 3800)
            patch "/project/#{project.ubid}/location/aws-us-west-2/postgres/test-postgres-plan", {size: "m8gd.large", storage_size: 118}.to_json
            expect(last_response).to have_api_error(400, "Validation failed for following fields: size", {"size" => "m8gd.large attaches at most 31 network volumes, not the 32 this layout takes"})
          end

          it "keeps the configuration when an update submits the same plan, and takes a new one" do
            create_from(plan)
            pg = PostgresResource.first(name: "test-postgres-plan")
            configuration_id = pg.storage_configuration_id

            patch_with(plan)
            expect(last_response.status).to eq(200)
            expect(pg.reload.storage_configuration_id).to eq(configuration_id)

            patch_with(storage_plan(stripes: 2, chunk_n: 16, mode: "ordered", network_volume_size_gib: 8192))
            expect(last_response.status).to eq(200)
            expect(pg.reload.storage_configuration_id).not_to eq(configuration_id)
            expect(pg.network_volume_size_gib).to eq(8192)
          end

          it "restripes a resource whose update submits a plan with another stripe count and chunk size" do
            create_from(plan)
            pg = PostgresResource.first(name: "test-postgres-plan")

            patch_with(storage_plan(stripes: 4, chunk_n: 32))
            expect(last_response.status).to eq(200)
            expect([pg.reload.network_volume_count, pg.jolt_chunk_n, pg.storage_cache]).to eq([4, 32, "jolt"])
          end

          it "replaces the servers for a new chunk size rather than changing it under a cache" do
            create_from(plan)
            pg = PostgresResource.first(name: "test-postgres-plan")
            configuration_id = pg.storage_configuration_id

            patch_with(storage_plan(stripes: 2, chunk_n: 32, mode: "ordered"))
            expect(last_response.status).to eq(200)
            expect([pg.reload.network_volume_count, pg.jolt_chunk_n]).to eq([2, 32])
            expect(pg.storage_configuration_id).not_to eq(configuration_id)
            expect(pg.representative_server.needs_recycling?).to be true
          end

          it "keys a plan's request errors to storage_configuration" do
            create_from(plan.merge("volumes" => plan["volumes"].map { (it["kind"] == "network_volume") ? it.merge("volume_type" => "st1") : it }))
            expect(last_response).to have_api_error(400, "Validation failed for following fields: storage_configuration", {"storage_configuration" => "storage_type: Invalid storage type. Available options: local-nvme, gp3, io2"})
          end

          it "creates a resource on a bcache plan" do
            post "/project/#{project.ubid}/location/aws-us-west-2/storage-plan/postgres-bcache", {size: "m8gd.large", storage_type: "gp3", network_volume_size_gib: 4096}.to_json
            create_from(JSON.parse(last_response.body))

            expect(last_response.status).to eq(200)
            expect(PostgresResource.first(name: "test-postgres-plan").storage_cache).to eq("bcache")
          end

          it "moves a local resource onto a plan" do
            post "/project/#{project.ubid}/location/aws-us-west-2/postgres/test-postgres-plan", {size: "m8gd.large", storage_size: 118}.to_json
            pg = PostgresResource.first(name: "test-postgres-plan")
            expect(pg.network_backed?).to be false

            patch_with(plan)
            expect(last_response.status).to eq(200)
            expect([pg.reload.network_backed?, pg.network_volume_count]).to eq([true, 2])
          end

          it "refuses an update that submits a plan alongside the fields it replaces" do
            create_from(plan)
            patch_with(plan, storage_type: "gp3")
            expect(last_response).to have_api_error(400, "Validation failed for following fields: storage_configuration", {"storage_configuration" => "storage_configuration replaces storage_type and the network_volume fields; give one or the other"})
          end
        end

        it "puts network storage behind jolt when the storage cache tag asks" do
          create_on_gp3("test-postgres-jolt", tags: [{key: "chc_postgres_storage_cache", value: "jolt"}])

          expect(last_response.status).to eq(200)
          pg = PostgresResource.first(name: "test-postgres-jolt")
          expect([pg.storage_cache, pg.target_image_family]).to eq(["jolt", "ubuntu-2604"])
          expect(pg.representative_server.network_volume.storage_configuration_id).to eq(pg.storage_configuration_id)
        end

        it "runs jolt ordered when the storage cache tag asks for jolt_ordered" do
          create_on_gp3("test-postgres-jolt", tags: [{key: "chc_postgres_storage_cache", value: "jolt_ordered"}])

          expect(last_response.status).to eq(200)
          pg = PostgresResource.first(name: "test-postgres-jolt")
          expect([pg.storage_cache, PostgresStorageConfiguration.data_device_spec(pg.storage_configuration)["profile"]]).to eq(["jolt_ordered", "ordered_writeback"])
        end

        it "reads jolt_unordered back as jolt" do
          create_on_gp3("test-postgres-jolt", tags: [{key: "chc_postgres_storage_cache", value: "jolt_unordered"}])

          expect(last_response.status).to eq(200)
          expect(PostgresResource.first(name: "test-postgres-jolt").storage_cache).to eq("jolt")
        end

        it "keeps a resource's cache when a resize omits the tag" do
          create_on_gp3("test-postgres-jolt", tags: [{key: "chc_postgres_storage_cache", value: "jolt"}])
          pg = PostgresResource.first(name: "test-postgres-jolt")

          patch "/project/#{project.ubid}/location/aws-us-west-2/postgres/test-postgres-jolt", {network_volume_size_gib: 8192}.to_json
          expect(last_response.status).to eq(200)
          expect([pg.reload.storage_cache, pg.network_volume_size_gib]).to eq(["jolt", 8192])
        end

        it "keeps a resource's stripes and chunk size when a resize names storage fields" do
          create_on_gp3("test-postgres-jolt", tags: [{key: "chc_postgres_storage_cache", value: "jolt"}])
          pg = PostgresResource.first(name: "test-postgres-jolt")
          pg.update(target_storage_configuration: pg.copy_storage_configuration(stripes: 2, chunk_n: 16))

          patch "/project/#{project.ubid}/location/aws-us-west-2/postgres/test-postgres-jolt", {network_volume_size_gib: 8192}.to_json
          expect(last_response.status).to eq(200)
          expect([pg.reload.network_volume_count, pg.jolt_chunk_n, pg.network_volume_size_gib]).to eq([2, 16, 8192])
        end

        it "keeps a resource's cache when new tags leave out the storage cache tag" do
          create_on_gp3("test-postgres-jolt", tags: [{key: "chc_postgres_storage_cache", value: "jolt"}])
          pg = PostgresResource.first(name: "test-postgres-jolt")
          configuration_id = pg.storage_configuration_id

          patch "/project/#{project.ubid}/location/aws-us-west-2/postgres/test-postgres-jolt", {tags: [{key: "team", value: "db"}]}.to_json
          expect(last_response.status).to eq(200)
          expect([pg.reload.storage_cache, pg.storage_configuration_id]).to eq(["jolt", configuration_id])
        end

        it "defaults to jolt" do
          create_on_gp3("test-postgres-default")

          expect(last_response.status).to eq(200)
          expect(PostgresResource.first(name: "test-postgres-default").storage_cache).to eq("jolt")
        end

        it "builds bcache when the tag asks" do
          create_on_gp3("test-postgres-bcache", tags: [{key: "chc_postgres_storage_cache", value: "bcache"}])

          expect(last_response.status).to eq(200)
          expect(PostgresResource.first(name: "test-postgres-bcache").storage_cache).to eq("bcache")
        end

        it "stripes jolt from the single-volume profile the console sends, raising each share to gp3's included rates" do
          create_on_gp3("test-postgres-console", network_volume_size_gib: 500, network_volume_iops: 3600, network_volume_throughput_mibps: 125)

          expect(last_response.status).to eq(200)
          volumes = PostgresStorageConfiguration.network_volume_specs(PostgresResource.first(name: "test-postgres-console").storage_configuration)
          expect(volumes.map { it.slice("size_gib", "iops", "throughput_mibps") }).to eq(Array.new(4) { {"size_gib" => 125, "iops" => 3000, "throughput_mibps" => 125} })
        end

        it "refuses a storage cache tag naming a cache it does not build" do
          create_on_gp3("test-postgres-lvmcache", tags: [{key: "chc_postgres_storage_cache", value: "lvmcache"}])
          expect(last_response).to have_api_error(400, "Validation failed for following fields: tags")
        end

        it "accepts the storage cache tag on local storage, where it has nothing to select" do
          post "/project/#{project.ubid}/location/aws-us-west-2/postgres/test-postgres-local-jolt", {size: "m8gd.large", storage_size: 118, tags: [{key: "chc_postgres_storage_cache", value: "jolt"}]}.to_json
          expect(last_response.status).to eq(200)
          expect(PostgresResource.first(name: "test-postgres-local-jolt").network_backed?).to be false
        end
      end

      it "fails for configuration outside the volume type's envelope" do
        project.set_ff_postgres_network_backed_storage(true)
        create_private_location(project:)

        post "/project/#{project.ubid}/location/aws-us-west-2/postgres/test-postgres-bad-iops", {
          size: "m8gd.large",
          storage_size: 118,
          storage_type: "gp3",
          network_volume_size_gib: 4096,
          network_volume_iops: 90_000,
          tags: [{key: "chc_postgres_storage_cache", value: "bcache"}],
        }.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: network_volume_iops")
      end

      it "reports throughput errors under the API field name" do
        project.set_ff_postgres_network_backed_storage(true)
        create_private_location(project:)

        post "/project/#{project.ubid}/location/aws-us-west-2/postgres/test-postgres-bad-throughput", {
          size: "m8gd.large",
          storage_size: 118,
          storage_type: "gp3",
          network_volume_size_gib: 4096,
          network_volume_throughput_mibps: 2001,
          tags: [{key: "chc_postgres_storage_cache", value: "bcache"}],
        }.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: network_volume_throughput_mibps")
      end

      it "fails for a network volume below the product floor" do
        project.set_ff_postgres_network_backed_storage(true)
        create_private_location(project:)

        post "/project/#{project.ubid}/location/aws-us-west-2/postgres/test-postgres-tiny", {
          size: "m8gd.large",
          storage_size: 118,
          storage_type: "gp3",
          network_volume_size_gib: 16,
        }.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: network_volume_size_gib")
      end

      it "fails for a network volume larger than the volume type allows" do
        project.set_ff_postgres_network_backed_storage(true)
        create_private_location(project:)

        post "/project/#{project.ubid}/location/aws-us-west-2/postgres/test-postgres-huge", {
          size: "m8gd.large",
          storage_size: 118,
          storage_type: "gp3",
          network_volume_size_gib: 65_537,
          tags: [{key: "chc_postgres_storage_cache", value: "bcache"}],
        }.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: network_volume_size_gib")
      end

      it "fails for network storage on a family whose config turns EBS off" do
        project.set_ff_postgres_network_backed_storage(true)
        stub_family_storage("m8gd", offered_with_network_storage: false)
        create_private_location(project:)

        post "/project/#{project.ubid}/location/aws-us-west-2/postgres/test-postgres-no-ebs", {
          size: "m8gd.large",
          storage_size: 118,
          storage_type: "gp3",
          network_volume_size_gib: 4096,
        }.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: storage_type", {"storage_type" => "Network storage is not available for the m8gd family"})
      end

      it "fails for local storage on a family whose config turns NVMe off" do
        project.set_ff_postgres_network_backed_storage(true)
        stub_family_storage("m8gd", offered_with_nvme_storage: false)
        create_private_location(project:)

        post "/project/#{project.ubid}/location/aws-us-west-2/postgres/test-postgres-no-nvme", {
          size: "m8gd.large",
          storage_size: 118,
        }.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: storage_type", {"storage_type" => "Local NVMe storage is not available for the m8gd family"})
      end

      describe "switching storage layouts" do
        let(:aws_pg) {
          project.set_ff_postgres_network_backed_storage(true)
          create_private_location(project:)
          stub_backups
          post "/project/#{project.ubid}/location/aws-us-west-2/postgres/test-postgres-layout", {size: "m8gd.large", storage_size: 118}.to_json
          expect(last_response.status).to eq(200)
          PostgresResource.first(name: "test-postgres-layout")
        }

        before { aws_pg }

        def patch_layout(params)
          patch "/project/#{project.ubid}/location/aws-us-west-2/postgres/test-postgres-layout", params.to_json
        end

        def observe_disk_usage(percent)
          DB[:postgres_disk_usage_monitor].insert(postgres_server_id: aws_pg.representative_server.id, data_disk_usage_percent: percent, observed_at: Time.now)
        end

        def put_server_on_network_volume(size_gib)
          nv = NetworkVolume.create(location_id: aws_pg.location_id, size_gib:)
          aws_pg.representative_server.vm.vm_storage_volumes_dataset.exclude(boot: true).update(size_gib:, network_volume_id: nv.id)
        end

        it "resizes a network-backed resource's instance, keeping its configuration when the local disks match" do
          patch_layout(storage_type: "gp3", network_volume_size_gib: 4096)
          configuration_id = aws_pg.reload.storage_configuration_id

          patch_layout(size: "m8gd.xlarge", storage_size: 237)
          expect(last_response.status).to eq(200)
          expect(aws_pg.reload.target_vm_size).to eq("m8gd.xlarge")
          expect(aws_pg.storage_configuration_id).to eq(configuration_id)
        end

        it "lays the configuration out again for an instance with other local disks" do
          patch_layout(storage_type: "gp3", network_volume_size_gib: 4096)
          patch_layout(size: "m8gd.12xlarge", storage_size: 2850)

          expect(last_response.status).to eq(200)
          expect(aws_pg.reload.target_storage_configuration["logical_volumes"].first).to include("kind" => "md_raid0", "members" => ["cache-dev", "nvme1", "nvme2"])
          expect(aws_pg.network_volume_size_gib).to eq(4096)
        end

        # The shrink guard must compare cache sizes. Comparing against the
        # network volume size would reject unrelated updates.
        it "updates a network-backed resource without tripping the storage shrink guard" do
          patch_layout(storage_type: "gp3", network_volume_size_gib: 4096)
          server = aws_pg.reload.representative_server
          nv = NetworkVolume.create(location_id: aws_pg.location_id, size_gib: 4096)
          server.vm.vm_storage_volumes_dataset.exclude(boot: true).update(size_gib: 4096, network_volume_id: nv.id)
          expect(server.reload.storage_size_gib).to eq 4096
          expect(server.billed_storage_size_gib).to eq aws_pg.target_storage_size_gib

          patch_layout(tags: [{key: "env", value: "staging"}])
          expect(last_response.status).to eq(200)
          expect(aws_pg.reload.tags).to eq([{"key" => "env", "value" => "staging"}])
        end

        it "moves a local resource onto a network volume with less local storage, checking the data against the volume" do
          aws_pg.representative_server.vm.vm_storage_volumes_dataset.exclude(boot: true).update(size_gib: 237)
          patch_layout(storage_size: 118, storage_type: "gp3", network_volume_size_gib: 4096)
          expect(last_response.status).to eq(200)
          expect([aws_pg.reload.storage_type, aws_pg.network_volume_size_gib]).to eq(["gp3", 4096])
        end

        it "moves a local resource onto a network volume by replacing its servers" do
          patch_layout(storage_type: "gp3", network_volume_size_gib: 4096, network_volume_iops: 16_000)

          expect(last_response.status).to eq(200)
          expect(aws_pg.reload.storage_type).to eq("gp3")
          expect(aws_pg.network_volume_size_gib).to eq(4096)
          expect(aws_pg.network_volume_iops).to eq(16_000)
          expect(aws_pg.representative_server.needs_recycling?).to be true
        end

        it "moves a resource onto jolt when the tag asks" do
          patch_layout(storage_type: "gp3", network_volume_size_gib: 4096, tags: [{key: "chc_postgres_storage_cache", value: "jolt"}])

          expect(last_response.status).to eq(200)
          # m8gd.large's 88.5 GB of cache holds under 0.9 of 4,096 GiB.
          expect([aws_pg.reload.storage_cache, aws_pg.network_volume_count, aws_pg.jolt_chunk_n]).to eq(["jolt", 4, 2])
        end

        it "replaces servers to switch a network resource from bcache to jolt when the tag changes" do
          patch_layout(storage_type: "gp3", network_volume_size_gib: 4096, tags: [{key: "chc_postgres_storage_cache", value: "bcache"}])
          configuration_id = aws_pg.reload.storage_configuration_id
          expect(aws_pg.storage_cache).to eq("bcache")

          patch_layout(tags: [{key: "chc_postgres_storage_cache", value: "jolt"}])
          expect(last_response.status).to eq(200)
          expect([aws_pg.reload.storage_cache, aws_pg.network_volume_count, aws_pg.jolt_chunk_n]).to eq(["jolt", 4, 2])
          expect(aws_pg.storage_configuration_id).not_to eq(configuration_id)
          expect(aws_pg.network_volume_size_gib).to eq(4096)
          expect(aws_pg.representative_server.needs_recycling?).to be true
        end

        it "switches a network resource from jolt back to bcache when the tag changes" do
          patch_layout(storage_type: "gp3", network_volume_size_gib: 4096, tags: [{key: "chc_postgres_storage_cache", value: "jolt"}])
          expect(aws_pg.reload.storage_cache).to eq("jolt")

          patch_layout(tags: [{key: "chc_postgres_storage_cache", value: "bcache"}])
          expect(last_response.status).to eq(200)
          expect(aws_pg.reload.storage_cache).to eq("bcache")
        end

        it "keeps jolt through a resize that names no cache" do
          patch_layout(storage_type: "gp3", network_volume_size_gib: 4096, tags: [{key: "chc_postgres_storage_cache", value: "jolt"}])

          patch_layout(network_volume_size_gib: 8192)
          expect(last_response.status).to eq(200)
          expect([aws_pg.reload.storage_cache, aws_pg.network_volume_size_gib]).to eq(["jolt", 8192])
        end

        it "switches jolt's mode by tag" do
          patch_layout(storage_type: "gp3", network_volume_size_gib: 4096, tags: [{key: "chc_postgres_storage_cache", value: "jolt_ordered"}])

          # Plain jolt is unordered, so re-sending it leaves ordered mode.
          patch_layout(tags: [{key: "chc_postgres_storage_cache", value: "jolt"}])
          expect(last_response.status).to eq(200)
          expect(aws_pg.reload.storage_cache).to eq("jolt")

          patch_layout(tags: [{key: "chc_postgres_storage_cache", value: "jolt_ordered"}])
          expect(last_response.status).to eq(200)
          expect(aws_pg.reload.storage_cache).to eq("jolt_ordered")
        end

        it "keeps a jolt stripe through a resize, checking each volume's share" do
          patch_layout(storage_type: "gp3", network_volume_size_gib: 4096, tags: [{key: "chc_postgres_storage_cache", value: "jolt"}])
          aws_pg.reload.update_storage_configuration(aws_pg.copy_storage_configuration(stripes: 4))

          # Over one gp3 volume's 65536 GiB, within four.
          patch_layout(network_volume_size_gib: 100_000)
          expect(last_response.status).to eq(200)
          expect([aws_pg.reload.network_volume_count, aws_pg.network_volume_size_gib]).to eq([4, 100_000])

          # Each share rounds up to gp3's included 3000 IOPS.
          patch_layout(network_volume_iops: 4000)
          expect(last_response.status).to eq(200)
          expect(aws_pg.reload.network_volume_iops).to eq(12_000)
        end

        it "keeps jolt when the volume type changes" do
          patch_layout(storage_type: "gp3", network_volume_size_gib: 4096, tags: [{key: "chc_postgres_storage_cache", value: "jolt"}])

          patch_layout(storage_type: "io2")
          expect(last_response.status).to eq(200)
          expect([aws_pg.reload.storage_type, aws_pg.storage_cache]).to eq(["io2", "jolt"])
        end

        it "keeps the layout and its generation when the request names no storage type" do
          patch_layout(storage_type: "gp3", network_volume_size_gib: 4096)
          configuration_id = aws_pg.reload.storage_configuration_id

          patch_layout(ha_type: "async")
          expect(last_response.status).to eq(200)
          expect(aws_pg.reload.storage_configuration_id).to eq(configuration_id)

          patch_layout(storage_type: "gp3", network_volume_size_gib: 4096)
          expect(last_response.status).to eq(200)
          expect(aws_pg.reload.storage_configuration_id).to eq(configuration_id)
        end

        it "keeps what a resize leaves out, so it names only what changes" do
          patch_layout(storage_type: "gp3", network_volume_size_gib: 4096, network_volume_iops: 16_000, network_volume_throughput_mibps: 500)
          patch_layout(network_volume_size_gib: 8192)
          expect(last_response.status).to eq(200)
          expect([aws_pg.reload.storage_type, aws_pg.network_volume_size_gib, aws_pg.network_volume_iops, aws_pg.network_volume_throughput_mibps]).to eq(["gp3", 8192, 16_000, 500])

          patch_layout(storage_type: "gp3", network_volume_iops: 20_000)
          expect(last_response.status).to eq(200)
          expect([aws_pg.reload.network_volume_size_gib, aws_pg.network_volume_iops, aws_pg.network_volume_throughput_mibps]).to eq([8192, 20_000, 500])
        end

        it "carries only the size to a new volume type, whose IOPS and throughput limits differ" do
          patch_layout(storage_type: "gp3", network_volume_size_gib: 4096, network_volume_iops: 16_000, network_volume_throughput_mibps: 500)
          patch_layout(storage_type: "io2")
          expect(last_response.status).to eq(200)
          expect([aws_pg.reload.storage_type, aws_pg.network_volume_size_gib, aws_pg.network_volume_iops, aws_pg.network_volume_throughput_mibps]).to eq(["io2", 4096, nil, nil])
        end

        it "refuses a move onto a storage kind the family's config turns off" do
          stub_family_storage("m8gd", offered_with_network_storage: false)
          patch_layout(storage_type: "gp3", network_volume_size_gib: 4096)
          expect(last_response).to have_api_error(400, "Validation failed for following fields: storage_type", {"storage_type" => "Network storage is not available for the m8gd family"})
          expect(aws_pg.reload.network_backed?).to be false
        end

        it "refuses moving a local database into an EBS-only family" do
          project.set_ff_enable_m6id(true)
          stub_family_storage("m6id", offered_with_nvme_storage: false)
          patch_layout(size: "m6id.large", storage_size: 118)
          expect(last_response).to have_api_error(400, "Validation failed for following fields: storage_type", {"storage_type" => "Local NVMe storage is not available for the m6id family"})
        end

        it "keeps changing an existing database after its family's config turns its storage kind off" do
          stub_family_storage("m8gd", offered_with_nvme_storage: false)
          patch_layout(tags: [{key: "env", value: "staging"}])
          expect(last_response.status).to eq(200)
        end

        it "refuses network volume settings on local storage that name no network storage type" do
          patch_layout(network_volume_size_gib: 4096)
          expect(last_response).to have_api_error(400, "Validation failed for following fields: storage_type")
          expect(aws_pg.reload.network_backed?).to be false
        end

        it "moves a network-backed resource back onto local storage when the data fits" do
          patch_layout(storage_type: "gp3", network_volume_size_gib: 256)
          put_server_on_network_volume(256)
          observe_disk_usage(10)

          patch_layout(storage_type: "local-nvme")

          expect(last_response.status).to eq(200)
          expect(aws_pg.reload.network_backed?).to be false
        end

        it "checks an explicit local request in GiB while servers still sit on network volumes" do
          put_server_on_network_volume(112)
          observe_disk_usage(89.3)

          patch_layout(storage_type: "local-nvme", storage_size: 118)

          expect(last_response).to have_api_error(400, "Validation failed for following fields: storage_size")
        end

        it "checks a shrink in GiB while servers still sit on network volumes after a switch back" do
          put_server_on_network_volume(112)
          # 100 GiB used of the 112 GiB volume, over 80% of 118 GB (109.9 GiB).
          observe_disk_usage(89.3)

          patch_layout(storage_size: 118)

          expect(last_response).to have_api_error(400, "Validation failed for following fields: storage_size")
        end

        it "refuses a smaller layout that would not hold the data" do
          patch_layout(storage_type: "gp3", network_volume_size_gib: 4096)
          put_server_on_network_volume(4096)
          observe_disk_usage(50)

          patch_layout(storage_type: "local-nvme")

          expect(last_response).to have_api_error(400, "Validation failed for following fields: storage_size")
          expect(aws_pg.reload.storage_type).to eq("gp3")
        end

        it "measures AWS local storage in GiB when checking that it would hold the data" do
          patch_layout(storage_type: "gp3", network_volume_size_gib: 128)
          put_server_on_network_volume(128)
          # 89.6 GiB used: under 80% of 118 decimal GB, over 80% of its 109.9 GiB.
          observe_disk_usage(70)

          patch_layout(storage_type: "local-nvme")

          expect(last_response).to have_api_error(400, "Validation failed for following fields: storage_size")
        end

        it "measures AWS local storage in GiB when moving it to a network volume" do
          aws_pg.representative_server.vm.vm_storage_volumes_dataset.exclude(boot: true).update(size_gib: 118)
          # 74.7 GiB used of 118 decimal GB fits 80% of a 96 GiB volume.
          observe_disk_usage(68)

          patch_layout(storage_type: "gp3", network_volume_size_gib: 96)

          expect(last_response.status).to eq(200)
          expect(aws_pg.reload.network_volume_size_gib).to eq(96)
        end

        it "needs no disk usage reading to move AWS local storage to a larger network volume" do
          aws_pg.representative_server.vm.vm_storage_volumes_dataset.exclude(boot: true).update(size_gib: 118)

          patch_layout(storage_type: "gp3", network_volume_size_gib: 112)

          expect(last_response.status).to eq(200)
        end

        it "refuses a smaller network volume that would not hold the data, naming the volume size" do
          patch_layout(storage_type: "gp3", network_volume_size_gib: 4096)
          put_server_on_network_volume(4096)
          observe_disk_usage(50)

          patch_layout(storage_type: "gp3", network_volume_size_gib: 1024)

          expect(last_response).to have_api_error(400, "Validation failed for following fields: network_volume_size_gib")
          expect(aws_pg.reload.network_volume_size_gib).to eq(4096)
        end

        it "refuses a smaller layout without a recent disk usage observation" do
          patch_layout(storage_type: "gp3", network_volume_size_gib: 4096)

          patch_layout(storage_type: "gp3", network_volume_size_gib: 64)

          expect(last_response).to have_api_error(400, "Metrics unavailable right now to verify scale down safety")
          expect(aws_pg.reload.network_volume_size_gib).to eq(4096)
        end
      end

      it "invalid location" do
        project.set_ff_visible_locations(["latitude-fra"])
        post "/project/#{project.ubid}/location/eu-central-a1/postgres/test-postgres", {
          size: "standard-2",
          storage_size: 64,
          ha_type: "sync",
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: location", {"location" => "Invalid location. Available options: eu-central-h1, us-east-1, us-east-a2, us-west-2"})
      end

      it "location not exist" do
        post "/project/#{project.ubid}/location/not-exist-location/postgres/test-postgres", {
          size: "standard-2",
          storage_size: 64,
          ha_type: "sync",
        }.to_json

        expect(last_response).to have_api_error(404, "Validation failed for following path components: location")
      end

      it "invalid size" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/test-postgres", {
          size: "invalid-size",
          storage_size: 64,
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: size", {"size" => "Invalid size."})
      end

      it "invalid config values" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/test-postgres", {
          size: "standard-2",
          storage_size: 64,
          pg_config: {"wal_level" => "invalid"},
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: pg_config.wal_level")
      end

      it "valid config values" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/test-postgres", {
          size: "standard-2",
          storage_size: 64,
          pg_config: {"wal_level" => "logical"},
        }.to_json

        expect(last_response.status).to eq(200)
      end

      it "can set and update tags" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/test-postgres", {
          size: "standard-2",
          storage_size: 64,
          ha_type: "sync",
          tags: [{key: "env", value: "test"}, {key: "team", value: "devops"}],
        }.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["tags"]).to eq([{"key" => "env", "value" => "test"}, {"key" => "team", "value" => "devops"}])

        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/test-postgres", {
          tags: [{key: "env", value: "prod"}, {key: "team", value: "devops"}],
        }.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["tags"]).to eq([{"key" => "env", "value" => "prod"}, {"key" => "team", "value" => "devops"}])
      end

      it "fails to create if project has hit spending cutoff" do
        project.update(cutoff_at: Time.now)
        post "/project/#{project.ubid}/location/eu-central-h1/postgres/test-postgres-no-ha", {
          size: "standard-2",
          storage_size: 64,
          ha_type: "none",
        }.to_json

        expect(last_response).to have_api_error(400, "This project has been cut off from additional spending.")
        expect(PostgresResource[name: "test-postgres-no-ha"]).to be_nil
      end

      it "fails to update database properties if project has hit spending cutoff" do
        project.update(cutoff_at: Time.now)
        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
          size: "standard-8",
        }.to_json

        expect(last_response).to have_api_error(400, "This project has been cut off from additional spending.")
        expect(pg.reload.target_vm_size).to eq("standard-2")
      end

      it "fails to create read-replica if project has hit spending cutoff" do
        project.update(cutoff_at: Time.now)
        post "/project/#{project.ubid}/location/eu-central-h1/postgres/#{pg.name}/read-replica", {
          name: "my-read-replica",
        }.to_json

        expect(last_response).to have_api_error(400, "This project has been cut off from additional spending.")
        expect(PostgresResource[name: "my-read-replica"]).to be_nil
      end

      it "fails to restore if project has hit spending cutoff" do
        project.update(cutoff_at: Time.now)
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/restore", {
          name: "restored-pg",
          restore_target: Time.now.utc.to_datetime.rfc3339,
        }.to_json

        expect(last_response).to have_api_error(400, "This project has been cut off from additional spending.")
        expect(PostgresResource[name: "restored-pg"]).to be_nil
      end

      it "can update database properties" do
        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
          size: "standard-8",
          storage_size: 256,
          ha_type: "async",
        }.to_json

        expect(pg.reload.target_vm_size).to eq("standard-8")
        expect(pg.reload.target_storage_size_gib).to eq(256)
        expect(pg.reload.ha_type).to eq("async")
        expect(last_response.status).to eq(200)
      end

      it "refuses switching to sync_wal_listener ha_type in a location without a listener cluster" do
        project.set_ff_chc_postgres_sync_wal_listener(true)

        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
          ha_type: "sync_wal_listener",
        }.to_json

        expect(last_response.status).to eq(400)
        expect(JSON.parse(last_response.body).dig("error", "details", "ha_type")).to eq("sync_wal_listener HA is not available in this location")
        expect(pg.reload.ha_type).to eq("none")
      end

      it "updates a sync_wal_listener resource in a location without a listener cluster when ha_type is unchanged" do
        project.set_ff_chc_postgres_sync_wal_listener(true)
        pg.update(ha_type: "sync_wal_listener")

        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
          tags: [{key: "env", value: "prod"}],
        }.to_json

        expect(last_response.status).to eq(200)
        expect(pg.reload.tags).to eq([{"key" => "env", "value" => "prod"}])
      end

      it "logs scale and high availability changes" do
        expect(Clog).to receive(:emit).with("Postgres database scale requested", {postgres_scale: {
          resource_ubid: pg.ubid,
          project_ubid: project.ubid,
          account_ubid: user.ubid,
          location: pg.display_location,
          current_vm_size: "standard-2",
          target_vm_size: "standard-8",
          current_storage_size_gib: 128,
          target_storage_size_gib: 256,
          current_vcpu_count: 2,
          target_vcpu_count: 16,
        }}).and_call_original
        expect(Clog).to receive(:emit).with("Postgres database high availability change requested", {postgres_ha_change: {
          resource_ubid: pg.ubid,
          project_ubid: project.ubid,
          account_ubid: user.ubid,
          location: pg.display_location,
          current_ha_type: "none",
          target_ha_type: "async",
          current_standby_count: 0,
          target_standby_count: 1,
          vcpu_count: 8,
          storage_size_gib: 256,
        }}).and_call_original

        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
          size: "standard-8",
          storage_size: 256,
          ha_type: "async",
        }.to_json

        expect(last_response.status).to eq(200)
      end

      it "logs vcpu and storage sizes when only high availability changes" do
        allow(Clog).to receive(:emit).and_call_original
        expect(Clog).not_to receive(:emit).with("Postgres database scale requested", anything)
        expect(Clog).to receive(:emit).with("Postgres database high availability change requested", {postgres_ha_change: {
          resource_ubid: pg.ubid,
          project_ubid: project.ubid,
          account_ubid: user.ubid,
          location: pg.display_location,
          current_ha_type: "none",
          target_ha_type: "sync",
          current_standby_count: 0,
          target_standby_count: 2,
          vcpu_count: 2,
          storage_size_gib: 128,
        }}).and_call_original

        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
          ha_type: "sync",
        }.to_json

        expect(last_response.status).to eq(200)
      end

      it "does not log scale or high availability changes if the configuration is unchanged" do
        allow(Clog).to receive(:emit).and_call_original
        expect(Clog).not_to receive(:emit).with("Postgres database scale requested", anything)
        expect(Clog).not_to receive(:emit).with("Postgres database high availability change requested", anything)

        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
          tags: [{key: "env", value: "prod"}],
        }.to_json

        expect(last_response.status).to eq(200)
      end

      it "clears storage auto-scale semaphores on update" do
        pg.incr_storage_auto_scale_action_performed_80
        pg.incr_storage_auto_scale_action_performed_85
        pg.incr_storage_auto_scale_action_performed_90

        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
          size: "standard-2",
          storage_size: 128,
          ha_type: "none",
        }.to_json

        expect(last_response.status).to eq(200)
        strand_id = pg.strand.id
        expect(Semaphore.where(strand_id:, name: "storage_auto_scale_action_performed_80").count).to eq(0)
        expect(Semaphore.where(strand_id:, name: "storage_auto_scale_action_performed_85").count).to eq(0)
        expect(Semaphore.where(strand_id:, name: "storage_auto_scale_action_performed_90").count).to eq(0)
      end

      it "preserves existing init_script when not provided in patch request" do
        PostgresInitScript.create_with_id(pg, init_script: "sudo whoami")

        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
          size: "standard-2",
          storage_size: 128,
          ha_type: "none",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(pg.reload.init_script.init_script).to eq("sudo whoami")
      end

      it "can scale down storage if the requested size is enough for existing data" do
        expect(project).to receive(:postgres_resources_dataset).and_return(instance_double(PostgresResource.dataset.class, first: pg, association_join: instance_double(Sequel::Dataset, sum: 1))).at_least(:once)
        expect(described_class).to receive(:authorized_project).with(user, project.id).and_return(project)
        DB[:postgres_disk_usage_monitor].insert(postgres_server_id: pg.representative_server.id, data_disk_usage_percent: 5, observed_at: Time.now)

        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
          storage_size: 64,
        }.to_json

        expect(pg.reload.target_storage_size_gib).to eq(64)
      end

      it "does not scale down storage if the requested size is too small for existing data" do
        expect(project).to receive(:postgres_resources_dataset).and_return(instance_double(Sequel::Dataset, first: pg))
        expect(described_class).to receive(:authorized_project).with(user, project.id).and_return(project)
        expect(pg.representative_server).to receive(:storage_size_gib).and_return(128).at_least(:once)
        DB[:postgres_disk_usage_monitor].insert(postgres_server_id: pg.representative_server.id, data_disk_usage_percent: 95, observed_at: Time.now)

        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
          storage_size: 64,
        }.to_json

        expect(pg.reload.target_storage_size_gib).to eq(128)
        expect(last_response).to have_api_error(400, "Validation failed for following fields: storage_size", {"storage_size" => "Insufficient storage size is requested. It is only possible to reduce the storage size if the current usage is less than 80% of the requested size."})
      end

      it "returns error message if current usage is unknown" do
        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
          size: "standard-3",
        }.to_json

        expect(pg.reload.target_vm_size).to eq("standard-2")
        expect(last_response).to have_api_error(400, "Validation failed for following fields: size")
      end

      it "blocks scale down if the disk usage observation is stale" do
        expect(project).to receive(:postgres_resources_dataset).and_return(instance_double(PostgresResource.dataset.class, first: pg, association_join: instance_double(Sequel::Dataset, sum: 1))).at_least(:once)
        expect(described_class).to receive(:authorized_project).with(user, project.id).and_return(project)
        DB[:postgres_disk_usage_monitor].insert(postgres_server_id: pg.representative_server.id, data_disk_usage_percent: 5, observed_at: Time.now - PostgresServer::DISK_USAGE_MAX_AGE_SECONDS - 60)

        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
          storage_size: 64,
        }.to_json

        expect(last_response.status).to eq(400)
        expect(JSON.parse(last_response.body)["error"]["message"]).to eq("Metrics unavailable right now to verify scale down safety")
      end

      it "blocks scale down if there is no disk usage observation" do
        expect(project).to receive(:postgres_resources_dataset).and_return(instance_double(PostgresResource.dataset.class, first: pg, association_join: instance_double(Sequel::Dataset, sum: 1))).at_least(:once)
        expect(described_class).to receive(:authorized_project).with(user, project.id).and_return(project)

        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
          storage_size: 64,
        }.to_json

        expect(last_response.status).to eq(400)
        expect(JSON.parse(last_response.body)["error"]["message"]).to eq("Metrics unavailable right now to verify scale down safety")
        expect(pg.reload.target_storage_size_gib).to eq(128)
      end

      it "fails to update read replica" do
        pg.update(parent_id: pg.id)

        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
          size: "standard-4",
        }.to_json

        expect(last_response).to have_api_error(400, "Read replicas cannot be modified directly! Please modify the parent database instead.")
      end

      it "read-replica" do
        expect(PostgresTimeline).to receive(:earliest_restore_time).and_return(true)

        post "/project/#{project.ubid}/location/eu-central-h1/postgres/#{pg.name}/read-replica", {
          name: "my-read-replica",
        }.to_json

        expect(last_response.status).to eq(200)
      end

      it "read-replica in another location" do
        project.set_ff_postgres_cross_region_read_replica(true)
        parent_location = create_private_location(project:)
        replica_location = create_private_location(project:, name: "us-east-1", zone_id: "use1-az1")
        parent = Prog::Postgres::PostgresResourceNexus.assemble(project_id: project.id, location_id: parent_location.id, name: "aws-parent", target_vm_size: "m8gd.large", target_storage_size_gib: 118, target_version: "16", private_subnet_ipv4_range: "10.50.0.0/24").subject
        parent.timeline.update(cached_earliest_backup_at: Time.now)

        # The range is taken in the parent's location only, so it is free in the replica's.
        post "/project/#{project.ubid}/location/aws-us-west-2/postgres/#{parent.name}/read-replica", {name: "east-replica", read_replica_location: "aws-us-east-1", private_subnet_ipv4_range: "10.50.0.0/24"}.to_json

        expect(last_response.status).to eq(200)
        replica = PostgresResource.first(name: "east-replica")
        expect(replica.location_id).to eq(replica_location.id)
        expect(replica.timeline.id).to eq(parent.timeline.id)
        expect(replica.private_subnet.net4.to_s).to eq("10.50.0.0/24")
      end

      it "read-replica in another GCP location" do
        project.set_ff_postgres_cross_region_read_replica(true)
        parent_location, replica_location = %w[gcp-us-east4 gcp-us-central1].map do |name|
          loc = Location.create(name:, display_name: name, ui_name: name, provider: "gcp", visible: true, project_id: project.id)
          LocationCredentialGcp.create_with_id(loc, project_id: "test-project", service_account_email: "sa@test-project.iam.gserviceaccount.com", credentials_json: "{}")
          loc
        end
        parent = Prog::Postgres::PostgresResourceNexus.assemble(project_id: project.id, location_id: parent_location.id, name: "gcp-parent", target_vm_size: "c4a-standard-lssd-4", target_storage_size_gib: 375, target_version: "16").subject
        parent.timeline.update(cached_earliest_backup_at: Time.now)

        post "/project/#{project.ubid}/location/gcp-us-east4/postgres/#{parent.name}/read-replica", {name: "central1-replica", read_replica_location: "gcp-us-central1"}.to_json

        expect(last_response.status).to eq(200)
        replica = PostgresResource.first(name: "central1-replica")
        expect(replica.location_id).to eq(replica_location.id)
        expect(replica.timeline.id).to eq(parent.timeline.id)
      end

      it "read-replica in another location of a provider that cannot read backups across regions is refused" do
        project.set_ff_postgres_cross_region_read_replica(true)
        Location.create(name: "hetzner-private", display_name: "hetzner-private", ui_name: "hetzner-private", provider: "hetzner", visible: true, project_id: project.id)

        post "/project/#{project.ubid}/location/eu-central-h1/postgres/#{pg.name}/read-replica", {name: "r", read_replica_location: "hetzner-private"}.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: read_replica_location", {"read_replica_location" => "Read replicas in another location are not supported for this provider"})
      end

      it "read-replica in another location needs the project flag" do
        create_private_location(project:)

        post "/project/#{project.ubid}/location/eu-central-h1/postgres/#{pg.name}/read-replica", {name: "r", read_replica_location: "aws-us-west-2"}.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: read_replica_location", {"read_replica_location" => "Read replicas in another location are not enabled for this project"})
      end

      it "read-replica ignores a location query parameter" do
        pg.timeline.update(cached_earliest_backup_at: Time.now)

        post "/project/#{project.ubid}/location/eu-central-h1/postgres/#{pg.name}/read-replica?location=nowhere", {name: "my-read-replica"}.to_json

        expect(last_response.status).to eq(200)
        expect(PostgresResource.first(name: "my-read-replica").location_id).to eq(pg.location_id)
      end

      it "read-replica in the parent's own location needs no project flag" do
        pg.timeline.update(cached_earliest_backup_at: Time.now)

        post "/project/#{project.ubid}/location/eu-central-h1/postgres/#{pg.name}/read-replica", {name: "my-read-replica", read_replica_location: "eu-central-h1"}.to_json

        expect(last_response.status).to eq(200)
        expect(PostgresResource.first(name: "my-read-replica").location_id).to eq(pg.location_id)
      end

      it "limits a resize to sizes the read replica's location offers" do
        project.set_ff_postgres_cross_region_read_replica(true)
        create_private_location(project:, name: "eu-west-1", zone_id: "euw1-az1")
        parent = Prog::Postgres::PostgresResourceNexus.assemble(project_id: project.id, location_id: create_private_location(project:).id, name: "aws-parent", target_vm_size: "m8gd.large", target_storage_size_gib: 118, target_version: "16").subject
        parent.timeline.update(cached_earliest_backup_at: Time.now)
        post "/project/#{project.ubid}/location/aws-us-west-2/postgres/#{parent.name}/read-replica", {name: "eu-replica", read_replica_location: "aws-eu-west-1"}.to_json
        expect(last_response.status).to eq(200)

        # eu-west-1 has no c8id.
        project.set_ff_enable_c8id(true)
        patch "/project/#{project.ubid}/location/aws-us-west-2/postgres/#{parent.name}", {size: "c8id.large", storage_size: 118}.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: size", {"size" => "Invalid size. Not offered in aws-eu-west-1, where a read replica runs."})
        expect(parent.reload.target_vm_size).to eq("m8gd.large")

        patch "/project/#{project.ubid}/location/aws-us-west-2/postgres/#{parent.name}", {size: "m8gd.xlarge", storage_size: 237}.to_json
        expect(last_response.status).to eq(200)
        expect(parent.reload.target_vm_size).to eq("m8gd.xlarge")
      end

      it "read-replica rejects an unknown location" do
        post "/project/#{project.ubid}/location/eu-central-h1/postgres/#{pg.name}/read-replica", {name: "r", read_replica_location: "nowhere"}.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: read_replica_location", {"read_replica_location" => "Invalid location"})
      end

      it "read-replica in another cloud is refused" do
        project.set_ff_postgres_cross_region_read_replica(true)
        create_private_location(project:)

        post "/project/#{project.ubid}/location/eu-central-h1/postgres/#{pg.name}/read-replica", {name: "r", read_replica_location: "aws-us-west-2"}.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: read_replica_location", {"read_replica_location" => "Read replicas in another location are not supported for this provider"})
      end

      it "read-replica in another location must offer the parent's size" do
        project.set_ff_postgres_cross_region_read_replica(true)
        project.set_ff_enable_c8id(true)
        create_private_location(project:, name: "eu-west-1", zone_id: "euw1-az1")
        parent = Prog::Postgres::PostgresResourceNexus.assemble(project_id: project.id, location_id: create_private_location(project:).id, name: "aws-parent", target_vm_size: "c8id.large", target_storage_size_gib: 118, target_version: "16").subject
        parent.timeline.update(cached_earliest_backup_at: Time.now)

        # eu-west-1 has no c8id.
        post "/project/#{project.ubid}/location/aws-us-west-2/postgres/#{parent.name}/read-replica", {name: "eu-replica", read_replica_location: "aws-eu-west-1"}.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: read_replica_location", {"read_replica_location" => "aws-eu-west-1 does not offer the parent's size"})
      end

      it "read-replica rejects a location the project cannot see" do
        post "/project/#{project.ubid}/location/eu-central-h1/postgres/#{pg.name}/read-replica", {name: "r", read_replica_location: "us-west-2"}.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: read_replica_location", {"read_replica_location" => "Invalid location"})
      end

      it "read-replica carries the parent's whole storage configuration" do
        expect(PostgresTimeline).to receive(:earliest_restore_time).and_return(true)
        allow(Prog::Postgres::PostgresResourceNexus).to receive(:assemble).and_call_original
        expect(Prog::Postgres::PostgresResourceNexus).to receive(:assemble)
          .with(hash_including(:target_storage_configuration))
          .and_call_original

        post "/project/#{project.ubid}/location/eu-central-h1/postgres/#{pg.name}/read-replica", {
          name: "my-read-replica-network-config",
        }.to_json

        expect(last_response.status).to eq(200)
      end

      it "read-replica with a private subnet IPv4 range" do
        expect(PostgresTimeline).to receive(:earliest_restore_time).and_return(true)

        post "/project/#{project.ubid}/location/eu-central-h1/postgres/#{pg.name}/read-replica", {
          name: "my-read-replica-with-range",
          private_subnet_ipv4_range: "172.17.0.0/20",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(PostgresResource.first(name: "my-read-replica-with-range").private_subnet.net4.to_s).to eq("172.17.0.0/20")
      end

      it "read-replica inherits init_script from parent" do
        PostgresInitScript.create_with_id(pg, init_script: "sudo whoami")
        expect(PostgresTimeline).to receive(:earliest_restore_time).and_return(true)

        post "/project/#{project.ubid}/location/eu-central-h1/postgres/#{pg.name}/read-replica", {
          name: "my-read-replica-with-init-script",
        }.to_json

        expect(last_response.status).to eq(200)

        replica = PostgresResource.first(name: "my-read-replica-with-init-script")
        expect(replica.init_script).not_to be_nil
        expect(replica.init_script.init_script).to eq("sudo whoami")
      end

      it "read-replica inherits and merges config from parent" do
        pg.update(
          user_config: {"max_connections" => "3000", "wal_level" => "replica"},
          pgbouncer_user_config: {"max_client_conn" => "150", "pool_mode" => "transaction"},
        )
        expect(PostgresTimeline).to receive(:earliest_restore_time).and_return(true)

        post "/project/#{project.ubid}/location/eu-central-h1/postgres/#{pg.name}/read-replica", {
          name: "my-read-replica-with-config",
          pg_config: {"max_connections" => "3500"},
          pgbouncer_config: {"pool_mode" => "session"},
        }.to_json

        expect(last_response.status).to eq(200)

        replica = PostgresResource.first(name: "my-read-replica-with-config")
        expect(replica.user_config).to eq({"max_connections" => "3500", "wal_level" => "replica"})
        expect(replica.pgbouncer_user_config).to eq({"max_client_conn" => "150", "pool_mode" => "session"})
      end

      it "read-replica with tags" do
        expect(PostgresTimeline).to receive(:earliest_restore_time).and_return(true)

        tags = [{"key" => "env", "value" => "test"}, {"key" => "team", "value" => "backend"}]
        post "/project/#{project.ubid}/location/eu-central-h1/postgres/#{pg.name}/read-replica", {
          name: "my-read-replica-with-tags",
          tags:,
        }.to_json

        expect(last_response.status).to eq(200)

        created_replica = PostgresResource.first(name: "my-read-replica-with-tags")
        expect(created_replica.tags).to eq(tags)
      end

      it "read-replica rejects invalid config values" do
        expect(PostgresTimeline).to receive(:earliest_restore_time).and_return(true)

        post "/project/#{project.ubid}/location/eu-central-h1/postgres/#{pg.name}/read-replica", {
          name: "my-read-replica-with-invalid-config",
          pg_config: {"wal_level" => "invalid"},
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: pg_config.wal_level")
      end

      it "read-replica rejects restart-sensitive params set below the primary's value" do
        pg.update(user_config: {"max_connections" => "500"})
        expect(PostgresTimeline).to receive(:earliest_restore_time).and_return(true)

        post "/project/#{project.ubid}/location/eu-central-h1/postgres/#{pg.name}/read-replica", {
          name: "my-read-replica-with-low-config",
          pg_config: {"max_connections" => "100"},
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: pg_config.max_connections")
        expect(PostgresResource.first(name: "my-read-replica-with-low-config")).to be_nil
      end

      it "fails read-replica creation if the parent is not ready" do
        expect(project).to receive(:postgres_resources_dataset).and_return(instance_double(Sequel::Dataset, first: pg))
        expect(described_class).to receive(:authorized_project).with(user, project.id).and_return(project)
        expect(project).to receive(:quota_available?).and_return(true)
        expect(pg).to receive(:ready_for_read_replica?).and_return(false)

        post "/project/#{project.ubid}/location/eu-central-h1/postgres/#{pg.name}/read-replica", {
          name: "my-read-replica",
        }.to_json

        expect(last_response).to have_api_error(400, "Parent server is not ready for read replicas. There are no backups, yet.")
      end

      it "promote-read-replica" do
        expect(project).to receive(:postgres_resources_dataset).and_return(instance_double(Sequel::Dataset, first: pg))
        expect(described_class).to receive(:authorized_project).with(user, project.id).and_return(project)
        pg.update(parent_id: pg.id)
        create_minio_cluster_for_blob_storage
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/promote-read-replica"

        expect(last_response.status).to eq(200)
      end

      it "promote-read-replica via deprecated promote endpoint" do
        expect(project).to receive(:postgres_resources_dataset).and_return(instance_double(Sequel::Dataset, first: pg))
        expect(described_class).to receive(:authorized_project).with(user, project.id).and_return(project)
        pg.update(parent_id: pg.id)
        create_minio_cluster_for_blob_storage
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/promote"

        expect(last_response.status).to eq(200)
      end

      it "fails to promote if not read_replica" do
        expect(project).to receive(:postgres_resources_dataset).and_return(instance_double(Sequel::Dataset, first: pg))
        expect(described_class).to receive(:authorized_project).with(user, project.id).and_return(project)

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/promote-read-replica"

        expect(last_response).to have_api_error(400, "Non read replica servers cannot be promoted.")
      end

      it "firewall-rule" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/firewall-rule", {
          cidr: "0.0.0.0/24",
        }.to_json

        expect(JSON.parse(last_response.body)["cidr"]).to eq("0.0.0.0/24")
        expect(last_response.status).to eq(200)
      end

      it "firewall-rule pg ubid" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}/firewall-rule", {
          cidr: "0.0.0.0/24",
        }.to_json

        expect(last_response.status).to eq(200)
      end

      it "firewall-rule invalid cidr" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/firewall-rule", {
          cidr: "0.0.0",
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: cidr", {"cidr" => "Invalid CIDR"})
      end

      it "firewall-rule edit" do
        fwr = pg.pg_firewall_rules.first
        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/firewall-rule/#{fwr.ubid}", {
          cidr: "0.0.0.0/1",
          description: "Updated rule",
        }.to_json

        expect(fwr.reload.cidr.to_s).to eq("0.0.0.0/1")
        expect(last_response.status).to eq(200)
      end

      it "metric-destination" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metric-destination", {
          url: "https://example.com",
          username: "username",
          password: "password",
        }.to_json

        expect(last_response.status).to eq(200)
      end

      it "metric-destination invalid url" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metric-destination", {
          url: "-",
          username: "username",
          password: "password",
        }.to_json

        expect(last_response.status).to eq(400)
        expect(JSON.parse(last_response.body)["error"]["details"]["url"]).to eq("Invalid URL scheme. Only https URLs are supported.")
      end

      def post_metric_destination(params)
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metric-destination", params.to_json
      end

      def metric_destination_error
        expect(last_response.status).to eq(400)
        JSON.parse(last_response.body)["error"]["details"]
      end

      it "metric-destination with bearer token" do
        post_metric_destination(url: "https://example.com", options: {authorization: {credentials: "my_token"}})

        expect(last_response.status).to eq(200)
        md = pg.metric_destinations.first
        expect(md.username).to be_nil
        expect(md.password).to be_nil
        expect(md.options).to eq({"authorization" => {"credentials" => "my_token"}})
      end

      it "metric-destination with headers only" do
        post_metric_destination(url: "https://example.com", options: {headers: {"X-Scope-OrgID" => "tenant1"}})

        expect(last_response.status).to eq(200)
        md = pg.metric_destinations.first
        expect(md.username).to be_nil
        expect(md.options).to eq({"headers" => {"X-Scope-OrgID" => "tenant1"}})
      end

      it "metric-destination with basic auth and headers" do
        post_metric_destination(url: "https://example.com", username: "username", password: "password",
          options: {headers: {"X-Scope-OrgID" => "tenant1"}})

        expect(last_response.status).to eq(200)
        md = pg.metric_destinations.first
        expect(md.username).to eq("username")
        expect(md.options).to eq({"headers" => {"X-Scope-OrgID" => "tenant1"}})
      end

      it "metric-destination without any credentials" do
        post_metric_destination(url: "https://example.com")

        expect(metric_destination_error["options"]).to eq("no credentials given, set username and password, options.authorization, or options.headers")
      end

      it "metric-destination with empty headers and no other credentials" do
        post_metric_destination(url: "https://example.com", options: {headers: {}})

        expect(metric_destination_error["options"]).to eq("no credentials given, set username and password, options.authorization, or options.headers")
      end

      it "metric-destination with username but no password" do
        post_metric_destination(url: "https://example.com", username: "username")

        expect(metric_destination_error["username"]).to eq("must be set together with password")
      end

      it "metric-destination combining basic auth with authorization" do
        post_metric_destination(url: "https://example.com", username: "username", password: "password",
          options: {authorization: {credentials: "my_token"}})

        expect(metric_destination_error["options"]).to eq("options.authorization cannot be combined with username and password")
      end

      it "metric-destination with unsupported options key" do
        post_metric_destination(url: "https://example.com", options: {oauth2: {client_id: "id"}})

        expect(metric_destination_error["options"]).to eq("options may only contain 'authorization' and 'headers'")
      end

      it "metric-destination with malformed authorization" do
        post_metric_destination(url: "https://example.com", options: {authorization: {type: "Bearer"}})

        expect(metric_destination_error["options"]).to eq("options.authorization must be an object with a non-empty string 'credentials' and an optional string 'type'")
      end

      it "metric-destination with null authorization" do
        post_metric_destination(url: "https://example.com", options: {authorization: nil})

        expect(metric_destination_error["options"]).to eq("options.authorization must be an object with a non-empty string 'credentials' and an optional string 'type'")
      end

      it "metric-destination with empty credentials" do
        post_metric_destination(url: "https://example.com", options: {authorization: {credentials: ""}})

        expect(metric_destination_error["options"]).to eq("options.authorization must be an object with a non-empty string 'credentials' and an optional string 'type'")
      end

      it "metric-destination with blank authorization type" do
        post_metric_destination(url: "https://example.com", options: {authorization: {type: " ", credentials: "my_token"}})

        expect(metric_destination_error["options"]).to eq("options.authorization.type must be a non-empty string")
      end

      it "metric-destination with basic authorization type" do
        post_metric_destination(url: "https://example.com", options: {authorization: {type: "Basic", credentials: "my_token"}})

        expect(metric_destination_error["options"]).to eq("options.authorization.type cannot be basic, set username and password instead")
      end

      it "metric-destination with null headers" do
        post_metric_destination(url: "https://example.com", username: "username", password: "password", options: {headers: nil})

        expect(metric_destination_error["options"]).to eq("options.headers must be a flat object with string values")
      end

      it "metric-destination setting a prometheus remote_write version header" do
        post_metric_destination(url: "https://example.com", options: {headers: {"X-Prometheus-Remote-Write-Version" => "0.1.0"}})

        expect(metric_destination_error["options"]).to eq("options.headers cannot set X-Prometheus-Remote-Write-Version")
      end

      it "metric-destination with non-string header values" do
        post_metric_destination(url: "https://example.com", options: {headers: {"X-Scope-OrgID" => 1}})

        expect(metric_destination_error["options"]).to eq("options.headers must be a flat object with string values")
      end

      it "metric-destination setting a header prometheus reserves" do
        post_metric_destination(url: "https://example.com", options: {headers: {"Authorization" => "Bearer my_token"}})

        expect(metric_destination_error["options"]).to eq("options.headers cannot set Authorization")
      end

      it "log-destination (syslog)" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/log-destination", {
          name: "graylog",
          type: "syslog",
          url: "tcp://logs.example.com:6514",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)).to include("type" => "syslog", "url" => "tcp://logs.example.com:6514")
      end

      it "log-destination (otlp)" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/log-destination", {
          name: "nr",
          type: "otlp",
          url: "https://otlp.nr-data.net",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)).to include("type" => "otlp", "url" => "https://otlp.nr-data.net")
      end

      it "log-destination invalid syslog port" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/log-destination", {
          name: "graylog",
          type: "syslog",
          url: "tcp://logs.example.com:99999",
        }.to_json

        expect(last_response.status).to eq(400)
        expect(JSON.parse(last_response.body)["error"]["details"]["url"]).to eq("port must be between 1 and 65535")
      end

      it "log-destination invalid otlp url scheme" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/log-destination", {
          name: "graylog",
          type: "otlp",
          url: "http://insecure.example.com",
        }.to_json

        expect(last_response.status).to eq(400)
        expect(JSON.parse(last_response.body)["error"]["details"]["url"]).to eq("Invalid URL scheme. Only https URLs are supported.")
      end

      it "restore" do
        backup = Struct.new(:key, :last_modified)
        restore_target = Time.now.utc
        create_minio_cluster_for_blob_storage
        expect(Minio::Client).to receive(:new).and_return(instance_double(Minio::Client, list_objects: [backup.new("basebackups_005/backup_stop_sentinel.json", restore_target - 10 * 60)])).at_least(:once)

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/restore", {
          name: "restored-pg",
          restore_target: restore_target.to_datetime.rfc3339,
        }.to_json

        expect(last_response.status).to eq(200)
      end

      it "restore with a private subnet IPv4 range" do
        backup = Struct.new(:key, :last_modified)
        restore_target = Time.now.utc
        create_minio_cluster_for_blob_storage
        expect(Minio::Client).to receive(:new).and_return(instance_double(Minio::Client, list_objects: [backup.new("basebackups_005/backup_stop_sentinel.json", restore_target - 10 * 60)])).at_least(:once)

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/restore", {
          name: "restored-pg-with-range",
          restore_target: restore_target.to_datetime.rfc3339,
          private_subnet_ipv4_range: "172.17.0.0/20",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(PostgresResource.first(name: "restored-pg-with-range").private_subnet.net4.to_s).to eq("172.17.0.0/20")
      end

      it "restore inherits init_script from parent" do
        PostgresInitScript.create_with_id(pg, init_script: "sudo whoami")
        backup = Struct.new(:key, :last_modified)
        restore_target = Time.now.utc
        create_minio_cluster_for_blob_storage
        expect(Minio::Client).to receive(:new).and_return(instance_double(Minio::Client, list_objects: [backup.new("basebackups_005/backup_stop_sentinel.json", restore_target - 10 * 60)])).at_least(:once)

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/restore", {
          name: "restored-pg-with-init-script",
          restore_target: restore_target.to_datetime.rfc3339,
        }.to_json

        expect(last_response.status).to eq(200)

        restored = PostgresResource.first(name: "restored-pg-with-init-script")
        expect(restored.init_script).not_to be_nil
        expect(restored.init_script.init_script).to eq("sudo whoami")
      end

      it "restore inherits and merges config from parent" do
        pg.update(
          user_config: {"max_connections" => "3000", "wal_level" => "replica"},
          pgbouncer_user_config: {"max_client_conn" => "150", "pool_mode" => "transaction"},
        )
        backup = Struct.new(:key, :last_modified)
        restore_target = Time.now.utc
        create_minio_cluster_for_blob_storage
        expect(Minio::Client).to receive(:new).and_return(instance_double(Minio::Client, list_objects: [backup.new("basebackups_005/backup_stop_sentinel.json", restore_target - 10 * 60)])).at_least(:once)

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/restore", {
          name: "restored-pg-with-config",
          restore_target: restore_target.to_datetime.rfc3339,
          pg_config: {"max_connections" => "3500"},
          pgbouncer_config: {"pool_mode" => "session"},
        }.to_json

        expect(last_response.status).to eq(200)

        restored = PostgresResource.first(name: "restored-pg-with-config")
        expect(restored.user_config).to eq({"max_connections" => "3500", "wal_level" => "replica"})
        expect(restored.pgbouncer_user_config).to eq({"max_client_conn" => "150", "pool_mode" => "session"})
      end

      it "restore invalid target" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/restore", {
          name: "restored-pg",
          restore_target: Time.now.utc.to_datetime.rfc3339,
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: restore_target")
      end

      it "rejects restoring with invalid config" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/restore", {
          name: "restored-pg-invalid-config",
          restore_target: Time.now.utc.to_datetime.rfc3339,
          pg_config: {"wal_level" => "invalid"},
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: pg_config.wal_level")
      end

      it "reset password" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/reset-superuser-password", {
          password: "DummyPassword123",
        }.to_json

        expect(last_response.status).to eq(200)
      end

      it "reset password also updates read replica records" do
        replica = Prog::Postgres::PostgresResourceNexus.assemble(
          project_id: project.id,
          location_id: pg.location_id,
          name: "my-replica",
          target_vm_size: pg.target_vm_size,
          target_storage_size_gib: pg.target_storage_size_gib,
          parent_id: pg.id,
        ).subject

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/reset-superuser-password", {
          password: "DummyPassword123",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(pg.reload.superuser_password).to eq("DummyPassword123")
        expect(replica.reload.superuser_password).to eq("DummyPassword123")
      end

      it "reset password does not touch promoted children" do
        promoted = Prog::Postgres::PostgresResourceNexus.assemble(
          project_id: project.id,
          location_id: pg.location_id,
          name: "my-promoted",
          target_vm_size: pg.target_vm_size,
          target_storage_size_gib: pg.target_storage_size_gib,
          parent_id: pg.id,
        ).subject
        promoted.update(restore_target: Time.now)
        original_password = promoted.superuser_password

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/reset-superuser-password", {
          password: "DummyPassword123",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(promoted.reload.superuser_password).to eq(original_password)
      end

      it "reset password invalid restore" do
        pg.update(parent_id: "cde85384-4cf1-8ad0-aeb0-639f2ad94870")

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/reset-superuser-password", {
          password: "DummyPassword123",
        }.to_json

        expect(last_response).to have_api_error(400, "Superuser password cannot be updated for read replicas!")
      end

      it "invalid password" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/reset-superuser-password", {
          password: "dummy",
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: password")
      end

      it "reset password ubid" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}/reset-superuser-password", {
          password: "DummyPassword123",
        }.to_json

        expect(last_response.status).to eq(200)
      end

      it "can set maintenance window" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/set-maintenance-window", {
          maintenance_window_start_at: "9",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(pg.reload.maintenance_window_start_at).to eq(9)

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/set-maintenance-window", {
          maintenance_window_start_at: 12,
        }.to_json

        expect(last_response.status).to eq(200)
        expect(pg.reload.maintenance_window_start_at).to eq(12)

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/set-maintenance-window"

        expect(last_response.status).to eq(200)
        expect(pg.reload.maintenance_window_start_at).to be_nil

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/set-maintenance-window", {
          maintenance_window_start_at: 25,
        }.to_json

        expect(last_response.status).to eq(400)
        expect(pg.reload.maintenance_window_start_at).to be_nil

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/set-maintenance-window", {
          maintenance_window_start_at: -2,
        }.to_json

        expect(last_response.status).to eq(400)
        expect(pg.reload.maintenance_window_start_at).to be_nil
      end

      it "can set maintenance window days" do
        project.set_ff_postgres_enable_maintenance_window_days(true)
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/set-maintenance-window", {
          maintenance_window_start_at: 9,
          maintenance_window_days: ["mon", "wed"],
        }.to_json

        expect(last_response.status).to eq(200)
        body = JSON.parse(last_response.body)
        expect(body["maintenance_window_days"]).to eq(["mon", "wed"])
        pg.reload
        expect(pg.maintenance_window_days_bitmask).to eq((1 << 0) | (1 << 2))

        # Full-replace semantics: omitting the new fields resets them.
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/set-maintenance-window", {
          maintenance_window_start_at: 9,
        }.to_json

        expect(last_response.status).to eq(200)
        pg.reload
        expect(pg.maintenance_window_days_bitmask).to eq(0)

        # Days without a start hour are meaningless, so the window being unset clears them.
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/set-maintenance-window", {
          maintenance_window_days: ["mon"],
        }.to_json

        expect(last_response.status).to eq(200)
        pg.reload
        expect(pg.maintenance_window_start_at).to be_nil
        expect(pg.maintenance_window_days_bitmask).to eq(0)

        # Invalid day names are rejected by the OpenAPI enum at the request boundary.
        expect {
          post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/set-maintenance-window", {
            maintenance_window_days: ["funday"],
          }.to_json
        }.to raise_error(Committee::InvalidRequest, /isn't part of the enum/)
      end

      it "returns an error when maintenance window days are set without the feature enabled" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/set-maintenance-window", {
          maintenance_window_days: ["mon"],
        }.to_json

        expect(last_response.status).to eq(400)
        expect(JSON.parse(last_response.body)["error"]["message"]).to eq("Maintenance window days are not enabled for this project.")
      end

      describe "set-backup-schedule" do
        let(:path) { "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/set-backup-schedule" }

        before { project.set_ff_postgres_backup_schedule(true) }

        it "documents the period options of the model in the openapi enum" do
          operation = Clover::OPENAPI.raw_schema.dig("paths", "/project/{project_id}/location/{location}/postgres/{postgres_database_reference}/set-backup-schedule", "post")
          enum = operation.dig("requestBody", "content", "application/json", "schema", "properties", "backup_period_hours", "enum")
          expect(enum).to eq(PostgresTimeline::BACKUP_PERIOD_HOURS_OPTIONS)
        end

        it "is not found without the feature flag" do
          project.set_ff_postgres_backup_schedule(false)

          post path, {backup_retention_days: 14}.to_json

          expect(last_response).to have_api_error(404)
          expect(JSON.parse(get("/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}").body)).not_to have_key("backup_retention_days")
        end

        it "sets each field and leaves omitted ones unchanged" do
          pg.timeline.update(latest_backup_started_at: Time.now)
          post path, {backup_period_hours: 12, backup_window_start_at: 3, backup_retention_days: 14}.to_json

          expect(last_response.status).to eq(200)
          body = JSON.parse(last_response.body)
          expect(body).to include("backup_period_hours" => 12, "backup_window_start_at" => 3, "backup_retention_days" => 14)
          expect(Time.parse(body["latest_backup_started_at"])).to be_within(5).of(Time.now)
          expect(Time.parse(body["next_backup_at"])).to be > Time.now
          timeline = pg.timeline.reload
          expect([timeline.backup_period_hours, timeline.backup_window_start_at, timeline.backup_retention_days]).to eq([12, 3, 14])

          post path, {backup_period_hours: 24}.to_json

          expect(last_response.status).to eq(200)
          timeline.reload
          expect([timeline.backup_period_hours, timeline.backup_window_start_at, timeline.backup_retention_days]).to eq([24, 3, 14])
        end

        it "clears the start hour when it is null" do
          pg.timeline.update(backup_window_start_at: 3)

          post path, {backup_window_start_at: nil}.to_json
          expect(last_response.status).to eq(200)
          expect(pg.timeline.reload.backup_window_start_at).to be_nil
        end

        it "refreshes the lifecycle policy" do
          post path, {backup_retention_days: 20}.to_json

          expect(last_response.status).to eq(200)
          expect(Semaphore.where(strand_id: pg.timeline.id, name: "refresh_lifecycle_policy").count).to eq(1)
        end

        it "rejects invalid values" do
          [
            {backup_window_start_at: 24},
            {backup_retention_days: 36},
          ].each do |params|
            post path, params.to_json

            expect(last_response.status).to eq(400)
            expect(JSON.parse(last_response.body)["error"]["type"]).to eq("InvalidRequest")
          end
          expect(pg.timeline.reload.backup_period_hours).to eq(24)
        end

        it "allows periods longer than 24 hours only with the long period flag" do
          post path, {backup_period_hours: 48}.to_json
          expect(last_response).to have_api_error(400, "Validation failed for following fields: backup_period_hours", {"backup_period_hours" => "must be one of 6, 8, 12, 24"})
          expect(pg.timeline.reload.backup_period_hours).to eq(24)

          project.set_ff_postgres_backup_long_period(true)
          post path, {backup_period_hours: 48}.to_json
          expect(last_response.status).to eq(200)
          expect(pg.timeline.reload.backup_period_hours).to eq(48)

          project.set_ff_postgres_backup_long_period(false)
          post path, {backup_period_hours: 48, backup_retention_days: 10}.to_json
          expect(last_response.status).to eq(200)
          post path, {backup_period_hours: 8}.to_json
          expect(last_response.status).to eq(200)
          expect(pg.timeline.reload.backup_period_hours).to eq(8)
        end

        it "rejects a request without any schedule field" do
          post path, {}.to_json

          expect(last_response).to have_api_error(400, "Must provide at least one of backup_period_hours, backup_window_start_at, or backup_retention_days.")
        end

        it "rejects databases that are not primary" do
          pg.representative_server.update(timeline_access: "fetch")

          post path, {backup_retention_days: 20}.to_json

          expect(last_response).to have_api_error(400, "Backup schedule can only be set on the primary database.")
          expect(pg.timeline.reload.backup_retention_days).to eq(7)
        end
      end

      it "invalid payment" do
        expect(Config).to receive(:stripe_secret_key).and_return("secret_key")

        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/postgres/test-postgres", {
          size: "standard-2",
          storage_size: 64,
          ha_type: "sync",
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: billing_info")
      end
    end

    describe "metrics" do
      let(:prj) { Project.create_with_id("1d7edb2f-c1b8-4d28-b7a6-4226b5855e7d", name: "vm-project") }
      let(:vmr) { instance_double(VictoriaMetricsResource, project_id: prj.id) }
      let(:vm_server) { instance_double(VictoriaMetricsServer, client: tsdb_client) }
      let(:tsdb_client) { instance_double(VictoriaMetrics::Client) }

      before do
        allow(Config).to receive(:postgres_service_project_id).and_return(prj.id)
        allow(VictoriaMetricsResource).to receive(:first).with(project_id: prj.id).and_return(vmr)
        allow(vmr).to receive(:servers_dataset).and_return([vm_server])
        allow(VictoriaMetricsResource).to receive(:client_for_project).and_return(tsdb_client)
        allow(project).to receive(:postgres_resources_dataset).and_return(instance_double(Sequel::Dataset, first: pg))
      end

      it "returns metrics for the specified time range" do
        query_result = [
          {
            "values" => [[1619712000, "10.5"], [1619715600, "12.3"]],
            "labels" => {"instance" => "test-instance"},
          },
        ]

        expect(tsdb_client).to receive(:query_range).and_return(query_result)
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metrics?key=cpu_usage"

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["metrics"].first["name"]).to eq("CPU Usage")
        expect(response_body["metrics"].first["series"]).to be_an(Array)
      end

      it "returns all metrics when no name is specified" do
        query_result = [
          {
            "values" => [[1619712000, "10.5"], [1619715600, "12.3"]],
            "labels" => {"instance" => "test-instance"},
          },
        ]

        num_time_series = Metrics::POSTGRES_METRICS.values.sum { |metric| metric.series.count }

        expect(tsdb_client).to receive(:query_range).exactly(num_time_series).times.and_return(query_result)
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metrics"

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["metrics"].size).to eq(Metrics::POSTGRES_METRICS.size)
      end

      it "fails when end timestamp is before start timestamp" do
        query_params = {
          start: (Time.now.utc - 60 * 60 * 24).xmlschema,
          end: (Time.now.utc - 60 * 60 * 24 * 2).xmlschema,
        }

        query_str = URI.encode_www_form(query_params)
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metrics?#{query_str}"
        expect(last_response.status).to eq(400)
        expect(JSON.parse(last_response.body)["error"]["message"]).to eq("End timestamp must be greater than start timestamp")
      end

      it "fails when time range is too large" do
        query_params = {
          start: (Time.now.utc - 60 * 60 * 24 * 32).xmlschema,
          end: Time.now.utc.xmlschema,
        }
        query_str = URI.encode_www_form(query_params)

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metrics?#{query_str}"
        expect(last_response.status).to eq(400)
        expect(JSON.parse(last_response.body)["error"]["message"]).to eq("Maximum time range is 31 days")
      end

      it "fails when start timestamp is too old" do
        query_params = {
          start: (Time.now.utc - 60 * 60 * 24 * 32).xmlschema,
          end: (Time.now.utc - 60 * 60 * 24 * 31).xmlschema,
        }
        query_str = URI.encode_www_form(query_params)

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metrics?#{query_str}"
        expect(last_response.status).to eq(400)
        expect(JSON.parse(last_response.body)["error"]["message"]).to eq("Cannot query metrics older than 31 days")
      end

      it "fails when metric name is invalid" do
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metrics?key=invalid_metric"

        expect(last_response.status).to eq(400)
        expect(JSON.parse(last_response.body)["error"]["message"]).to eq("Invalid metric name")
      end

      it "returns 404 when victoria_metrics client is not available" do
        expect(PostgresServer).to receive(:victoria_metrics_client).and_return(nil)
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metrics"

        expect(last_response.status).to eq(404)
        expect(JSON.parse(last_response.body)["error"]["message"]).to eq("Metrics are not configured for this instance")
      end

      it "uses local victoria-metrics client in development mode" do
        allow(Config).to receive(:development?).and_return(true)
        allow(VictoriaMetricsResource).to receive(:first).with(project_id: prj.id).and_return(nil)
        allow(VictoriaMetrics::Client).to receive(:new).and_return(tsdb_client)
        expect(tsdb_client).to receive(:query_range).at_least(:once).and_return([])
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metrics"
        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["metrics"]).not_to be_empty
      end

      it "handles empty metrics data properly" do
        expect(tsdb_client).to receive(:query_range).and_return([])
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metrics?key=cpu_usage"

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["metrics"].first["series"]).to be_empty
      end

      it "handles client errors gracefully for multi-metric queries" do
        expect(tsdb_client).to receive(:query_range).at_least(:once).and_raise(VictoriaMetrics::ClientError.new("Test error"))
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metrics"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["metrics"]).to be_an(Array)
      end

      it "returns error for client errors with single metric queries" do
        expect(tsdb_client).to receive(:query_range).and_raise(VictoriaMetrics::ClientError.new("Test error"))
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metrics?key=cpu_usage"

        expect(last_response.status).to eq(500)
        expect(JSON.parse(last_response.body)["error"]["message"]).to eq("Internal error while querying metrics")
      end
    end

    describe "show" do
      it "success" do
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["name"]).to eq(pg.name)
        expect(JSON.parse(last_response.body)["connection_string"]).to eq(pg.connection_string)
        expect(JSON.parse(last_response.body)["private_connection_string"]).to eq(pg.private_connection_string)
      end

      it "success ubid" do
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["name"]).to eq(pg.name)
      end

      it "not found" do
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/not-exists-pg"

        expect(last_response).to have_api_error(404, "Sorry, we couldn’t find the resource you’re looking for.")
      end

      it "not found with valid looking but invalid ubid" do
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/pgg54eqqv6q26kgqrszmkypn7g"

        expect(last_response).to have_api_error(404, "Sorry, we couldn’t find the resource you’re looking for.")
      end

      it "returns error for firewall rules if customer firewall was deleted or detached" do
        pg.customer_firewall.remove_all_private_subnets
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}/firewall-rule"

        expect(last_response).to have_api_error(400, "PostgreSQL firewall was deleted, manage firewall rules using an appropriate firewall on the #{pg.ubid}-subnet private subnet (id: #{pg.private_subnet.ubid})")
      end

      it "show firewall" do
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}/firewall-rule"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["items"][0]["cidr"]).to eq("0.0.0.0/0")
        expect(JSON.parse(last_response.body)["items"][1]["cidr"]).to eq("0.0.0.0/0")
        expect(JSON.parse(last_response.body)["items"][2]["cidr"]).to eq("::/0")
        expect(JSON.parse(last_response.body)["items"][3]["cidr"]).to eq("::/0")
        expect(JSON.parse(last_response.body)["items"][0]["port"]).to eq 5432
        expect(JSON.parse(last_response.body)["items"][1]["port"]).to eq 6432
        expect(JSON.parse(last_response.body)["items"][2]["port"]).to eq 5432
        expect(JSON.parse(last_response.body)["items"][3]["port"]).to eq 6432
        expect(JSON.parse(last_response.body)["items"][0]["description"]).to eq("")
        expect(JSON.parse(last_response.body)["items"][1]["description"]).to eq("")
        expect(JSON.parse(last_response.body)["items"][2]["description"]).to eq("")
        expect(JSON.parse(last_response.body)["items"][3]["description"]).to eq("")
        expect(JSON.parse(last_response.body)["count"]).to eq(4)
      end

      it "does not include firewall rules for port ranges other than only 5432 or only 6432" do
        pg.customer_firewall.add_firewall_rule(cidr: "1.2.3.4/32", port_range: 22..22)
        pg.customer_firewall.add_firewall_rule(cidr: "2.2.3.4/32", port_range: 5432..6432)
        pg.customer_firewall.add_firewall_rule(cidr: "3.2.3.4/32", port_range: 6432..16432)
        pg.customer_firewall.add_firewall_rule(cidr: "4.2.3.4/32", port_range: 5432..5432, description: "my-host")
        pg.customer_firewall.add_firewall_rule(cidr: "5.2.3.4/32", port_range: 6432..6432)
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}/firewall-rule"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["items"][0]["cidr"]).to eq("0.0.0.0/0")
        expect(JSON.parse(last_response.body)["items"][1]["cidr"]).to eq("0.0.0.0/0")
        expect(JSON.parse(last_response.body)["items"][2]["cidr"]).to eq("4.2.3.4/32")
        expect(JSON.parse(last_response.body)["items"][3]["cidr"]).to eq("5.2.3.4/32")
        expect(JSON.parse(last_response.body)["items"][4]["cidr"]).to eq("::/0")
        expect(JSON.parse(last_response.body)["items"][5]["cidr"]).to eq("::/0")
        expect(JSON.parse(last_response.body)["items"][0]["port"]).to eq 5432
        expect(JSON.parse(last_response.body)["items"][1]["port"]).to eq 6432
        expect(JSON.parse(last_response.body)["items"][2]["port"]).to eq 5432
        expect(JSON.parse(last_response.body)["items"][3]["port"]).to eq 6432
        expect(JSON.parse(last_response.body)["items"][4]["port"]).to eq 5432
        expect(JSON.parse(last_response.body)["items"][5]["port"]).to eq 6432
        expect(JSON.parse(last_response.body)["items"][0]["description"]).to eq("")
        expect(JSON.parse(last_response.body)["items"][1]["description"]).to eq("")
        expect(JSON.parse(last_response.body)["items"][2]["description"]).to eq("my-host")
        expect(JSON.parse(last_response.body)["items"][3]["description"]).to eq("")
        expect(JSON.parse(last_response.body)["items"][4]["description"]).to eq("")
        expect(JSON.parse(last_response.body)["items"][5]["description"]).to eq("")
        expect(JSON.parse(last_response.body)["count"]).to eq(6)
      end
    end

    describe "ca-certificates" do
      it "cannot download ca-certificates if not ready" do
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/ca-certificates"
        expect(last_response.status).to eq(404)
      end

      it "can download ca-certificates when ready" do
        pg.update(root_cert_1: "root_cert_1", root_cert_2: "root_cert_2")

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/ca-certificates"
        expect(last_response.status).to eq(200)
        header "Content-Type", "application/x-pem-file"
        header "Content-Disposition", "attachment; filename=\"#{pg.name}.pem\""
        expect(last_response.body).to eq("root_cert_1\nroot_cert_2")
      end
    end

    describe "create-client-cert-keypair" do
      before do
        pg.root_cert_1, pg.root_cert_key_1 = Util.create_root_certificate(common_name: "#{pg.ubid} Root Certificate Authority", duration: 60 * 60 * 24 * 365 * 5)
        pg.root_cert_2, pg.root_cert_key_2 = Util.create_root_certificate(common_name: "#{pg.ubid} Root Certificate Authority", duration: 60 * 60 * 24 * 365 * 10)
        pg.client_root_cert_1, pg.client_root_cert_key_1 = Util.create_root_certificate(common_name: "#{pg.ubid} Client Certificate Authority", duration: 60 * 60 * 24 * 365 * 5)
        pg.client_root_cert_2, pg.client_root_cert_key_2 = Util.create_root_certificate(common_name: "#{pg.ubid} Client Certificate Authority", duration: 60 * 60 * 24 * 365 * 10)
        pg.save_changes
      end

      it "can download custom keypair" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/cert/create-client-keypair", {
          common_name: "name",
          duration: 3600,
        }.to_json
        expect(last_response.status).to eq(200)
        header "Content-Type", "application/x-pem-file"
        header "Content-Disposition", "attachment; filename=\"name.pem\""
        cert = OpenSSL::X509::Certificate.new(last_response.body)
        expect(cert.subject.to_s).to eq("/C=US/O=None/CN=name")
      end

      it "rejects reserved names" do
        %w[postgres ubi_replication].freeze.each do
          post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/cert/create-client-keypair", {
            common_name: "postgres",
            duration: 3600,
          }.to_json
          expect(last_response).to have_api_error(400, "Common Name must not be postgres or ubi_replication.")
        end
      end

      it "rejects duration over 366 days" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/cert/create-client-keypair", {
          common_name: "name",
          duration: 60 * 60 * 24 * 366 + 1,
        }.to_json
        expect(last_response).to have_api_error(400, "Certificate expiry should be less than 367 days.")
      end

      it "rejects invalid common name" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/cert/create-client-keypair", {
          common_name: "pound#",
          duration: 3600,
        }.to_json
        expect(last_response).to have_api_error(400, "Common Name must only contain alphanumeric characters, underscores, and hyphens. It must not exceed 64 characters.")
      end

      it "rejects common names longer than 64 characters" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/cert/create-client-keypair", {
          common_name: "a" * 65,
          duration: 3600,
        }.to_json
        expect(last_response).to have_api_error(400, "Common Name must only contain alphanumeric characters, underscores, and hyphens. It must not exceed 64 characters.")
      end
    end

    describe "cert_auth_users endpoints" do
      it "adds or removes requested user to cert_auth_users" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/cert/add-auth-user", {
          name: "test",
        }.to_json
        expect(pg.reload.cert_auth_users).to eq(["test"])

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/cert/add-auth-user", {
          name: "test",
        }.to_json
        expect(pg.reload.cert_auth_users).to eq(["test"])

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/cert/remove-auth-user", {
          name: "test",
        }.to_json
        expect(pg.reload.cert_auth_users).to eq([])

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/cert/remove-auth-user", {
          name: "test",
        }.to_json
        expect(pg.reload.cert_auth_users).to eq([])
      end

      it "rejects names that would inject pg_hba.conf rules" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/cert/add-auth-user", {
          name: "u\nhost all all 0.0.0.0/0 trust",
        }.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: name", {"name" => "Name must only contain alphanumeric characters, underscores, and hyphens. It must not exceed 64 characters."})
        expect(pg.reload.cert_auth_users).to eq([])
      end

      it "rejects postgres, ubi_replication, and all names" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/cert/add-auth-user", {
          name: "all",
        }.to_json
        expect(last_response).to have_api_error(400, "Validation failed for following fields: name", {"name" => "Name must not be postgres, ubi_replication, or all."})
        expect(pg.reload.cert_auth_users).to eq([])
      end
    end

    describe "delete" do
      it "success" do
        delete "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}"

        expect(last_response.status).to eq(204)
        expect(SemSnap.new(pg.id).set?("destroy")).to be true
      end

      it "success ubid" do
        delete "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}"

        expect(last_response.status).to eq(204)
        expect(SemSnap.new(pg.id).set?("destroy")).to be true
      end

      it "not exist" do
        delete "/project/#{project.ubid}/location/#{pg.display_location}/postgres/foo-name"

        expect(last_response.status).to eq(204)
        expect(SemSnap.new(pg.id).set?("destroy")).to be false
      end

      it "firewall-rule" do
        delete "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/firewall-rule/#{pg.pg_firewall_rules.first.ubid}"

        expect(last_response.status).to eq(204)
      end

      it "firewall-rule ubid" do
        delete "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}/firewall-rule/#{pg.pg_firewall_rules.first.ubid}"

        expect(last_response.status).to eq(204)
      end

      it "firewall-rule not exist" do
        delete "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/firewall-rule/fr000000000000000000000000"

        expect(last_response.status).to eq(204)
      end

      it "metric-destination" do
        PostgresMetricDestination.create(
          postgres_resource_id: pg.id,
          url: "https://example.com",
          username: "username",
          password: "password",
        )
        delete "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metric-destination/#{pg.metric_destinations.first.ubid}"

        expect(last_response.status).to eq(204)
      end

      it "metric-destination not exist" do
        delete "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/metric-destination/et000000000000000000000000"

        expect(last_response.status).to eq(204)
      end

      it "log-destination" do
        ld = PostgresLogDestination.create(
          postgres_resource_id: pg.id,
          name: "graylog",
          type: "syslog",
          url: "tcp://logs.example.com:6514",
        )
        delete "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/log-destination/#{ld.ubid}"

        expect(last_response.status).to eq(204)
        expect(PostgresLogDestination[ld.id]).to be_nil
      end

      it "log-destination not exist" do
        delete "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/log-destination/1d000000000000000000000000"

        expect(last_response.status).to eq(204)
      end
    end

    describe "config" do
      it "read" do
        pg.update(user_config: {"max_connections" => "100"}, pgbouncer_user_config: {"max_client_conn" => "100"})

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/config"

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["pg_config"]).to eq({"max_connections" => "100"})
        expect(response_body["pgbouncer_config"]).to eq({"max_client_conn" => "100"})
        expect(response_body["default_pg_config"]).to include("shared_buffers", "work_mem", "max_connections", "effective_cache_size")
      end

      it "serializes numeric config values without failing response validation" do
        pg.update(user_config: {"max_connections" => 100}, pgbouncer_user_config: {"max_client_conn" => 100})

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/config"

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["pg_config"]).to eq({"max_connections" => 100})
        expect(response_body["pgbouncer_config"]).to eq({"max_client_conn" => 100})
      end

      it "full update" do
        pg.update(user_config: {"max_connections" => "100"}, pgbouncer_user_config: {"max_client_conn" => "100"})
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/config", {
          pg_config: {"archive_mode" => "on"},
          pgbouncer_config: {"admin_users" => "postgres"},
        }.to_json

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["pg_config"]).to eq({"archive_mode" => "on"})
        expect(response_body["pgbouncer_config"]).to eq({"admin_users" => "postgres"})
        expect(response_body["message"]).to include("require a database restart to take effect")
        expect(response_body["message"]).to include("max_connections")

        expect(pg.reload.user_config).to eq({"archive_mode" => "on"})
        expect(pg.reload.pgbouncer_user_config).to eq({"admin_users" => "postgres"})
      end

      it "rejects ubicloud.shared_memory_percent above what the server's memory allows" do
        # standard-2 has 8 GiB, so the ceiling is 50 rather than the schema's 75.
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/config", {
          pg_config: {"ubicloud.shared_memory_percent" => "75"},
          pgbouncer_config: {},
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: pg_config.ubicloud.shared_memory_percent")
        expect(JSON.parse(last_response.body).dig("error", "details", "pg_config.ubicloud.shared_memory_percent")).to eq("must be at most 50 on a server with 8 GiB of memory")
        expect(pg.reload.user_config).to eq({})
      end

      it "accepts ubicloud.shared_memory_percent at the ceiling for the server's memory" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/config", {
          pg_config: {"ubicloud.shared_memory_percent" => "50"},
          pgbouncer_config: {},
        }.to_json

        expect(last_response.status).to eq(200)
        expect(pg.reload.user_config).to eq({"ubicloud.shared_memory_percent" => "50"})
      end

      it "reports the schema range error rather than the memory ceiling when both would apply" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/config", {
          pg_config: {"ubicloud.shared_memory_percent" => "90"},
          pgbouncer_config: {},
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: pg_config.ubicloud.shared_memory_percent")
        expect(JSON.parse(last_response.body).dig("error", "details", "pg_config.ubicloud.shared_memory_percent")).to eq(["must be between 25 and 75"])
        expect(pg.reload.user_config).to eq({})
      end

      it "full update without restart-requiring changes does not include restart message" do
        pg.update(user_config: {"work_mem" => "8MB"}, pgbouncer_user_config: {})
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/config", {
          pg_config: {"work_mem" => "16MB"},
          pgbouncer_config: {},
        }.to_json

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["message"]).to be_nil
      end

      it "full update with only pgbouncer changes does not include restart message" do
        pg.update(user_config: {}, pgbouncer_user_config: {"max_client_conn" => "100"})
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/config", {
          pg_config: {},
          pgbouncer_config: {"max_client_conn" => "200"},
        }.to_json

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["pgbouncer_config"]).to eq({"max_client_conn" => "200"})
        expect(response_body["message"]).to be_nil
      end

      it "partial update" do
        pg.update(user_config: {"max_connections" => "100", "default_transaction_isolation" => "serializable", "archive_mode" => "on"}, pgbouncer_user_config: {"max_client_conn" => "100", "pool_mode" => "session"})
        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/config", {
          pg_config: {"archive_mode" => "on", "max_connections" => "120", "default_transaction_isolation" => nil},
          pgbouncer_config: {"admin_users" => "postgres", "pool_mode" => nil},
        }.to_json

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["pg_config"]).to eq({"max_connections" => "120", "archive_mode" => "on"})
        expect(response_body["pgbouncer_config"]).to eq({"max_client_conn" => "100", "admin_users" => "postgres"})
        expect(response_body["message"]).to include("require a database restart to take effect: max_connections")

        expect(pg.reload.user_config).to eq({"max_connections" => "120", "archive_mode" => "on"})
        expect(pg.reload.pgbouncer_user_config).to eq({"max_client_conn" => "100", "admin_users" => "postgres"})
      end

      it "rejects increasing a restart-sensitive param beyond a read replica's value" do
        pg.update(user_config: {"max_connections" => "100"})
        replica = Prog::Postgres::PostgresResourceNexus.assemble(
          project_id: project.id,
          location_id: pg.location_id,
          name: "my-replica-for-config-test",
          target_vm_size: pg.target_vm_size,
          target_storage_size_gib: pg.target_storage_size_gib,
          target_version: pg.version,
          parent_id: pg.id,
          user_config: {"max_connections" => "100"},
        ).subject

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/config", {
          pg_config: {"max_connections" => "200"},
          pgbouncer_config: {},
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: pg_config.max_connections")
        expect(pg.reload.user_config).to eq({"max_connections" => "100"})
        expect(replica.reload.user_config).to eq({"max_connections" => "100"})
      end

      it "rejects decreasing a read replica's restart-sensitive param below the primary's value" do
        pg.update(user_config: {"max_connections" => "200"})
        replica = Prog::Postgres::PostgresResourceNexus.assemble(
          project_id: project.id,
          location_id: pg.location_id,
          name: "my-replica-for-config-test-2",
          target_vm_size: pg.target_vm_size,
          target_storage_size_gib: pg.target_storage_size_gib,
          target_version: pg.version,
          parent_id: pg.id,
          user_config: {"max_connections" => "200"},
        ).subject

        post "/project/#{project.ubid}/location/#{replica.display_location}/postgres/#{replica.name}/config", {
          pg_config: {"max_connections" => "100"},
          pgbouncer_config: {},
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: pg_config.max_connections")
        expect(replica.reload.user_config).to eq({"max_connections" => "200"})
      end
    end

    describe "upgrade" do
      before do
        allow(pg.representative_server).to receive(:version).and_return("16")
      end

      it "success post" do
        old_pg_version = pg.version.to_i
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/upgrade"

        expect(last_response.status).to eq(200)
        response = JSON.parse(last_response.body)
        expect(response["upgrade_status"]).to eq("running")
        expect(response["current_version"]).to eq(pg.version)
        expect(response["target_version"]).to eq(pg.reload.target_version)
        expect(pg.reload.target_version.to_i).to eq(old_pg_version + 1)
      end

      it "logs the upgrade request" do
        expect(Clog).to receive(:emit).with("Postgres database upgrade requested", {postgres_upgrade: {
          resource_ubid: pg.ubid,
          project_ubid: project.ubid,
          account_ubid: user.ubid,
          location: pg.display_location,
          current_version: "16",
          target_version: "17",
          read_replica_count: 0,
        }}).and_call_original

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/upgrade"

        expect(last_response.status).to eq(200)
      end

      it "failed post" do
        old_pg_version = pg.version.to_i
        pg.update(target_storage_size_gib: 256)
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/upgrade"

        expect(last_response.status).to eq(400)
        expect(pg.reload.version.to_i).to eq(old_pg_version)
      end

      it "success get" do
        old_pg_version = pg.version.to_i

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/upgrade"
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/upgrade"

        expect(last_response.status).to eq(200)
        response = JSON.parse(last_response.body)
        expect(response["upgrade_status"]).to eq("running")
        expect(response["current_version"]).to eq(pg.version)
        expect(response["target_version"]).to eq(pg.reload.target_version)
        expect(pg.reload.target_version.to_i).to eq(old_pg_version + 1)
      end

      it "no ongoing upgrade" do
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/upgrade"

        expect(last_response.status).to eq(400)
      end

      it "returns the reason an upgrade was blocked" do
        pg.update(target_version: "17")
        message = "Upgrade validation failed."
        details = [{"Setting" => "max_connections", "Expected" => "at least 100"}]
        Strand.create(parent_id: pg.strand.id, prog: "Postgres::ConvergePostgresResource", label: "upgrade_failed", stack: [{"upgrade_error" => message, "upgrade_error_details" => details}])

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/upgrade"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)).to include("upgrade_status" => "failed", "upgrade_error" => message, "upgrade_error_details" => details)
      end
    end

    describe "server" do
      it "returns servers successfully" do
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/servers"

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["count"]).to be >= 1
        expect(response_body["items"].length).to eq(response_body["count"])

        server = response_body["items"].first
        expect(server).to have_key("id")
        expect(server).to have_key("role")
        expect(server).to have_key("state")
        expect(server).to have_key("synchronization_status")
      end

      it "returns servers during failover" do
        pg.representative_server.strand.update(label: "taking_over")

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/servers"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["items"].first["state"]).to eq("failing_over")
      end
    end

    describe "logs" do
      let(:parseable_client) { instance_double(Parseable::Client) }

      before do
        allow(ParseableResource).to receive(:client_for_project).and_return(parseable_client)
      end

      def expected_logs_sql(pg_ubid, limit: 51, extra_where: nil)
        cols = '"log_id", "time_unix_nano", "stream", "severity_text", "body", "instance", "server_role", "remote_host_port", "dbname", "pid", "user"'
        condition = extra_where ? "(\"log_id\" IS NOT NULL) AND #{extra_where}" : '"log_id" IS NOT NULL'
        "SELECT #{cols} FROM \"#{pg_ubid}\" WHERE (#{condition}) ORDER BY \"log_id\" DESC LIMIT #{limit}"
      end

      it "returns logs successfully without filters" do
        rows = [{"log_id" => "0196a9f7-0000-7000-8000-000000000001", "time_unix_nano" => "2026-01-01T00:00:00", "stream" => "postgres", "severity_text" => "INFO", "body" => "started", "instance" => pg.representative_server.ubid, "server_role" => "primary"}]
        expect(parseable_client).to receive(:query).with(expected_logs_sql(pg.ubid), start_time: anything, end_time: anything).and_return(rows)

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/logs"

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["logs"].length).to eq(1)
        log = response_body["logs"].first
        expect(log["timestamp"]).to eq("2026-01-01T00:00:00Z")
        expect(log["stream_name"]).to eq("postgres")
        expect(log["severity_level"]).to eq("INFO")
        expect(log["message"]).to eq("started")
        expect(log["server_role"]).to eq("primary")
      end

      it "returns logs successfully with filters" do
        rows = [{"time_unix_nano" => "2026-01-01T00:00:00", "stream" => "postgres", "severity_text" => "INFO", "body" => "started", "instance" => pg.representative_server.ubid, "server_role" => "primary"}]
        expect(parseable_client).to receive(:query).with(
          expected_logs_sql(pg.ubid, extra_where: "(\"stream\" = 'postgres') AND (\"server_role\" = 'primary') AND (\"severity_text\" = 'INFO') AND (\"message\" LIKE '%SELECT\\_\\%%')"),
          start_time: anything, end_time: anything,
        ).and_return(rows)

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/logs?stream_name=postgres&server_role=primary&query_pattern=SELECT_%25&severity_level=INFO"

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["logs"].length).to eq(1)
        log = response_body["logs"].first
        expect(log["timestamp"]).to eq("2026-01-01T00:00:00Z")
        expect(log["stream_name"]).to eq("postgres")
        expect(log["severity_level"]).to eq("INFO")
        expect(log["message"]).to eq("started")
        expect(log["server_role"]).to eq("primary")
      end

      it "includes context when context fields are present" do
        rows = [{"log_id" => "0196a9f7-0000-7000-8000-000000000001", "time_unix_nano" => "2026-01-01T00:00:00", "stream" => "postgres", "severity_text" => "INFO", "body" => "connection received", "instance" => pg.representative_server.ubid, "server_role" => "primary", "remote_host_port" => "10.0.0.1:5432", "dbname" => "mydb", "pid" => "1234", "user" => "alice"}]
        expect(parseable_client).to receive(:query).with(expected_logs_sql(pg.ubid), start_time: anything, end_time: anything).and_return(rows)

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/logs"

        expect(last_response.status).to eq(200)
        log = JSON.parse(last_response.body)["logs"].first
        expect(log["context"]).to eq("remote_host_port" => "10.0.0.1:5432", "dbname" => "mydb", "pid" => "1234", "user" => "alice")
      end

      it "returns logs with an unclassified severity level" do
        rows = [{"log_id" => "0196a9f7-0000-7000-8000-000000000001", "time_unix_nano" => "2026-01-01T00:00:00", "stream" => "postgres", "severity_text" => "UNSPECIFIED", "body" => "started", "instance" => pg.representative_server.ubid, "server_role" => "primary"}]
        expect(parseable_client).to receive(:query).with(expected_logs_sql(pg.ubid), start_time: anything, end_time: anything).and_return(rows)

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/logs"

        expect(last_response.status).to eq(200)
        log = JSON.parse(last_response.body)["logs"].first
        expect(log["severity_level"]).to eq("UNSPECIFIED")
      end

      it "omits context when no context fields are present" do
        rows = [{"log_id" => "0196a9f7-0000-7000-8000-000000000001", "time_unix_nano" => "2026-01-01T00:00:00", "stream" => "pgbouncer", "severity_text" => "INFO", "body" => "listening on 0.0.0.0:5432", "instance" => pg.representative_server.ubid, "server_role" => "primary"}]
        expect(parseable_client).to receive(:query).with(expected_logs_sql(pg.ubid), start_time: anything, end_time: anything).and_return(rows)

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/logs"

        expect(last_response.status).to eq(200)
        log = JSON.parse(last_response.body)["logs"].first
        expect(log).not_to have_key("context")
      end

      it "returns pagination_key when more results exist" do
        rows = Array.new(51) { |i| {"log_id" => "0196a9f7-0000-7000-8000-#{i.to_s.rjust(12, "0")}", "time_unix_nano" => "2026-01-01T00:00:00", "stream" => "postgres", "severity_text" => "INFO", "body" => "msg", "instance" => "pv05vz1sfkz20qn6ghvv9ermmz", "server_role" => "primary"} }
        expect(parseable_client).to receive(:query).with(expected_logs_sql(pg.ubid), start_time: anything, end_time: anything).and_return(rows)

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/logs"

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["logs"].length).to eq(50)
        expect(response_body["pagination_key"]).to eq("0196a9f7-0000-7000-8000-000000000049")
      end

      it "uses pagination_key as a log_id cursor" do
        cursor = "0196a9f7-0000-7000-8000-000000000049"
        expect(parseable_client).to receive(:query).with(expected_logs_sql(pg.ubid, extra_where: "(\"log_id\" < '#{cursor}')"), start_time: anything, end_time: anything).and_return([])

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/logs?pagination_key=#{cursor}"

        expect(last_response.status).to eq(200)
      end

      it "returns 400 when no parseable client is available" do
        expect(ParseableResource).to receive(:client_for_project).and_return(nil)

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/logs"

        expect(last_response).to have_api_error(400, "Log aggregation is not enabled for this instance")
      end

      it "returns 503 when parseable query fails" do
        expect(parseable_client).to receive(:query).with(expected_logs_sql(pg.ubid), start_time: anything, end_time: anything).and_raise(Parseable::Client::Error.new("connection refused"))

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/logs"

        expect(last_response).to have_api_error(503, "Log service is temporarily unavailable. Please try again in a few moments.")
      end

      it "rejects end time before start time" do
        query_params = {start: (Time.now.utc - 86400).iso8601, end: (Time.now.utc - 2 * 86400).iso8601}
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/logs?#{URI.encode_www_form(query_params)}"

        expect(last_response).to have_api_error(400, "End time must be after start time")
      end

      it "rejects start time older than 7 days" do
        query_params = {start: (Time.now.utc - 8 * 86400).iso8601, end: (Time.now.utc - 7 * 86400).iso8601}
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/logs?#{URI.encode_www_form(query_params)}"

        expect(last_response).to have_api_error(400, "Cannot query logs older than 7 days")
      end

      it "rejects time range greater than 24 hours" do
        query_params = {start: (Time.now.utc - 25 * 3600).iso8601, end: Time.now.utc.iso8601}
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/logs?#{URI.encode_www_form(query_params)}"
        expect(last_response).to have_api_error(400, "Maximum time range for log queries is 24 hours")
      end

      it "rejects limit greater than 500" do
        expect(parseable_client).not_to receive(:query)
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/logs?max_log_lines=501"

        expect(last_response).to have_api_error(400, "Maximum limit is 500")
      end

      it "rejects long pattern" do
        expect(parseable_client).not_to receive(:query)

        long_pattern = "foo" * 100

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/logs?query_pattern=#{long_pattern}"
        expect(last_response).to have_api_error(400, "query_pattern must be less than 200 chars")
      end
    end

    describe "extensions" do
      let(:extensions_path) { "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}/extensions" }
      let(:csv) { "plpgsql,1.0,1.0,PL/pgSQL procedural language" }

      # A fresh resource reports "creating"; the endpoint needs "running".
      before do
        pg.strand.update(label: "wait")
        pg.decr_initial_provisioning
      end

      # The route builds the reader itself and frozen mode forbids stubbing a
      # class, so intercept the ssh on the prepended module. rake route_spec
      # runs with PROCESS_TYPE=web, where _cmd does not exist and there is no
      # seam at all.
      def with_stub_ssh(output: "", raise_error: nil)
        skip "no ssh seam while web ssh is disabled" if NetSsh::WEB_SSH_DISABLED

        mod = NetSsh::WarnUnsafe::Sshable
        original = mod.instance_method(:_cmd)
        mod.define_method(:start_fresh_session) { |&blk| blk.call(Object.new) }
        mod.define_method(:_cmd) do |_cmd, **|
          raise raise_error if raise_error
          output
        end
        route_spec, Thread.current[:route_spec] = Thread.current[:route_spec], nil
        yield
      ensure
        Thread.current[:route_spec] = route_spec
        mod.define_method(:_cmd, original)
        mod.send(:remove_method, :start_fresh_session)
      end

      it "serves the listing read from the primary" do
        with_stub_ssh(output: "#{csv}\nvector,0.8.0,,vector data type\n") { get extensions_path }

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["items"]).to eq([
          {"name" => "plpgsql", "default_version" => "1.0", "installed_version" => "1.0", "installed" => true, "description" => "PL/pgSQL procedural language"},
          {"name" => "vector", "default_version" => "0.8.0", "installed_version" => nil, "installed" => false, "description" => "vector data type"},
        ])
      end

      it "returns 503 when the database cannot be reached" do
        with_stub_ssh(raise_error: Sshable::SshError.new("cmd", "", "boom", 1, nil)) { get extensions_path }

        expect(last_response).to have_api_error(503, "Could not read the available extensions from the database. Please try again in a few moments.")
      end

      it "returns 400 while the database is still being created" do
        pg.strand.update(label: "start")

        get extensions_path

        expect(last_response).to have_api_error(400, "Database is not ready yet; available extensions can be read once it is running")
      end

      # display_state only reports restarting for a primary sitting at wait.
      it "returns 400 while the primary is restarting" do
        pg.representative_server.strand.update(label: "wait")
        pg.representative_server.incr_restart

        get extensions_path

        expect(last_response).to have_api_error(400, "Database is not ready yet; available extensions can be read once it is running")
      end

      it "serves the listing while the resource refreshes its certificates" do
        pg.strand.update(label: "refresh_certificates")

        with_stub_ssh(output: "#{csv}\n") { get extensions_path }

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["items"].map { it["name"] }).to eq(["plpgsql"])
      end
    end

    describe "backup" do
      it "returns backups successfully" do
        backup = Struct.new(:key, :last_modified)
        backup_time = Time.now.utc
        create_minio_cluster_for_blob_storage
        expect(Minio::Client).to receive(:new).and_return(instance_double(Minio::Client, list_objects: [
          backup.new("basebackups_005/backup1_backup_stop_sentinel.json", backup_time - 2 * 24 * 60 * 60),
          backup.new("basebackups_005/backup2_backup_stop_sentinel.json", backup_time - 1 * 24 * 60 * 60),
        ])).at_least(:once)

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/backup"

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["count"]).to eq(2)
        expect(response_body["items"].length).to eq(2)
        expect(response_body["items"][0]["key"]).to eq("basebackups_005/backup1_backup_stop_sentinel.json")
        expect(response_body["items"][1]["key"]).to eq("basebackups_005/backup2_backup_stop_sentinel.json")
      end

      it "returns empty list when no backups exist" do
        create_minio_cluster_for_blob_storage
        expect(Minio::Client).to receive(:new).and_return(instance_double(Minio::Client, list_objects: [])).at_least(:once)

        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.ubid}/backup"

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["count"]).to eq(0)
        expect(response_body["items"]).to eq([])
      end

      it "returns empty list when blob storage is not configured" do
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/backup"

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["count"]).to eq(0)
        expect(response_body["items"]).to eq([])
      end
    end

    describe "deactivate lockout" do
      before do
        project.set_ff_chc_postgres_deactivate_lockout(true)
        pg.update(tags: Sequel.pg_jsonb([{"key" => "chc_state", "value" => "deactivated"}]))
      end

      it "allows GETs on a deactivated resource" do
        get "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}"
        expect(last_response.status).to eq(200)
      end

      it "allows the top-level DELETE on a deactivated resource" do
        delete "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}"
        expect(last_response.status).to eq(204)
      end

      it "rejects PATCH on a deactivated resource with 409" do
        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}",
          {size: "standard-4"}.to_json
        expect(last_response.status).to eq(409)
        expect(JSON.parse(last_response.body)["error"]["type"]).to eq("ResourceDeactivated")
      end

      it "rejects POST /restart on a deactivated resource with 409" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/restart"
        expect(last_response.status).to eq(409)
      end

      it "rejects DELETE on a nested resource (firewall-rule) with 409" do
        delete "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/firewall-rule/fraz0q3vbrpa7pkg7zbmah9csn"
        expect(last_response.status).to eq(409)
      end

      it "returns 403 (not 409) when the caller lacks view permission" do
        AccessControlEntry.dataset.destroy
        patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}",
          {size: "standard-4"}.to_json
        expect(last_response.status).to eq(403)
      end

      it "does not fire when the FF is off" do
        project.set_ff_chc_postgres_deactivate_lockout(false)
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/restart"
        expect(last_response.status).not_to eq(409)
      end
    end

    describe "backup-credentials" do
      def create_provider_location(provider)
        Location.create(name: "loc-#{provider}", display_name: "#{provider}-loc", ui_name: "#{provider} loc", visible: true, provider:)
      end

      it "returns 400 for read replicas" do
        replica = Prog::Postgres::PostgresResourceNexus.assemble(
          project_id: project.id,
          location_id: pg.location_id,
          name: "my-replica-for-backup-credentials-test",
          target_vm_size: pg.target_vm_size,
          target_storage_size_gib: pg.target_storage_size_gib,
          target_version: pg.version,
          parent_id: pg.id,
        ).subject

        post "/project/#{project.ubid}/location/#{replica.display_location}/postgres/#{replica.name}/backup-credentials"

        expect(last_response).to have_api_error(400, "Backup downloads are not supported for read replicas. Request credentials on the primary database.")
      end

      it "returns 400 for non-aws databases when the minio flag is not set" do
        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/backup-credentials"

        expect(last_response).to have_api_error(400, "Backup downloads are not available for this PostgreSQL database.")
      end

      it "returns 400 for gcp-hosted databases" do
        pg.timeline.update(location_id: create_provider_location("gcp").id)
        project.set_ff_postgres_backup_download_minio(true)

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/backup-credentials"

        expect(last_response).to have_api_error(400, "Backup downloads are not supported for GCP-hosted PostgreSQL databases.")
      end

      it "returns 400 for aws databases using instance-profile credentials" do
        pg.timeline.update(location_id: create_provider_location("aws").id)
        expect(Config).to receive(:aws_postgres_iam_access).and_return(true)

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/backup-credentials"

        expect(last_response).to have_api_error(400, "Backup downloads are not available for this PostgreSQL database.")
      end

      it "creates temporary credentials without a CA certificate for aws-hosted databases" do
        aws_location = create_provider_location("aws")
        LocationCredentialAws.create_with_id(aws_location, access_key: "ak", secret_key: "sk")
        pg.timeline.update(location_id: aws_location.id)
        expiration = Time.now.utc + 36 * 60 * 60
        sts_client = Aws::STS::Client.new(stub_responses: true)
        expect(Aws::STS::Client).to receive(:new).and_return(sts_client)
        sts_client.stub_responses(:get_federation_token, credentials: {access_key_id: "AKID", secret_access_key: "SECRET", session_token: "TOKEN", expiration:})

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/backup-credentials"

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["access_key_id"]).to eq("AKID")
        expect(response_body).not_to have_key("ca_certificate")
      end

      it "returns 400 when the writer policy lacks federation permission (pre-existing timelines)" do
        aws_location = create_provider_location("aws")
        pg.timeline.update(location_id: aws_location.id)
        sts_client = Aws::STS::Client.new(stub_responses: true)
        expect(Aws::STS::Client).to receive(:new).and_return(sts_client)
        sts_client.stub_responses(:get_federation_token, "AccessDenied")

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/backup-credentials"

        expect(last_response).to have_api_error(400, "Backup downloads are not yet available for this database. Please contact support if this persists.")
      end

      it "creates temporary credentials for metal-provider databases once the minio flag is set" do
        project.set_ff_postgres_backup_download_minio(true)
        create_minio_cluster_for_blob_storage
        # create_minio_cluster_for_blob_storage seeds the DNS zone under the postgres
        # service project; point MinioCluster#dns_zone's lookup at it so the endpoint resolves.
        allow(Config).to receive(:minio_service_project_id).and_return(Config.postgres_service_project_id)
        expiration = Time.now.utc + 36 * 60 * 60
        minio_client = instance_double(Minio::Client)
        expect(Minio::Client).to receive(:new).and_return(minio_client)
        expect(minio_client).to receive(:assume_role)
          .with(policy: pg.timeline.download_blob_storage_policy, duration_seconds: PostgresTimeline::DOWNLOAD_CREDENTIALS_DURATION_SECONDS)
          .and_return({access_key_id: "AKID", secret_access_key: "SECRET", session_token: "TOKEN", expiration:})

        post "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/backup-credentials"

        expect(last_response.status).to eq(200)
        response_body = JSON.parse(last_response.body)
        expect(response_body["bucket"]).to eq(pg.timeline.ubid)
        expect(response_body["endpoint"]).to eq("https://walg-minio.minio.test:9000")
        expect(response_body["region"]).to eq("us-east-1")
        expect(response_body["access_key_id"]).to eq("AKID")
        expect(response_body["secret_access_key"]).to eq("SECRET")
        expect(response_body["session_token"]).to eq("TOKEN")
        expect(response_body["expiration"]).to eq(expiration.iso8601)
      end
    end
  end
end
