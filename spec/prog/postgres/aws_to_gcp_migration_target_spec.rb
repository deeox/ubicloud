# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Prog::Postgres::AwsToGcpMigrationTarget do
  subject(:nx) { described_class.new(st) }

  let(:project) { Project.create(name: "migration-target") }
  let(:resource) { create_postgres_resource(project:, location_id: Location::HETZNER_FSN1_ID) }
  let(:server) { create_postgres_server(resource:) }
  let(:role_arn) { "arn:aws:iam::060314908809:role/clover-migrate-#{resource.ubid}" }
  let(:st) {
    Strand.create(prog: "Postgres::AwsToGcpMigrationTarget", label: "wait_target",
      stack: [{"subject_id" => resource.id, "bucket" => "pt2hnfxtagc65hnvnz8nb4br27", "aws_region" => "us-east-1", "role_arn" => role_arn,
               "source_version_num" => 180006, "source_extensions" => ["plpgsql", "vector"]}])
  }
  let(:target_server) { nx.server }
  let(:sshable) { target_server.vm.sshable }
  let(:pg) { {user: "postgres", dbname: "postgres"} }
  let(:facts) {
    {"project_id" => project.id, "name" => "pi-core-prod-bbf9858f", "target_version" => "18", "image_family" => "ubuntu-2204",
     "tags" => [{"key" => "chc_org_id", "value" => "org"}], "user_config" => {"max_connections" => "3000"},
     "pgbouncer_user_config" => {}, "cert_auth_users" => ["chpg_console_admin"], "superuser_password" => "source-pw",
     "trusted_ca_certs" => "CA", "init_script" => "echo hi", "maintenance_window_start_at" => 3, "maintenance_window_days_bitmask" => 5,
     "firewall_rules" => [{"cidr" => "10.1.0.0/16", "port" => 5432, "description" => "office"}],
     "metric_destinations" => [{"url" => "https://m.example.com", "username" => "u", "password" => "p", "options" => {}}],
     "log_destinations" => [{"name" => "l", "type" => "otlp", "url" => "https://l.example.com", "options" => {}}],
     "source_version_num" => 180006, "source_extensions" => ["plpgsql", "vector"],
     "bucket" => "pt2hnfxtagc65hnvnz8nb4br27", "aws_region" => "us-east-1", "aws_account_id" => "060314908809",
     "info" => {}, "warnings" => []}
  }

  before { server }

  describe ".assemble" do
    # The test GCP location has no billing rates for VMs, so the target is built on metal.
    let(:make) { -> { described_class.assemble(it, location_id: Location::HETZNER_FSN1_ID, target_vm_size: "standard-2", target_storage_size_gib: 64) } }
    let(:target) { PostgresResource.first(name: "pi-core-prod-bbf9858f") }

    before { allow(Config).to receive(:postgres_service_project_id).and_return(Project.create(name: "pg-service").id) }

    it "creates the target with the source's settings, copies what Clover would not, and points wal-g at the source role" do
      s = make.call(facts)
      expect(target).to have_attributes(superuser_password: "source-pw", trusted_ca_certs: "CA", cert_auth_users: ["chpg_console_admin"], ha_type: "none",
        maintenance_window_start_at: 3, maintenance_window_days_bitmask: 5, user_config: {"max_connections" => "3000"})
      expect(target.init_script.init_script).to eq("echo hi")
      expect(target.target_image_family).to eq("ubuntu-2204")
      expect(target.pg_firewall_rules.map { [it.cidr.to_s, it.port_range.begin, it.description] }).to eq([["10.1.0.0/16", 5432, "office"]])
      expect(target.metric_destinations.map { [it.url, it.username, it.password] }).to eq([["https://m.example.com", "u", "p"]])
      expect(target.log_destinations.map { [it.name, it.type, it.url] }).to eq([["l", "otlp", "https://l.example.com"]])
      expect(s.stack[0]).to include("subject_id" => target.id, "role_arn" => "arn:aws:iam::060314908809:role/clover-migrate-#{target.ubid}",
        "source_version_num" => 180006, "source_extensions" => ["plpgsql", "vector"])
      expect(s.stack[0].to_json).not_to include("source-pw")
      expect(Semaphore.where(strand_id: target.representative_server.id).select_map(:name)).to include("configure", "configure_metrics", "configure_logs")
    end

    it "does not nudge metrics or logs when there are none" do
      make.call(facts.merge("firewall_rules" => [], "metric_destinations" => [], "log_destinations" => []))
      expect(Semaphore.where(strand_id: target.representative_server.id).select_map(:name)).not_to include("configure_metrics", "configure_logs")
    end

    it "leaves nothing behind when a later step fails" do
      rule = {"cidr" => "10.1.0.0/16", "port" => 5432, "description" => "office"}
      expect { make.call(facts.merge("firewall_rules" => [rule, rule])) }.to raise_error(Sequel::ValidationFailed)
      expect(target).to be_nil
      expect(Strand.where(prog: "Postgres::AwsToGcpMigrationTarget").count).to eq(0)
    end

    {"aws_account_id" => "x; rm -rf /", "bucket" => "pt'; rm -rf /", "aws_region" => "us-east-1; reboot", "superuser_password" => ""}.each do |key, bad|
      it "rejects a bad #{key} before creating anything" do
        expect { make.call(facts.merge(key => bad)) }.to raise_error(RuntimeError, /#{key}/)
        expect(target).to be_nil
      end
    end

    {
      "firewall port" => ["firewall_rules", [{"cidr" => "10.0.0.0/8", "port" => 22}], RuntimeError],
      "firewall cidr" => ["firewall_rules", [{"cidr" => "nope", "port" => 5432}], Validation::ValidationFailed],
      "metric url" => ["metric_destinations", [{"url" => "http://m.example.com", "options" => {}}], Validation::ValidationFailed],
      "metric auth" => ["metric_destinations", [{"url" => "https://m.example.com", "username" => "u", "options" => {}}], Validation::ValidationFailed],
      "log options" => ["log_destinations", [{"type" => "otlp", "options" => {"bad" => 1}}], Validation::ValidationFailed],
    }.each do |what, (key, value, error)|
      it "rejects a bad #{what} before creating anything" do
        expect { make.call(facts.merge(key => value)) }.to raise_error(error)
        expect(target).to be_nil
      end
    end
  end

  describe "#before_run" do
    it "exits when the target was deleted" do
      allow(nx).to receive(:postgres_resource).and_return(nil)
      expect { nx.before_run }.to exit({"msg" => "target is gone"})
    end

    it "exits when the target is being destroyed, handing the leases back" do
      nx.hold_lease
      resource.incr_destroy
      expect { nx.before_run }.to exit({"msg" => "target is gone"})
      expect(server.strand.reload.lease).to be < Time.now
      expect(server.timeline.strand.reload.lease).to be < Time.now
    end

    it "leaves a worker's lease alone when handing them back" do
      server.strand.update(lease: Time.now + 120)
      resource.incr_destroy
      expect { nx.before_run }.to exit({"msg" => "target is gone"})
      expect(server.strand.reload.lease).to be > Time.now
    end

    it "exits when the target was destroyed before it had a server" do
      server.destroy
      resource.incr_destroy
      expect { nx.before_run }.to exit({"msg" => "target is gone"})
    end

    it "carries on otherwise" do
      expect { nx.before_run }.not_to raise_error
    end
  end

  describe "lookup by ubid" do
    it "finds this prog's strand, and reports status" do
      refresh_frame(nx, new_values: {"gcp_service_account_id" => "123"})
      expect(described_class.strand(resource.ubid).id).to eq(st.id)
      expect(described_class.status(resource.ubid)).to eq(["wait_target", "123"])
    end

    it "reports nil status once the prog is gone" do
      st.destroy
      expect(described_class.status(resource.ubid)).to be_nil
    end
  end

  describe ".enable_writes" do
    it "wakes the running prog" do
      st
      described_class.enable_writes(resource.ubid)
      expect(Semaphore.where(strand_id: st.id, name: "enable_writes").count).to eq(1)
    end

    it "fails when no target prog runs for the name" do
      expect { described_class.enable_writes(resource.ubid) }.to raise_error(RuntimeError, /no migration target running/)
    end
  end

  describe ".promote" do
    before { st }

    it "stores the LSN and wakes the prog" do
      described_class.promote(resource.ubid, "1A/2B3C4D5E")
      expect(st.reload.stack[0]["promote_lsn"]).to eq("1A/2B3C4D5E")
      expect(Semaphore.where(strand_id: st.id, name: "promote").count).to eq(1)
    end

    it "without an LSN only wakes the prog" do
      described_class.promote(resource.ubid)
      expect(st.reload.stack[0]).not_to have_key("promote_lsn")
      expect(Semaphore.where(strand_id: st.id, name: "promote").count).to eq(1)
    end

    it "fails when no target prog runs for the name" do
      st.destroy
      expect { described_class.promote(resource.ubid, "1A/2B3C4D5E") }.to raise_error(RuntimeError, /no migration target running/)
      expect(Semaphore.where(name: "promote").count).to eq(0)
    end

    it "rejects anything that is not an LSN" do
      expect { described_class.promote(resource.ubid, "0/1'; drop table x") }.to raise_error(RuntimeError, /final_lsn/)
    end
  end

  describe "#wait_target" do
    before do
      server.strand.update(label: "wait")
      resource.strand.update(label: "wait")
    end

    it "waits for the server" do
      server.strand.update(label: "configure")
      expect { nx.wait_target }.to nap(30)
    end

    it "waits for Clover's first backup" do
      expect { nx.wait_target }.to nap(30)
    end

    context "when the server and its first backup are ready" do
      before do
        server.timeline.strand.update(label: "wait")
        server.timeline.update(latest_backup_started_at: Time.now)
      end

      it "pages and waits when the target's PG is older than the source's" do
        expect(target_server).to receive(:_run_query).with("SHOW server_version_num", **pg).and_return("180004\n")
        expect(Clog).to receive(:emit).with("Migration target blocked", {migration: {target: resource.ubid, problem: "target PG 180004 is older than source 180006"}}).and_call_original
        expect { nx.wait_target }.to nap(60 * 60)
        expect(Page.from_tag_parts("PGMigrationBlocked", resource.id).summary).to include("target PG 180004 is older than source 180006")
      end

      it "pages and waits when an extension is missing on the target image" do
        expect(target_server).to receive(:_run_query).with("SHOW server_version_num", **pg).and_return("180006\n")
        expect(target_server).to receive(:_run_query).with("SELECT name FROM pg_available_extensions", **pg).and_return("plpgsql\ncitext")
        expect { nx.wait_target }.to nap(60 * 60)
        expect(Page.from_tag_parts("PGMigrationBlocked", resource.id).summary).to include("extensions missing on the target image: vector")
      end

      it "records the VM's Google identity with no blocked page open" do
        expect(target_server).to receive(:_run_query).with("SHOW server_version_num", **pg).and_return("180006\n")
        expect(target_server).to receive(:_run_query).with("SELECT name FROM pg_available_extensions", **pg).and_return("plpgsql\nvector")
        token = "h.#{Base64.urlsafe_encode64({sub: "1"}.to_json, padding: false)}.s"
        expect(sshable).to receive(:_cmd).with("curl -sf -H 'Metadata-Flavor: Google' #{described_class::METADATA.shellescape}").and_return(token)
        expect { nx.wait_target }.to hop("setup_walg")
        expect(Page.from_tag_parts("PGMigrationBlocked", resource.id)).to be_nil
      end

      it "records the VM's Google identity and resolves an earlier blocked page" do
        page = Prog::PageNexus.assemble("blocked", ["PGMigrationBlocked", resource.id], resource.ubid, resource_id: resource.id).subject
        expect(target_server).to receive(:_run_query).with("SHOW server_version_num", **pg).and_return("180007\n")
        expect(target_server).to receive(:_run_query).with("SELECT name FROM pg_available_extensions", **pg).and_return("plpgsql\nvector\ncitext")
        token = "h.#{Base64.urlsafe_encode64({sub: "106978779128202718591"}.to_json, padding: false)}.s"
        expect(sshable).to receive(:_cmd).with("curl -sf -H 'Metadata-Flavor: Google' #{described_class::METADATA.shellescape}").and_return(token)
        expect(Clog).to receive(:emit).with("Migration target is up; create the source role with this gcp_service_account_id", {migration: {target: resource.ubid, gcp_service_account_id: "106978779128202718591"}}).and_call_original
        expect { nx.wait_target }.to hop("setup_walg")
        expect(nx.gcp_service_account_id).to eq("106978779128202718591")
        expect(Semaphore.where(strand_id: page.id, name: "resolve").count).to eq(1)
      end
    end
  end

  it "#setup_walg installs the wal-g wrapper that keeps the token fresh" do
    expect(sshable).to receive(:_cmd).with("sudo bash -s", stdin: satisfy { |s|
      s.include?("AWS_ROLE_ARN=#{role_arn}") && s.include?("s3://pt2hnfxtagc65hnvnz8nb4br27") && s.include?("find /etc/postgresql/aws-wif-token -mmin -30") &&
        s.include?("umask 077") && s.include?("if [ \"${1:-}\" = backup-fetch ]") && s.include?("while sleep 1200; do refresh || true; done") && s.include?("pkill -P $loop")
    })
    expect { nx.setup_walg }.to hop("wait_source_role")
  end

  describe "#wait_source_role" do
    it "waits until the source role lets us list backups" do
      expect(sshable).to receive(:_cmd).with("sudo -u postgres /usr/local/bin/walg-mig backup-list").and_raise(Sshable::SshError.new("backup-list", "", "AccessDenied", 1, nil))
      expect(Clog).to receive(:emit).with("Migration target waiting for the source role", {migration: {target: resource.ubid, error: "AccessDenied"}}).and_call_original
      expect { nx.wait_source_role }.to nap(60)
    end

    it "starts the restore once it can" do
      expect(sshable).to receive(:_cmd).with("sudo -u postgres /usr/local/bin/walg-mig backup-list").and_return("base_1")
      expect { nx.wait_source_role }.to hop("start_restore")
    end
  end

  it "#start_restore holds the lease and restores in the background" do
    expect(sshable).to receive(:d_run).with("mig_restore", "sudo", "bash", "-s", stdin: %r{rm -rf /wal/\d+/pg_wal.*backup-fetch.*PostgresSetup.new\(ARGV\[0\]\).after_backup_fetch' \d+.*standby.signal}m)
    expect { nx.start_restore }.to hop("wait_restore")
    expect(server.strand.reload.lease).to be > Time.now + 50 * 60
    expect(server.timeline.strand.reload.lease).to be > Time.now + 50 * 60
  end

  it "waits instead of taking a lease a worker holds right now" do
    server.timeline.strand.update(lease: Time.now + 120)
    other = create_postgres_server(resource: create_postgres_resource(project:, location_id: Location::HETZNER_FSN1_ID)).strand
    other.update(lease: Time.now + 3600)
    held_by_other = other.reload.lease
    expect { nx.start_restore }.to nap(5)
    expect(server.timeline.strand.reload.lease).to be < Time.now + 10 * 60
    expect(other.reload.lease).to eq(held_by_other)
  end

  describe "#wait_restore" do
    it "naps while it runs" do
      expect(sshable).to receive(:d_check).with("mig_restore").and_return("InProgress")
      expect { nx.wait_restore }.to nap(60)
    end

    it "moves on when it succeeded, resolving an earlier failure page" do
      page = Prog::PageNexus.assemble("failed", ["PGMigrationRestoreFailed", resource.id], resource.ubid, resource_id: resource.id).subject
      expect(sshable).to receive(:d_check).with("mig_restore").and_return("Succeeded")
      expect(sshable).to receive(:d_clean).with("mig_restore")
      expect(Clog).to receive(:emit).with("Migration target restored and replaying as a standby", {migration: {target: resource.ubid}}).and_call_original
      expect { nx.wait_restore }.to hop("wait_promote")
      expect(Semaphore.where(strand_id: page.id, name: "resolve").count).to eq(1)
    end

    it "moves on when it succeeded with no failure page open" do
      expect(sshable).to receive(:d_check).with("mig_restore").and_return("Succeeded")
      expect(sshable).to receive(:d_clean).with("mig_restore")
      expect { nx.wait_restore }.to hop("wait_promote")
      expect(Page.from_tag_parts("PGMigrationRestoreFailed", resource.id)).to be_nil
    end

    it "retries a failed restore without paging the first time" do
      expect(sshable).to receive(:d_check).with("mig_restore").and_return("Failed")
      expect(sshable).to receive(:d_clean).with("mig_restore")
      expect { nx.wait_restore }.to hop("start_restore")
      expect(Page.from_tag_parts("PGMigrationRestoreFailed", resource.id)).to be_nil
    end

    it "retries, and pages on the third failure" do
      nx.restore_try_count = 2
      expect(sshable).to receive(:d_check).with("mig_restore").and_return("Failed")
      expect(sshable).to receive(:d_clean).with("mig_restore")
      expect { nx.wait_restore }.to hop("start_restore")
      expect(Page.from_tag_parts("PGMigrationRestoreFailed", resource.id)).not_to be_nil
    end
  end

  describe "#wait_promote" do
    let(:cat_marker) { "sudo -u postgres /usr/local/bin/walg-mig st cat migration/#{resource.ubid}/final_lsn" }
    let(:put_promoting) { "printf %s 2/1F11C538 | sudo -u postgres /usr/local/bin/walg-mig st put -s -f --no-compress --no-encrypt migration/#{resource.ubid}/promoting" }
    let(:lockout) { "sudo postgres/bin/lockout #{server.version}" }
    let(:set_readonly) { "echo 'default_transaction_read_only = on' | sudo tee /etc/postgresql/#{server.version}/main/conf.d/999-mig-readonly.conf >/dev/null && sudo -u postgres pg_ctlcluster #{server.version} main reload" }

    it "stays a standby until promote is asked for, even after cutover" do
      expect(sshable).not_to receive(:_cmd)
      expect { nx.wait_promote }.to nap(5 * 60)
      expect(nx.deadline_target).to be_nil
    end

    it "keeps promote pending until the source cuts over" do
      nx.incr_promote
      expect(sshable).to receive(:_cmd).with(cat_marker).and_raise(Sshable::SshError.new("cat", "", "not found", 1, nil))
      expect { nx.wait_promote }.to nap(30)
      expect(Semaphore.where(strand_id: st.id, name: "promote").count).to eq(1)
      expect(nx.deadline_target).to be_nil
    end

    it "promotes locked out and read-only at the LSN the source's cutover left" do
      nx.incr_promote
      expect(sshable).to receive(:_cmd).with(cat_marker).twice.and_return("2/1F11C538\n")
      expect(sshable).to receive(:_cmd).with(put_promoting).ordered
      expect(sshable).to receive(:_cmd).with(lockout).ordered
      expect(sshable).to receive(:_cmd).with(set_readonly).ordered
      expect { nx.wait_promote }.to hop("catch_up")
      expect(nx.promote_lsn).to eq("2/1F11C538")
      expect(nx.deadline_target).to eq("wait_enable_writes")
    end

    it "backs off when a rollback removed the marker while it wrote promoting" do
      nx.incr_promote
      expect(sshable).to receive(:_cmd).with(cat_marker).and_return("2/1F11C538\n", "")
      expect(sshable).to receive(:_cmd).with(put_promoting)
      expect(sshable).to receive(:_cmd).with("sudo -u postgres /usr/local/bin/walg-mig st rm migration/#{resource.ubid}/promoting")
      expect { nx.wait_promote }.to nap(30)
      expect(nx.promote_lsn).to be_nil
      expect(nx.deadline_target).to be_nil
    end

    it "ignores a marker that is not an LSN" do
      nx.incr_promote
      expect(sshable).to receive(:_cmd).with(cat_marker).and_return("0/1'; drop table x")
      expect { nx.wait_promote }.to nap(30)
    end

    it "uses an LSN given to promote without reading the bucket" do
      nx.promote_lsn = "1A/2B3C4D5E"
      nx.incr_promote
      expect(sshable).not_to receive(:_cmd).with(cat_marker)
      expect(sshable).to receive(:_cmd).with(put_promoting.sub("2/1F11C538", "1A/2B3C4D5E"))
      expect(sshable).to receive(:_cmd).with(lockout)
      expect(sshable).to receive(:_cmd).with(set_readonly)
      expect { nx.wait_promote }.to hop("catch_up")
    end
  end

  describe "#catch_up" do
    before { nx.promote_lsn = "1A/2B3C4D5E" }

    it "waits until replay reaches the LSN" do
      expect(target_server).to receive(:_run_query).with("SELECT (pg_wal_lsn_diff(pg_last_wal_replay_lsn(), CAST('1A/2B3C4D5E' AS pg_lsn)) >= 0)", user: "postgres", dbname: "postgres").and_return("f")
      expect { nx.catch_up }.to nap(1)
    end

    it "waits while replay is not consistent yet" do
      expect(target_server).to receive(:_run_query).with("SELECT (pg_wal_lsn_diff(pg_last_wal_replay_lsn(), CAST('1A/2B3C4D5E' AS pg_lsn)) >= 0)", user: "postgres", dbname: "postgres").and_return("")
      expect { nx.catch_up }.to nap(1)
    end

    it "promotes once caught up" do
      expect(target_server).to receive(:_run_query).with("SELECT (pg_wal_lsn_diff(pg_last_wal_replay_lsn(), CAST('1A/2B3C4D5E' AS pg_lsn)) >= 0)", user: "postgres", dbname: "postgres").and_return("t")
      expect(target_server).to receive(:_run_query).with("SELECT pg_promote(false)", user: "postgres", dbname: "postgres")
      expect { nx.catch_up }.to hop("wait_promoted")
    end
  end

  describe "#wait_promoted" do
    it "waits until out of recovery" do
      expect(target_server).to receive(:_run_query).with("SELECT pg_is_in_recovery()", user: "postgres", dbname: "postgres").and_return("t")
      expect { nx.wait_promoted }.to nap(1)
    end

    it "hands the server back to Clover" do
      nx.hold_lease
      expect(target_server).to receive(:_run_query).with("SELECT pg_is_in_recovery()", user: "postgres", dbname: "postgres").and_return("f")
      expect(sshable).to receive(:_cmd).with("sudo rm -f /etc/postgresql/#{server.version}/main/conf.d/999-mig-recovery.conf && sudo -u postgres pg_ctlcluster #{server.version} main reload")
      expect(Clog).to receive(:emit).with("Migration target promoted and handed back to Clover", {migration: {target: resource.ubid, promote_lsn: nil}}).and_call_original
      expect { nx.wait_promoted }.to hop("wait_enable_writes")
      expect(server.strand.reload.lease).to be < Time.now
      expect(server.timeline.strand.reload.lease).to be < Time.now
      expect(Semaphore.where(strand_id: server.timeline.id, name: "take_backup_for_converge").count).to eq(1)
      expect(Semaphore.where(strand_id: server.id, name: "update_superuser_password").count).to eq(0)
    end
  end

  describe "#wait_enable_writes" do
    it "stays read-only until told" do
      expect(sshable).not_to receive(:_cmd)
      expect { nx.wait_enable_writes }.to nap(5 * 60)
    end

    it "lets clients back in and turns writes on, then sets the superuser password" do
      nx.incr_enable_writes
      expect(sshable).to receive(:_cmd).with("sudo rm -f /etc/postgresql/#{server.version}/main/conf.d/999-mig-readonly.conf && sudo -u postgres pg_ctlcluster #{server.version} main reload")
      expect(Clog).to receive(:emit).with("Migration target accepts writes", {migration: {target: resource.ubid}}).and_call_original
      expect { nx.wait_enable_writes }.to hop("wait_first_backup")
      expect(Semaphore.where(strand_id: server.id).select_map(:name).sort).to eq(%w[configure update_superuser_password])
      expect(Semaphore.where(strand_id: st.id, name: "enable_writes").count).to eq(0)
    end
  end

  describe "#wait_first_backup" do
    before { nx.promoted_at = (Time.now - 60).to_s }

    it "waits for a backup taken after promote" do
      server.timeline.strand.update(label: "wait")
      server.timeline.update(latest_backup_started_at: Time.now - 120)
      expect { nx.wait_first_backup }.to nap(60)
    end

    it "cleans up once there is one" do
      server.timeline.strand.update(label: "wait")
      server.timeline.update(latest_backup_started_at: Time.now)
      expect(sshable).to receive(:_cmd).with("sudo rm -rf /etc/postgresql/aws-wif-token /etc/postgresql/wal-g-mig.env /usr/local/bin/walg-mig /dat/#{server.version}/data.clover-empty")
      expect { nx.wait_first_backup }.to exit({"msg" => "migrated #{resource.ubid}"})
    end
  end
end
