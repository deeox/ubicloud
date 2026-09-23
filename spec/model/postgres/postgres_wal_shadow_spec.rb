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

  describe "on a non-aws location" do
    before do
      create_postgres_server(resource: postgres_resource)
      ws.update(vm_id: Prog::Vm::Nexus.assemble_with_sshable(project.id, location_id:).id)
    end

    it "attaches no policy" do
      expect(Config).to receive(:aws_postgres_iam_access).and_return(true)
      expect(ws.vm).not_to receive(:aws_instance)
      ws.attach_s3_policy_if_needed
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
        postgres_server_role: "primary",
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
      ws.update(vm_id: vm.id)
    end

    describe "#attach_s3_policy_if_needed" do
      it "attaches the timeline policy to the vm role" do
        expect(Config).to receive(:aws_postgres_iam_access).and_return(true)
        AwsInstance.create_with_id(vm, iam_role: "role")
        credential = ws.timeline.location.location_credential_aws
        expect(credential).to receive(:aws_iam_account_id).and_return("aws-account-id").at_least(:once)
        expect(credential).to receive(:iam_client).and_return(iam_client)
        expect(iam_client).to receive(:attach_role_policy).with(role_name: "role", policy_arn: ws.timeline.aws_s3_policy_arn)
        ws.attach_s3_policy_if_needed
      end

      it "does nothing in access-key mode" do
        AwsInstance.create_with_id(vm, iam_role: "role")
        expect(ws).not_to receive(:timeline)
        ws.attach_s3_policy_if_needed
      end

      it "does nothing when the resource has no representative server" do
        expect(Config).to receive(:aws_postgres_iam_access).and_return(true)
        PostgresServer.where(resource_id: postgres_resource.id).all.each { it.update(is_representative: false) }
        expect(ws.vm).not_to receive(:aws_instance)
        ws.attach_s3_policy_if_needed
      end

      it "does nothing before the vm has an aws instance" do
        expect(Config).to receive(:aws_postgres_iam_access).and_return(true)
        expect(ws.timeline.location).not_to receive(:location_credential_aws)
        ws.attach_s3_policy_if_needed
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
    end
  end
end
