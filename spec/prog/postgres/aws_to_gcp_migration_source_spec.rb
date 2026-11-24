# frozen_string_literal: true

require_relative "spec_helper"
require_relative "../../common/postgres_vpc_endpoint"

RSpec.describe Prog::Postgres::AwsToGcpMigrationSource do
  subject(:nx) { described_class.new(st) }

  let(:project) { Project.create(name: "migration-source") }
  let(:resource) { create_aws_postgres_resource(project:) }
  let(:server) { create_postgres_server(resource:) }
  let(:target_ubid) { PostgresResource.generate_ubid.to_s }
  let(:st) { described_class.assemble(resource, gcp_service_account_id: "106978779128202718591", target_ubid:) }
  let(:iam) { Aws::IAM::Client.new(stub_responses: true) }
  let(:primary) { nx.primary }
  let(:sshable) { primary.vm.sshable }
  let(:pg) { {user: "postgres", dbname: "postgres"} }

  before do
    server
    allow(Aws::IAM::Client).to receive(:new).with(credentials: anything, region: "us-west-2").and_return(iam)
    sts = Aws::STS::Client.new(stub_responses: {get_caller_identity: {account: "060314908809"}})
    allow(Aws::STS::Client).to receive(:new).with(credentials: anything, region: "us-west-2").and_return(sts)
  end

  describe ".assemble" do
    it "rejects a non-numeric gcp_service_account_id" do
      expect { described_class.assemble(resource, gcp_service_account_id: "abc", target_ubid:) }.to raise_error(RuntimeError, /gcp_service_account_id/)
    end

    it "rejects a read replica" do
      replica = create_postgres_resource(project:, location_id: resource.location_id)
      replica.update(parent_id: resource.id)
      expect { described_class.assemble(replica, gcp_service_account_id: "1", target_ubid:) }.to raise_error(RuntimeError, /read replica/)
    end

    it "rejects a non-postgres target ubid" do
      expect { described_class.assemble(resource, gcp_service_account_id: "1", target_ubid: Project.generate_ubid.to_s) }.to raise_error(RuntimeError, /target_ubid/)
    end

    it "refuses a second migration for the same resource" do
      st
      expect { described_class.assemble(resource, gcp_service_account_id: "2", target_ubid:) }.to raise_error(RuntimeError, /already running/)
    end
  end

  describe "lookup by ubid" do
    it "finds the resource, and fails for an unknown ubid" do
      expect(described_class.resource(resource.ubid).id).to eq(resource.id)
      expect { described_class.resource(PostgresResource.generate_ubid.to_s) }.to raise_error(RuntimeError, /no postgres resource/)
    end

    it "signals the running prog and reports its status" do
      st
      described_class.cutover(resource.ubid)
      described_class.rollback(resource.ubid)
      described_class.finish(resource.ubid)
      expect(Semaphore.where(strand_id: st.id).select_map(:name).sort).to eq(%w[cutover finish rollback])
      expect(described_class.status(resource.ubid)).to eq(["start", nil])
    end

    it "fails to signal, and reports nil status, without a running prog" do
      st.destroy
      expect { described_class.cutover(resource.ubid) }.to raise_error(RuntimeError, /no migration running/)
      expect(described_class.status(resource.ubid)).to be_nil
    end
  end

  describe ".facts" do
    let(:source) { resource.representative_server }

    before do
      firewall = Firewall.create(name: "#{resource.ubid}-firewall", location_id: resource.location_id, project_id: project.id)
      resource.private_subnet.add_firewall(firewall)
      FirewallRule.create(firewall_id: firewall.id, cidr: "10.1.0.0/16", port_range: Sequel.pg_range(5432..5432), description: "office")
      FirewallRule.create(firewall_id: firewall.id, cidr: "10.2.0.0/16", port_range: Sequel.pg_range(22..22))
      expect(source).to receive(:_run_query).with("SELECT datname FROM pg_database WHERE datallowconn AND NOT datistemplate", **pg).and_return("postgres\napp's db")
      expect(source).to receive(:_run_query).with("SELECT extname FROM pg_extension", user: "postgres", dbname: "dbname='postgres'").and_return("plpgsql")
      expect(source).to receive(:_run_query).with("SELECT extname FROM pg_extension", user: "postgres", dbname: "dbname='app\\'s db'").and_return("plpgsql\nvector")
      expect(source).to receive(:_run_query).with("SHOW server_version_num", **pg).and_return("180006\n")
      expect(source.vm.sshable).to receive(:_cmd).with("df --output=used /dat | tail -n 1").and_return("3145728\n")
    end

    it "describes what the target needs, and what stays manual" do
      resource.update(ha_type: "async", trusted_ca_certs: "CA", maintenance_window_start_at: 3, maintenance_window_days_bitmask: 5)
      PostgresInitScript.create_with_id(resource, init_script: "echo hi")
      PostgresMetricDestination.create(postgres_resource_id: resource.id, url: "https://m.example.com", username: "u", password: "p", options: {})
      PostgresLogDestination.create(postgres_resource_id: resource.id, name: "l", type: "otlp", url: "https://l.example.com", options: {})
      f = described_class.facts(resource)
      expect(f).to include("bucket" => server.timeline.ubid, "aws_region" => "us-west-2", "aws_account_id" => "060314908809", "name" => resource.name,
        "superuser_password" => "dummy-password", "trusted_ca_certs" => "CA", "init_script" => "echo hi",
        "maintenance_window_start_at" => 3, "maintenance_window_days_bitmask" => 5,
        "firewall_rules" => [{"cidr" => "10.1.0.0/16", "port" => 5432, "description" => "office"}],
        "metric_destinations" => [{"url" => "https://m.example.com", "username" => "u", "password" => "p", "options" => {}}],
        "log_destinations" => [{"name" => "l", "type" => "otlp", "url" => "https://l.example.com", "options" => {}}],
        "source_version_num" => 180006, "source_extensions" => ["plpgsql", "vector"])
      expect(f["info"]).to include("used_storage_gib" => 3.0, "ha_type" => "async")
      expect(f["warnings"]).to eq(["HA is async: turn it back on after the first backup"])
    end

    it "warns about everything that has to be redone by hand" do
      replica = create_postgres_resource(project:, location_id: resource.location_id)
      replica.update(parent_id: resource.id)
      PrivateLinkService.create(name: "pl", project_id: project.id, location_id: resource.location_id, private_subnet_id: resource.private_subnet_id, postgres_resource_id: resource.id, allowed_principals: [])
      PostgresVpcEndpoint.create(postgres_resource_id: resource.id, service_name: "svc", dns_records: [])
      PostgresIntegrationPrivateDnsZone.create(postgres_resource_id: resource.id, name: "a.example.com")
      PostgresIntegrationPrivateDnsZone.create(postgres_resource_id: resource.id, name: "b.example.com")
      PostgresWalListener.create(postgres_resource_id: resource.id, name: "wl")
      PostgresWalShadow.create(project_id: project.id, postgres_resource_id: resource.id, base_ch_config: "{}")
      expect(described_class.facts(resource)["warnings"]).to eq([
        "read replicas #{replica.ubid}: recreate them on GCP", "private link service: set up the GCP equivalent by hand",
        "1 VPC endpoint(s): set up the GCP equivalent by hand", "2 private DNS zone(s): set up the GCP equivalent by hand",
        "WAL listener: check whether the target needs one", "WAL shadow: check whether the target needs one",
      ])
    end
  end

  it ".facts refuses a read replica" do
    replica = create_postgres_resource(project:, location_id: resource.location_id)
    replica.update(parent_id: resource.id)
    expect { described_class.facts(replica) }.to raise_error(RuntimeError, /read replica/)
  end

  describe "#start" do
    it "creates the role that trusts only the target VM, read-only on the bucket" do
      expect { nx.start }.to hop("attach_access_policy")
      create = iam.api_requests.find { it[:operation_name] == :create_role }[:params]
      expect(create[:role_name]).to eq("clover-migrate-#{target_ubid}")
      expect(JSON.parse(create[:assume_role_policy_document]).dig("Statement", 0, "Condition", "StringEquals", "accounts.google.com:sub")).to eq("106978779128202718591")
      policy = iam.api_requests.find { it[:operation_name] == :create_policy }[:params]
      statements = JSON.parse(policy[:policy_document])["Statement"]
      expect(statements.flat_map { it["Action"] }).to eq(["s3:ListBucket", "s3:GetBucketLocation", "s3:GetObject", "s3:PutObject", "s3:DeleteObject"])
      bucket = server.timeline.ubid
      expect(statements[1]["Resource"]).to eq(["arn:aws:s3:::#{bucket}/basebackups_005/*", "arn:aws:s3:::#{bucket}/wal_005/*", "arn:aws:s3:::#{bucket}/migration/#{target_ubid}/final_lsn"])
      expect(statements[2]["Resource"]).to eq("arn:aws:s3:::#{bucket}/migration/#{target_ubid}/promoting")
    end

    it "carries on when the role and policy already exist" do
      iam.stub_responses(:create_role, "EntityAlreadyExists")
      iam.stub_responses(:create_policy, "EntityAlreadyExists")
      expect { nx.start }.to hop("attach_access_policy")
      expect(iam.api_requests.map { it[:operation_name] }).to eq([:create_role, :create_policy])
    end
  end

  it "#attach_access_policy attaches the policy to the role" do
    expect(Clog).to receive(:emit).with("Migration role ready; the target can now read backups", {migration: {source: resource.ubid, target: target_ubid, role: "clover-migrate-#{target_ubid}"}}).and_call_original
    expect { nx.attach_access_policy }.to hop("wait_cutover")
    attach = iam.api_requests.find { it[:operation_name] == :attach_role_policy }[:params]
    expect(attach).to eq(role_name: "clover-migrate-#{target_ubid}", policy_arn: "arn:aws:iam::060314908809:policy/clover-migrate-#{target_ubid}")
  end

  describe "#wait_cutover" do
    it "naps until told" do
      expect { nx.wait_cutover }.to nap(60 * 60)
    end

    it "stops writes on cutover" do
      nx.incr_cutover
      expect { nx.wait_cutover }.to hop("stop_writes")
    end

    it "deletes the role on finish" do
      nx.incr_finish
      expect { nx.wait_cutover }.to hop("delete_role")
    end

    it "drops a rollback asked for before cutover" do
      nx.incr_rollback
      expect { nx.wait_cutover }.to nap(60 * 60)
      expect(Semaphore.where(strand_id: st.id, name: "rollback").count).to eq(0)
    end
  end

  it "#stop_writes locks clients out" do
    expect(sshable).to receive(:_cmd).with("sudo postgres/bin/lockout #{server.version}")
    expect { nx.stop_writes }.to hop("wait_writers_gone")
    expect(nx.deadline_target).to eq("wait_finish")
  end

  describe "#wait_writers_gone" do
    it "waits while a writer is left" do
      expect(primary).to receive(:_run_query).with("SELECT count(*) FROM pg_stat_activity WHERE backend_xid IS NOT NULL AND pid <> pg_backend_pid()", user: "postgres", dbname: "postgres").and_return("1")
      expect { nx.wait_writers_gone }.to nap(1)
    end

    it "moves on when none are left" do
      expect(primary).to receive(:_run_query).with("SELECT count(*) FROM pg_stat_activity WHERE backend_xid IS NOT NULL AND pid <> pg_backend_pid()", user: "postgres", dbname: "postgres").and_return("0")
      expect { nx.wait_writers_gone }.to hop("switch_wal")
    end
  end

  it "#switch_wal records the final LSN and segment" do
    expect(primary).to receive(:_run_query).with("CHECKPOINT; SELECT pg_switch_wal()", user: "postgres", dbname: "postgres").and_return("CHECKPOINT\n1A/2B3C4D5E\n")
    expect(primary).to receive(:_run_query).with("SELECT pg_walfile_name(CAST('1A/2B3C4D5E' AS pg_lsn))", user: "postgres", dbname: "postgres").and_return("00000008000000A10000002B\n")
    expect { nx.switch_wal }.to hop("wait_archived")
    expect(nx.final_lsn).to eq("1A/2B3C4D5E")
    expect(nx.final_segment).to eq("00000008000000A10000002B")
  end

  describe "#wait_archived" do
    before do
      nx.final_segment = "00000008000000A10000002B"
      nx.final_lsn = "1A/2B3C4D5E"
    end

    it "waits for the final segment" do
      expect(primary).to receive(:_run_query).with("SELECT coalesce(last_archived_wal, '') FROM pg_stat_archiver", user: "postgres", dbname: "postgres").and_return("00000008000000A10000002A")
      expect { nx.wait_archived }.to nap(1)
    end

    it "does not take a history file as the final segment" do
      expect(primary).to receive(:_run_query).with("SELECT coalesce(last_archived_wal, '') FROM pg_stat_archiver", user: "postgres", dbname: "postgres").and_return("00000009.history")
      expect { nx.wait_archived }.to nap(1)
    end

    it "fences the server once it is archived" do
      expect(primary).to receive(:_run_query).with("SELECT coalesce(last_archived_wal, '') FROM pg_stat_archiver", user: "postgres", dbname: "postgres").and_return("00000008000000A10000002B")
      expect { nx.wait_archived }.to hop("wait_fenced")
      expect(nx.fenced).to be(true)
      expect(Semaphore.where(strand_id: server.id, name: "fence").count).to eq(1)
    end
  end

  describe "#wait_fenced" do
    before do
      server.strand.update(label: "fence")
      nx.final_lsn = "1A/2B3C4D5E"
    end

    it "waits for Postgres to stop" do
      expect { nx.wait_fenced }.to nap(5)
    end

    it "leaves the final LSN in the bucket once Postgres is stopped" do
      server.strand.update(label: "wait_in_fence")
      expect(sshable).to receive(:_cmd).with("printf %s 1A/2B3C4D5E | sudo -u postgres wal-g st put -s -f --no-compress --no-encrypt migration/#{target_ubid}/final_lsn --config /etc/postgresql/wal-g.env")
      expect(Clog).to receive(:emit).with("Source is stopped and its last WAL is archived; the target can be promoted", {migration: {source: resource.ubid, final_lsn: "1A/2B3C4D5E"}}).and_call_original
      expect { nx.wait_fenced }.to hop("wait_finish")
    end
  end

  describe "#wait_finish" do
    it "naps until told" do
      expect { nx.wait_finish }.to nap(60 * 60)
    end

    it "rolls back when told" do
      nx.incr_rollback
      expect { nx.wait_finish }.to hop("rollback_cutover")
    end

    it "deletes the role on finish" do
      nx.incr_finish
      expect { nx.wait_finish }.to hop("delete_role")
    end
  end

  it "rolls back from a cutover stuck on writers, archiving or fencing" do
    nx.incr_rollback
    expect { nx.wait_writers_gone }.to hop("rollback_cutover")
    expect { nx.wait_archived }.to hop("rollback_cutover")
    expect { nx.wait_fenced }.to hop("rollback_cutover")
  end

  describe "#rollback_cutover" do
    let(:remove_marker) {
      ["sudo bash -s", {stdin: satisfy { |s|
        s.include?("wal-g st rm migration/#{target_ubid}/final_lsn --config /etc/postgresql/wal-g.env") &&
          s.include?("wal-g st ls migration/#{target_ubid}/ --config /etc/postgresql/wal-g.env") && s.include?("(final_lsn|promoting)")
      }}]
    }

    it "keeps clients out when the marker is still there or the target is promoting" do
      expect(sshable).to receive(:_cmd).with(*remove_marker).and_raise(Sshable::SshError.new("rollback", "", "", 2, nil))
      expect(Clog).to receive(:emit).with("Rollback refused; the target has started to promote", {migration: {source: resource.ubid, target: target_ubid}}).and_call_original
      expect { nx.rollback_cutover }.to hop("wait_finish")
      expect(Semaphore.where(strand_id: server.id).count).to eq(0)
    end

    it "retries when the bucket can't be checked" do
      expect(sshable).to receive(:_cmd).with(*remove_marker).and_raise(Sshable::SshError.new("rollback", "", "timeout", 1, nil))
      expect { nx.rollback_cutover }.to raise_error(Sshable::SshError)
      expect(Semaphore.where(strand_id: server.id).count).to eq(0)
    end

    it "unfences a fenced source and drops the cutover deadline" do
      nx.incr_rollback
      nx.final_lsn = "1A/2B3C4D5E"
      nx.fenced = true
      nx.register_deadline("wait_finish", 600, message: "finish the cutover after stopping writes")
      expect(sshable).to receive(:_cmd).with(*remove_marker)
      expect { nx.rollback_cutover }.to hop("wait_cutover")
      expect(nx.final_lsn).to be_nil
      expect(nx.fenced).to be_nil
      expect(nx.deadline_target).to be_nil
      expect(Semaphore.where(strand_id: st.id, name: "rollback").count).to eq(0)
      expect(Semaphore.where(strand_id: server.id).select_map(:name)).to eq(["unfence"])
    end

    it "rewrites pg_hba.conf when the source was only locked out" do
      expect(sshable).to receive(:_cmd).with(*remove_marker)
      expect { nx.rollback_cutover }.to hop("wait_cutover")
      expect(Semaphore.where(strand_id: server.id).select_map(:name)).to eq(["configure"])
    end
  end

  describe "#delete_role" do
    it "deletes the policy and the role" do
      expect { nx.delete_role }.to exit({"msg" => "migration role deleted"})
      expect(iam.api_requests.map { it[:operation_name] }).to eq([:detach_role_policy, :delete_policy, :delete_role])
    end

    it "is fine when they are already gone" do
      %i[detach_role_policy delete_policy delete_role].each { iam.stub_responses(it, "NoSuchEntity") }
      expect { nx.delete_role }.to exit({"msg" => "migration role deleted"})
    end
  end
end
