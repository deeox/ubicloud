# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe PostgresWalShadow do
  let(:project) { Project.create(name: "test-project") }
  let(:location_id) { Location::HETZNER_FSN1_ID }
  let(:postgres_resource) { create_postgres_resource(project:, location_id:) }
  let(:ws) { Prog::Postgres::PostgresWalShadowNexus.assemble(postgres_resource.id, ch_config: "[ch]\n").subject }

  describe "#status_error_stale?" do
    it "is false without a recorded failure" do
      expect(ws.status_error_stale?).to be false
    end

    it "is false while the failure is still being polled" do
      ws.update(status: {"error" => "boom", "error_at" => Time.now.iso8601})
      expect(ws.status_error_stale?).to be false
    end

    it "is true once nothing has re-observed the failure" do
      ws.update(status: {"error" => "boom", "error_at" => (Time.now - PostgresWalShadow::STATUS_ERROR_MAX_AGE - 60).iso8601})
      expect(ws.status_error_stale?).to be true
    end
  end

  describe "#needs_upgrade?" do
    it "is false with no target commit" do
      expect(ws.needs_upgrade?).to be false
    end

    it "is false once the installed commit matches the target" do
      ws.update(target_walshadow_version: "abc", walshadow_version: "abc")
      expect(ws.needs_upgrade?).to be false
    end

    it "is true when the target differs from what is installed" do
      ws.update(target_walshadow_version: "def", walshadow_version: "abc")
      expect(ws.needs_upgrade?).to be true
    end
  end

  describe "#upgradable?" do
    it "is false with no status yet" do
      expect(ws.upgradable?).to be false
    end

    it "is false while still bootstrapping, so a restart cannot restart the load" do
      ws.update(status: {"source_timeline" => 0, "crossing_blocked_on" => ""})
      expect(ws.upgradable?).to be false
    end

    it "is false while a crossing is parked" do
      ws.update(status: {"source_timeline" => 2, "crossing_blocked_on" => "sibling_branch"})
      expect(ws.upgradable?).to be false
    end

    it "is false when the counters came from a poll that failed" do
      ws.update(status: {"source_timeline" => 2, "crossing_blocked_on" => "", "error" => "boom", "error_count" => 1})
      expect(ws.upgradable?).to be false
    end

    it "is true once streaming with no parked crossing" do
      ws.update(status: {"source_timeline" => 2, "crossing_blocked_on" => ""})
      expect(ws.upgradable?).to be true
    end
  end

  describe "#release_base" do
    it "builds the release download directory for the version it is given" do
      allow(Config).to receive(:walshadow_release_base_url).and_return("https://rel.example/releases/download/")
      expect(ws.release_base("v1.2.3")).to eq "https://rel.example/releases/download/v1.2.3"
    end
  end

  describe "#release_checksums" do
    it "returns the digests seeded for that version, arch, PG major and image family" do
      PgWalshadowRelease.create(walshadow_version: "v1.2.3", pg_version: "17", arch: "arm64", archive_sha256: "bin", module_archive_sha256: "ext", family: "ubuntu-2204")
      PgWalshadowRelease.create(walshadow_version: "v1.2.3", pg_version: "17", arch: "arm64", archive_sha256: "bin26", module_archive_sha256: "ext26", family: "ubuntu-2604")
      release = ws.release_checksums("v1.2.3", "17", "arm64")
      expect([release.archive_sha256, release.module_archive_sha256]).to eq %w[bin ext]

      ws.update(image_family: "ubuntu-2604")
      release = ws.release_checksums("v1.2.3", "17", "arm64")
      expect([release.archive_sha256, release.module_archive_sha256]).to eq %w[bin26 ext26]
    end

    it "fails when the release was never seeded, so it cannot be verified" do
      PgWalshadowRelease.create(walshadow_version: "v1.2.3", pg_version: "17", arch: "x64", archive_sha256: "bin", module_archive_sha256: "ext")
      expect { ws.release_checksums("v1.2.3", "17", "arm64") }
        .to raise_error("No walshadow release found for v1.2.3 (PostgreSQL 17, arm64, ubuntu-2204)")
    end

    it "fails when only the other image family was seeded" do
      PgWalshadowRelease.create(walshadow_version: "v1.2.3", pg_version: "17", arch: "arm64", archive_sha256: "bin", module_archive_sha256: "ext")
      ws.update(image_family: "ubuntu-2604")
      expect { ws.release_checksums("v1.2.3", "17", "arm64") }
        .to raise_error("No walshadow release found for v1.2.3 (PostgreSQL 17, arm64, ubuntu-2604)")
    end
  end

  describe "#installed_walshadow_version" do
    let(:vm) { Prog::Vm::Nexus.assemble_with_sshable(project.id, sshable_unix_user: "ubi", location_id:).subject }
    let(:build_info_cmd) { "cat /usr/local/share/walshadow/build-info" }
    let(:vm_sshable) { ws.vm.sshable }

    before { ws.update(vm_id: vm.id) }

    it "reads the version an in-place install recorded" do
      expect(vm_sshable).to receive(:_cmd).with(build_info_cmd)
        .and_return("WALSHADOW_VERSION=v1.2.3\nWALSHADOW_INSTALLED_AT=2026-09-28T00:00:00Z\n")
      expect(ws.installed_walshadow_version).to eq "v1.2.3"
    end

    it "is nil while the binary is still the image's" do
      expect(vm_sshable).to receive(:_cmd).with(build_info_cmd)
        .and_return("WALSHADOW_REF=main\nWALSHADOW_COMMIT=891e9c00ab55\n")
      expect(ws.installed_walshadow_version).to be_nil
    end
  end

  describe "#daemon_restarting?" do
    it "is false with no status at all" do
      expect(ws.daemon_restarting?).to be false
    end

    it "is false while the unit has not restarted itself" do
      ws.update(status: {"daemon_restarts" => 0})
      expect(ws.daemon_restarting?).to be false
    end

    it "is true once the unit has restarted itself" do
      ws.update(status: {"daemon_restarts" => 3})
      expect(ws.daemon_restarting?).to be true
    end
  end

  describe "#display_state" do
    it "is creating while the strand is still starting" do
      expect(ws.display_state).to eq "creating"
    end

    it "is running once the strand reaches wait" do
      ws.strand.update(label: "wait")
      expect(ws.display_state).to eq "running"
    end

    it "is deleting when the destroy semaphore is set" do
      ws.incr_destroy
      expect(ws.display_state).to eq "deleting"
    end

    it "is unavailable once status polls keep failing in wait" do
      ws.strand.update(label: "wait")
      ws.update(status: {"error" => "boom", "error_count" => PostgresWalShadow::STATUS_FAILURE_THRESHOLD})
      expect(ws.display_state).to eq "unavailable"
    end

    it "stays running while failures are below the threshold" do
      ws.strand.update(label: "wait")
      ws.update(status: {"error" => "boom", "error_count" => 1})
      expect(ws.display_state).to eq "running"
    end

    it "names labels the prog actually has" do
      expect(PostgresWalShadow::LIVE_LABELS - Prog::Postgres::PostgresWalShadowNexus.labels.map(&:to_s)).to be_empty
    end

    it "stays running through an upgrade rather than reporting creating" do
      ["upgrade", "install_release", "restart_daemon", "wait_daemon_healthy"].each do |label|
        ws.strand.update(label:)
        expect(ws.reload.display_state).to eq "running"
      end
    end

    it "stays running while a switchover rewrites the otel config" do
      ws.strand.update(label: "configure_otel")
      expect(ws.reload.display_state).to eq "running"
    end

    it "still reports unavailable when the daemon is down mid-upgrade" do
      ws.strand.update(label: "wait_daemon_healthy")
      ws.update(status: {"error" => "boom", "error_count" => PostgresWalShadow::STATUS_FAILURE_THRESHOLD})
      expect(ws.display_state).to eq "unavailable"
    end

    it "is deleting when there is no strand" do
      bare = described_class.create(project_id: project.id, postgres_resource_id: postgres_resource.id, base_ch_config: "x")
      expect(bare.display_state).to eq "deleting"
    end
  end

  describe "#path and #display_location" do
    it "hangs off the postgres path" do
      expect(ws.path).to eq "#{postgres_resource.path}/wal-shadow"
      expect(ws.display_location).to eq postgres_resource.display_location
    end
  end

  describe "#api_config_hash" do
    it "defaults to an empty hash" do
      expect(ws.api_config_hash).to eq({})
    end

    it "parses the stored json" do
      ws.update(api_ch_config: JSON.generate({"ch" => {"url" => "u"}}))
      expect(ws.api_config_hash).to eq({"ch" => {"url" => "u"}})
    end
  end

  describe "status failure accessors" do
    it "default to no failure" do
      expect(ws.status_error).to be_nil
      expect(ws.status_error_count).to eq 0
      expect(ws.status_failing?).to be false
    end

    it "read the failure recorded in the snapshot" do
      ws.update(status: {"paused" => false, "error" => "boom", "error_count" => 2})
      expect(ws.status_error).to eq "boom"
      expect(ws.status_error_count).to eq 2
      expect(ws.status_failing?).to be false
      ws.update(status: {"error_count" => PostgresWalShadow::STATUS_FAILURE_THRESHOLD})
      expect(ws.status_failing?).to be true
    end
  end

  describe "#clickhouse_info" do
    it "is all nil when [ch] is empty" do
      expect(ws.clickhouse_info).to eq({host: nil, port: nil, database: nil, user: nil, secure: nil})
    end

    it "reads the base config with the api overlay merged over it" do
      ws.update(base_ch_config: "[ch]\nhost = \"ch.example.com\"\nport = 9440\ndatabase = \"default\"\nuser = \"default\"\npassword = \"s\"\nsecure = true\n")
      expect(ws.clickhouse_info).to eq({host: "ch.example.com", port: 9440, database: "default", user: "default", secure: true})

      ws.merge_api_config!({"ch" => {"user" => "writer", "database" => "analytics"}})
      expect(ws.clickhouse_info).to eq({host: "ch.example.com", port: 9440, database: "analytics", user: "writer", secure: true})
    end

    it "ignores a ch key that is not a config section" do
      ws.update(base_ch_config: "ch = \"ch.example.com\"\n")
      expect(ws.ch_config_hash).to eq({})
      expect(ws.clickhouse_info).to eq({host: nil, port: nil, database: nil, user: nil, secure: nil})
    end

    it "never returns the password" do
      ws.update(base_ch_config: "[ch]\nhost = \"h\"\nuser = \"u\"\npassword = \"s3cret\"\n")
      expect(ws.clickhouse_info.values).not_to include "s3cret"
      expect(ws.ch_config_hash["password"]).to eq "s3cret"
    end
  end

  describe "#merge_api_config! and #unset_api_config!" do
    it "deep-merges and unsets" do
      ws.merge_api_config!({"ch" => {"url" => "u", "secure" => true}})
      ws.merge_api_config!({"ch" => {"url" => "v"}})
      expect(ws.api_config_hash).to eq({"ch" => {"url" => "v", "secure" => true}})
      ws.unset_api_config!(["ch.secure"])
      expect(ws.api_config_hash).to eq({"ch" => {"url" => "v"}})
    end
  end

  describe "#timeline" do
    it "is nil without a representative server" do
      expect(ws.timeline).to be_nil
    end

    it "follows the representative server" do
      server = create_postgres_server(resource: postgres_resource)
      expect(ws.timeline).to eq server.timeline
    end
  end

  describe "on a metal location" do
    before do
      create_postgres_server(resource: postgres_resource)
    end

    it "attaches and detaches no policy" do
      expect {
        ws.attach_backup_policy_if_needed
        ws.detach_backup_policy_if_needed
      }.not_to raise_error
    end

    it "names no bucket" do
      expect(ws.backup_config_hash).to eq({})
      expect(ws.backup_config_toml).to eq ""
    end
  end

  describe "#otel_otlp_destination" do
    it "delegates to the postgres resource's location destination" do
      expect(ws.postgres_resource).to receive(:otel_otlp_destination).and_return(:dest)
      expect(ws.otel_otlp_destination).to eq(:dest)
    end
  end

  describe "#otel_token_audience" do
    it "returns the destination's auth audience" do
      expect(ws).to receive(:otel_otlp_destination).and_return(instance_double(OtelOtlpDestination, auth_audience: "aud"))
      expect(ws.otel_token_audience).to eq("aud")
    end

    it "is nil without a destination" do
      expect(ws).to receive(:otel_otlp_destination).and_return(nil)
      expect(ws.otel_token_audience).to be_nil
    end
  end

  describe "#otel_token_metadata" do
    it "identifies the walshadow and its parent resource" do
      server = create_postgres_server(resource: postgres_resource)
      expect(ws.otel_token_metadata).to eq(
        postgres_server_id: server.ubid,
        postgres_server_role: "walshadow",
        postgres_wal_shadow_id: ws.ubid,
        postgres_resource_id: postgres_resource.ubid,
        postgres_resource_uuid: postgres_resource.id,
      )
    end
  end

  describe "timeline bucket access" do
    let(:location) {
      Location.create(name: "us-west-2", provider: "aws", project_id: project.id,
        display_name: "aws-us-west-2", ui_name: "AWS US West 2", visible: true)
    }
    let(:location_id) { location.id }
    let(:vm) { Prog::Vm::Nexus.assemble_with_sshable(project.id, location_id:).subject }
    let(:iam_client) { Aws::IAM::Client.new(stub_responses: true) }

    before do
      LocationCredentialAws.create(location:, assume_role: "role")
      LocationAz.create(location_id: location.id, zone_id: "usw2-az1", az: "a")
      create_postgres_server(resource: postgres_resource)
      postgres_resource.update(target_vm_size: "m8gd.xlarge")
      ws.update(vm_id: vm.id)
    end

    describe "#attach_backup_policy_if_needed" do
      it "attaches the timeline policy to the vm role" do
        expect(Config).to receive(:aws_postgres_iam_access).and_return(true)
        AwsInstance.create_with_id(vm, iam_role: "role")
        credential = ws.timeline.location.location_credential_aws
        expect(credential).to receive(:aws_iam_account_id).and_return("aws-account-id").at_least(:once)
        expect(credential).to receive(:iam_client).and_return(iam_client)
        expect(iam_client).to receive(:attach_role_policy).with(role_name: "role", policy_arn: ws.timeline.aws_s3_policy_arn)
        ws.attach_backup_policy_if_needed
      end

      it "does nothing in access-key mode" do
        AwsInstance.create_with_id(vm, iam_role: "role")
        expect(ws).not_to receive(:timeline)
        ws.attach_backup_policy_if_needed
      end

      it "does nothing when the resource has no representative server" do
        expect(Config).to receive(:aws_postgres_iam_access).and_return(true)
        PostgresServer.where(resource_id: postgres_resource.id).update(is_representative: false)
        expect(ws.vm).not_to receive(:aws_instance)
        ws.attach_backup_policy_if_needed
      end

      it "does nothing before the vm has an aws instance" do
        expect(Config).to receive(:aws_postgres_iam_access).and_return(true)
        expect(ws.timeline.location).not_to receive(:location_credential_aws)
        ws.attach_backup_policy_if_needed
      end
    end

    describe "#detach_backup_policy_if_needed" do
      it "leaves the role alone, since it goes with the vm" do
        expect(ws.detach_backup_policy_if_needed).to be_nil
      end
    end

    describe "#backup_config_hash and #backup_config_toml" do
      it "names the timeline bucket without credentials" do
        expect(ws.backup_config_hash).to eq({"backup" => {
          "archive" => "s3://#{ws.timeline.ubid}",
          "region" => location.name,
          "endpoint" => "https://s3.#{location.name}.amazonaws.com",
          "force_path_style" => true,
        }})
        expect(ws.backup_config_toml).to include("archive = \"s3://#{ws.timeline.ubid}\"")
        expect(ws.backup_config_toml).not_to include("access_key")
      end

      it "names no bucket without a representative server" do
        PostgresServer.where(resource_id: postgres_resource.id).update(is_representative: false)
        expect(ws.reload.backup_config_hash).to eq({})
      end
    end
  end

  describe "timeline bucket access on gcp" do
    let(:location) { Location[name: "gcp-us-east4"] }
    let(:location_id) { location.id }
    let(:vm) { create_vm(project_id: project.id, location_id:) }
    let(:server) {
      PostgresServer.create(resource: postgres_resource, timeline: create_postgres_timeline(location_id:),
        vm_id: create_vm(project_id: project.id, location_id:, name: "pg-vm").id,
        is_representative: true, synchronization_status: "ready", timeline_access: "push", version: PostgresResource.default_version)
    }
    let(:vm_sa_email) { "vm-#{vm.ubid}@test-gcp-project.iam.gserviceaccount.com" }
    let(:member) { "serviceAccount:#{vm_sa_email}" }
    let(:storage_client) { instance_double(Google::Cloud::Storage::Project) }
    let(:bucket) { instance_double(Google::Cloud::Storage::Bucket) }
    let(:policy) { Google::Cloud::Storage::PolicyV3.new("etag", 3, []) }
    let(:bindings) { policy.bindings }
    let(:role) { PostgresWalShadow::Gcp::BUCKET_ROLE }

    def role_members
      bindings.select { it.role == role }.map(&:members)
    end

    def expect_policy_read(**lookup)
      expect(storage_client).to receive(:bucket).with(ws.timeline.ubid, **lookup).and_return(bucket)
      expect(bucket).to receive(:policy).with(requested_policy_version: 3).and_return(policy)
    end

    before do
      LocationCredentialGcp.create_with_id(location, project_id: "test-gcp-project",
        service_account_email: "test@test-gcp-project.iam.gserviceaccount.com", credentials_json: "{}")
      az = LocationAz.create(location_id: location.id, az: "a")
      VmGcpResource.create_with_id(vm, location_az_id: az.id, service_account_email: vm_sa_email)
      server
      postgres_resource.update(target_vm_size: "c4a-standard-lssd-8")
      ws.update(vm_id: vm.id)
      allow(Config).to receive(:gcp_postgres_iam_access).and_return(true)
      allow(Google::Auth::ServiceAccountCredentials).to receive(:make_creds).and_return(instance_double(Google::Auth::ServiceAccountCredentials))
      allow(Google::Cloud::Storage).to receive(:new).and_return(storage_client)
    end

    describe "#attach_backup_policy_if_needed" do
      it "grants the vm service account read access to the timeline bucket" do
        bindings.insert(role:, members: ["serviceAccount:scoped@x.iam.gserviceaccount.com"],
          condition: {title: "prefix", expression: "resource.name.startsWith(\"p\")"})
        expect_policy_read(skip_lookup: true)
        expect(bucket).to receive(:policy=).with(policy)
        ws.attach_backup_policy_if_needed
        expect(role_members).to eq [["serviceAccount:scoped@x.iam.gserviceaccount.com"], [member]]
      end

      it "joins an existing unconditioned binding" do
        bindings.insert(role:, members: ["serviceAccount:other@x.iam.gserviceaccount.com"])
        expect_policy_read(skip_lookup: true)
        expect(bucket).to receive(:policy=).with(policy)
        ws.attach_backup_policy_if_needed
        expect(role_members).to eq [["serviceAccount:other@x.iam.gserviceaccount.com", member]]
      end

      it "leaves the policy alone when already a member" do
        bindings.insert(role:, members: [member])
        expect_policy_read(skip_lookup: true)
        expect(bucket).not_to receive(:policy=)
        ws.attach_backup_policy_if_needed
      end

      it "does nothing in access-key mode" do
        expect(Config).to receive(:gcp_postgres_iam_access).and_return(false)
        expect(Google::Cloud::Storage).not_to receive(:new)
        ws.attach_backup_policy_if_needed
      end

      it "does nothing when the resource has no representative server" do
        PostgresServer.where(resource_id: postgres_resource.id).update(is_representative: false)
        expect(Google::Cloud::Storage).not_to receive(:new)
        ws.reload.attach_backup_policy_if_needed
      end

      it "does nothing before the vm has a service account" do
        vm.vm_gcp_resource.update(service_account_email: nil)
        expect(Google::Cloud::Storage).not_to receive(:new)
        ws.attach_backup_policy_if_needed
      end
    end

    describe "#detach_backup_policy_if_needed" do
      it "removes the vm service account from a shared binding" do
        bindings.insert(role:, members: ["serviceAccount:other@x.iam.gserviceaccount.com", member])
        expect_policy_read
        expect(bucket).to receive(:policy=).with(policy)
        ws.detach_backup_policy_if_needed
        expect(role_members).to eq [["serviceAccount:other@x.iam.gserviceaccount.com"]]
      end

      it "drops a binding it was the last member of" do
        bindings.insert(role:, members: [member])
        bindings.insert(role: "roles/storage.objectAdmin", members: [member])
        expect_policy_read
        expect(bucket).to receive(:policy=).with(policy)
        ws.detach_backup_policy_if_needed
        expect(bindings.map(&:role)).to eq ["roles/storage.objectAdmin"]
      end

      it "leaves the policy alone when never granted" do
        bindings.insert(role:, members: ["serviceAccount:other@x.iam.gserviceaccount.com"])
        expect_policy_read
        expect(bucket).not_to receive(:policy=)
        ws.detach_backup_policy_if_needed
      end

      it "does nothing once the bucket is gone" do
        expect(storage_client).to receive(:bucket).with(ws.timeline.ubid).and_return(nil)
        ws.detach_backup_policy_if_needed
      end

      it "does nothing without a vm" do
        ws.update(vm_id: nil)
        expect(Google::Cloud::Storage).not_to receive(:new)
        ws.detach_backup_policy_if_needed
      end

      it "does nothing when the resource has no representative server" do
        PostgresServer.where(resource_id: postgres_resource.id).update(is_representative: false)
        expect(Google::Cloud::Storage).not_to receive(:new)
        ws.reload.detach_backup_policy_if_needed
      end
    end

    describe "#backup_config_hash and #backup_config_toml" do
      it "names the timeline bucket and leaves credentials to the metadata server" do
        expect(ws.backup_config_hash).to eq({"backup" => {"archive" => "gs://#{ws.timeline.ubid}"}})
        expect(ws.backup_config_toml).to eq "[backup]\narchive = \"gs://#{ws.timeline.ubid}\"\n"
      end

      it "names no bucket without a representative server" do
        PostgresServer.where(resource_id: postgres_resource.id).update(is_representative: false)
        expect(ws.reload.backup_config_hash).to eq({})
      end
    end
  end
end
