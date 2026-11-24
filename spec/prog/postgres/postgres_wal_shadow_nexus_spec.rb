# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Prog::Postgres::PostgresWalShadowNexus do
  subject(:nx) { described_class.new(st) }

  let(:project) { Project.create(name: "test-project") }
  let(:location_id) { Location::HETZNER_FSN1_ID }
  let(:postgres_resource) { create_postgres_resource(project:, location_id:) }
  let(:postgres_server) { create_postgres_server(resource: postgres_resource) }
  let(:st) { described_class.assemble(postgres_resource.id, ch_config: "[ch]\nurl = \"h\"\n") }
  let(:ws) { st.subject }
  let(:sshable) {
    postgres_server
    nx.postgres_resource.representative_server.vm.sshable
  }
  let(:vm_strand) { Prog::Vm::Nexus.assemble_with_sshable(project.id, sshable_unix_user: "ubi", location_id:) }
  let(:vm_sshable) { nx.vm.sshable }
  let(:ctl_status_cmd) { "sudo -u postgres walshadow-stream ctl status" }
  let(:daemon_detail_cmd) { "sudo systemctl show -p SubState -p Result -p NRestarts walshadow && sudo journalctl -u walshadow -n 50 --no-pager -o cat" }
  let(:base_config_cmd) { "sudo install -d /etc/walshadow && sudo install -d -o postgres -g postgres /etc/walshadow/ch-config.d && sudo install -m 600 -o postgres -g postgres /dev/null /etc/walshadow/ch-config.toml && sudo tee /etc/walshadow/ch-config.toml > /dev/null" }
  let(:api_config_cmd) { "sudo install -m 600 -o postgres -g postgres /dev/null /etc/walshadow/ch-config.d/50-api.toml && sudo tee /etc/walshadow/ch-config.d/50-api.toml > /dev/null" }
  let(:backup_config_cmd) { "sudo install -m 600 -o postgres -g postgres /dev/null /etc/walshadow/ch-config.d/10-backup.toml && sudo tee /etc/walshadow/ch-config.d/10-backup.toml > /dev/null" }
  let(:certificate_commands) do
    [
      ["sudo install -m 640 -g cert_readers /dev/null /etc/ssl/certs/server-ca.crt.tmp && sudo tee /etc/ssl/certs/server-ca.crt.tmp > /dev/null && sudo mv /etc/ssl/certs/server-ca.crt.tmp /etc/ssl/certs/server-ca.crt", {stdin: "root_cert_1\nroot_cert_2"}],
      ["sudo install -m 640 -g cert_readers /dev/null /etc/ssl/certs/client.crt.tmp && sudo tee /etc/ssl/certs/client.crt.tmp > /dev/null && sudo mv /etc/ssl/certs/client.crt.tmp /etc/ssl/certs/client.crt", {stdin: "client_cert"}],
      ["sudo install -m 640 -g cert_readers /dev/null /etc/ssl/certs/client.key.tmp && sudo tee /etc/ssl/certs/client.key.tmp > /dev/null && sudo mv /etc/ssl/certs/client.key.tmp /etc/ssl/certs/client.key", {stdin: "client_cert_key", log: false}],
    ]
  end

  describe ".assemble" do
    it "creates a postgres_wal_shadow model and strand pointed at it" do
      expect(st.prog).to eq "Postgres::PostgresWalShadowNexus"
      expect(st.label).to eq "start"
      expect(st.parent_id).to eq postgres_resource.id
      expect(st.stack.first).to eq({"vm_size" => "standard-2", "storage_size_gib" => PostgresWalShadow::DEFAULT_STORAGE_SIZE_GIB})
      expect(st.id).to eq ws.id
      expect(ws).to be_a PostgresWalShadow
      expect(ws.project_id).to eq project.id
      expect(ws.postgres_resource_id).to eq postgres_resource.id
      expect(ws.base_ch_config).to eq "[ch]\nurl = \"h\"\n"
      expect(ws.image_family).to eq postgres_resource.target_image_family
    end

    it "records the resource's target image family" do
      postgres_resource.update(target_image_family: "ubuntu-2604")
      expect(described_class.assemble(postgres_resource.id, ch_config: "[ch]\n").subject.image_family).to eq "ubuntu-2604"
    end

    it "never sizes the shadow below the family minimum" do
      postgres_resource.update(target_vm_size: "burstable-2")
      expect(described_class.assemble(postgres_resource.id, ch_config: "[ch]\n").stack.first["vm_size"]).to eq "burstable-2"
      expect(PostgresWalShadow.vm_size_option("burstable-2").vcpus).to eq PostgresWalShadow::MIN_VCPUS
    end

    describe "on aws" do
      let(:location_id) { Location[name: "us-east-1"].id }

      it "steps down to a quarter of the source and moves to the instance-store 'd' family when it is billable" do
        postgres_resource.update(target_vm_size: "m8g.16xlarge")
        expect(described_class.assemble(postgres_resource.id, ch_config: "[ch]\n").stack.first["vm_size"]).to eq "m8gd.4xlarge"
      end

      it "refuses a source whose instance-store counterpart isn't billable at the location" do
        postgres_resource.update(target_vm_size: "m8g.16xlarge")
        allow(BillingRate).to receive(:from_resource_properties).and_call_original
        expect(BillingRate).to receive(:from_resource_properties).with("VmVCpu", "m8gd", "us-east-1").and_return(nil)
        expect { described_class.assemble(postgres_resource.id, ch_config: "[ch]\n") }.to raise_error(Validation::ValidationFailed) { |e|
          expect(e.details).to eq({location: "Resource family m8g is not available in location #{Location[location_id].display_name}"})
        }
      end

      it "keeps a source family that already has an instance store" do
        postgres_resource.update(target_vm_size: "m8gd.16xlarge")
        expect(described_class.assemble(postgres_resource.id, ch_config: "[ch]\n").stack.first["vm_size"]).to eq "m8gd.4xlarge"
      end

      it "rejects an explicit size whose family has no instance store" do
        allow(BillingRate).to receive(:from_resource_properties).and_call_original
        expect(BillingRate).to receive(:from_resource_properties).with("VmVCpu", "m8g", "us-east-1").and_return(instance_double(BillingRate))
        expect { described_class.assemble(postgres_resource.id, ch_config: "[ch]\n", vm_size: "m8g.xlarge") }.to raise_error(Validation::ValidationFailed) { |e|
          expect(e.details).to eq({vm_size: "\"m8g.xlarge\" has no instance store for walshadow state"})
        }
      end
    end

    describe "on gcp" do
      let(:location_id) { Location[name: "gcp-us-east4"].id }

      it "matches an arm source" do
        postgres_resource.update(target_vm_size: "c4a-standard-lssd-32")
        expect(described_class.assemble(postgres_resource.id, ch_config: "[ch]\n").stack.first["vm_size"]).to eq "c4a-standard-lssd-32"
      end

      it "keeps an arm source's memory ratio" do
        postgres_resource.update(target_vm_size: "c4a-highmem-lssd-64")
        expect(described_class.assemble(postgres_resource.id, ch_config: "[ch]\n").stack.first["vm_size"]).to eq "c4a-highmem-lssd-64"
      end

      it "steps an x64 source down to a quarter in n2-standard" do
        postgres_resource.update(target_vm_size: "c4-standard-lssd-16")
        expect(described_class.assemble(postgres_resource.id, ch_config: "[ch]\n").stack.first["vm_size"]).to eq "n2-standard-2xlssd-4"
      end

      it "sends an x64 highmem source to n2-standard as well" do
        postgres_resource.update(target_vm_size: "c4d-highmem-lssd-64")
        expect(described_class.assemble(postgres_resource.id, ch_config: "[ch]\n").stack.first["vm_size"]).to eq "n2-standard-2xlssd-16"
      end

      it "floors to the largest n2 rung at or below the quarter" do
        postgres_resource.update(target_vm_size: "c4-standard-lssd-96")
        expect(described_class.assemble(postgres_resource.id, ch_config: "[ch]\n").stack.first["vm_size"]).to eq "n2-standard-2xlssd-16"
      end

      it "quarters within the source family when n2 isn't billable at the location" do
        postgres_resource.update(target_vm_size: "c4-standard-lssd-16")
        allow(BillingRate).to receive(:from_resource_properties).and_call_original
        expect(BillingRate).to receive(:from_resource_properties).with("VmVCpu", "n2-standard-2xlssd", "gcp-us-east4").and_return(nil)
        expect(described_class.assemble(postgres_resource.id, ch_config: "[ch]\n").stack.first["vm_size"]).to eq "c4-standard-lssd-4"
      end

      it "accepts an explicit gcp size" do
        st = described_class.assemble(postgres_resource.id, ch_config: "[ch]\n", vm_size: "c4a-standard-lssd-8")
        expect(st.stack.first["vm_size"]).to eq "c4a-standard-lssd-8"
      end

      it "rejects an explicit size from another provider" do
        expect { described_class.assemble(postgres_resource.id, ch_config: "[ch]\n", vm_size: "m8gd.xlarge") }.to raise_error(Validation::ValidationFailed) { |e|
          expect(e.details).to eq({location: "Resource family m8gd is not available in location #{Location[location_id].display_name}"})
        }
      end
    end

    it "accepts an explicit size and data volume size" do
      st = described_class.assemble(postgres_resource.id, ch_config: "[ch]\n", vm_size: "standard-4", storage_size_gib: 60)
      expect(st.stack.first["vm_size"]).to eq "standard-4"
      expect(st.stack.first["storage_size_gib"]).to eq 60
    end

    it "defaults the data volume size" do
      st = described_class.assemble(postgres_resource.id, ch_config: "[ch]\n", vm_size: "standard-4")
      expect(st.stack.first["storage_size_gib"]).to eq PostgresWalShadow::DEFAULT_STORAGE_SIZE_GIB
    end

    it "rejects a cloud size at a metal location" do
      expect { described_class.assemble(postgres_resource.id, ch_config: "[ch]\n", vm_size: "m8gd.xlarge") }.to raise_error(Validation::ValidationFailed) { |e|
        expect(e.details).to eq({location: "Resource family m8gd is not available in location #{Location[location_id].display_name}"})
      }
    end

    it "rejects an unknown size" do
      expect {
        described_class.assemble(postgres_resource.id, ch_config: "[ch]\n", vm_size: "m9gd.nope")
      }.to raise_error Validation::ValidationFailed, "Validation failed for following fields: size"
    end

    it "rejects ch_config without a [ch] table" do
      expect {
        described_class.assemble(postgres_resource.id, ch_config: "url = \"h\"\n")
      }.to raise_error Validation::ValidationFailed, "Validation failed for following fields: ch_config"
    end

    it "accepts a [source] section" do
      st = described_class.assemble(postgres_resource.id, ch_config: "[ch]\n[source]\ndbname = \"app\"\n")
      expect(st.subject.base_ch_config).to eq "[ch]\n[source]\ndbname = \"app\"\n"
    end

    it "rejects ch_config that is not valid TOML" do
      expect {
        described_class.assemble(postgres_resource.id, ch_config: "[ch\nurl = ")
      }.to raise_error Validation::ValidationFailed, "Validation failed for following fields: ch_config"
    end

    it "fails without existing resource" do
      expect {
        described_class.assemble(SecureRandom.uuid, ch_config: "")
      }.to raise_error RuntimeError, "No existing PostgresResource"
    end

    it "fails when a walshadow already exists" do
      st
      expect {
        described_class.assemble(postgres_resource.id, ch_config: "")
      }.to raise_error RuntimeError, "walshadow already exists for this PostgresResource"
    end
  end

  describe ".update_config" do
    it "replaces base_ch_config and increments update_config" do
      described_class.update_config(ws, "[ch]\nurl = \"h2\"\n")
      expect(ws.reload.base_ch_config).to eq "[ch]\nurl = \"h2\"\n"
      expect(Semaphore.where(strand_id: ws.id, name: "update_config").count).to eq 1
    end
  end

  describe "#before_run" do
    it "hops to destroy when destroy semaphore is set" do
      nx.incr_destroy
      expect { nx.before_run }.to hop("destroy")
    end

    it "does not hop while destroying" do
      nx.incr_destroy
      st.update(label: "destroy")
      expect { nx.before_run }.not_to hop("destroy")
    end

    it "hops to restart once the daemon config is written" do
      nx.incr_restart
      st.update(label: "start_daemon")
      expect { nx.before_run }.to hop("restart")
      expect(nx.strand.stack.first["deadline_target"]).to eq("wait")
    end

    it "drops restart before the daemon config is written" do
      nx.incr_restart
      st.update(label: "wait_vm")
      expect { nx.before_run }.not_to hop("restart")
      expect(Semaphore.where(strand_id: ws.id, name: "restart")).to be_empty
    end
  end

  describe "#restart" do
    it "stops the daemon, wipes its state and rewrites config" do
      st.update(label: "restart")
      ws.update(vm_id: vm_strand.id)
      expect(vm_sshable).to receive(:_cmd).with("sudo systemctl daemon-reload && sudo systemctl stop walshadow && sudo find /var/lib/walshadow -mindepth 1 -delete")
      expect { nx.restart }.to hop("write_config")
    end

    it "resolves switchover gate timeout page" do
      ws.update(vm_id: vm_strand.id)
      Prog::PageNexus.assemble("Walshadow switchover gate did not open before promotion on #{ws.ubid}", ["WalShadowSwitchoverGateTimeout", ws.id], ws.ubid, resource_id: ws.id)
      page = Page.active.first
      expect(vm_sshable).to receive(:_cmd).with("sudo systemctl daemon-reload && sudo systemctl stop walshadow && sudo find /var/lib/walshadow -mindepth 1 -delete")
      expect { nx.restart }.to hop("write_config")
      expect(SemSnap.new(page.id).set?("resolve")).to be true
    end
  end

  describe "#start" do
    it "hops when wal_level is logical" do
      expect(sshable).to receive(:_cmd).with("PGOPTIONS='-c statement_timeout=60s' psql -U postgres -d postgres -t --csv -v 'ON_ERROR_STOP=1'", stdin: "SHOW wal_level").and_return("logical\n")
      expect { nx.start }.to hop("create_vm")
    end

    it "fails otherwise" do
      expect(sshable).to receive(:_cmd).with("PGOPTIONS='-c statement_timeout=60s' psql -U postgres -d postgres -t --csv -v 'ON_ERROR_STOP=1'", stdin: "SHOW wal_level").and_return("replica\n")
      expect { nx.start }.to raise_error RuntimeError, "walshadow requires wal_level=logical, got replica; set via user_config and restart servers first"
    end
  end

  describe "#create_vm" do
    let(:postgres_project) { Project.create(name: "postgres-service-project") }
    let(:internal_firewall) { Firewall.create(name: "#{postgres_resource.ubid}-internal-firewall", location_id:, project: postgres_project) }

    before do
      allow(Config).to receive(:postgres_service_project_id).and_return(postgres_project.id)
      internal_firewall
    end

    it "assembles VM in resource's subnet and hops" do
      postgres_server
      aws_location = Location[name: "us-east-1"]
      postgres_resource.update(location_id: aws_location.id, target_vm_size: "m8gd.xlarge")
      PgWalshadowAwsAmi.create(aws_location_name: aws_location.name, pg_version: postgres_resource.representative_server.version, arch: "arm64", aws_ami_id: "ami-0123", family: ws.image_family)
      subnet = PrivateSubnet.create(
        name: "pg-subnet", project_id: project.id, location_id: aws_location.id,
        net4: "172.0.0.0/26", net6: "fdfa:b5aa:14a3:4a3d::/64",
      )
      postgres_resource.update(private_subnet_id: subnet.id)
      refresh_frame(nx, new_values: {"vm_size" => "m8gd.large", "storage_size_gib" => 60})
      vm_strand
      expect(Prog::Vm::Nexus).to receive(:assemble_with_sshable).with(
        project.id,
        sshable_unix_user: "ubi",
        location_id: aws_location.id,
        name: "#{postgres_resource.ubid}-pw",
        size: "m8gd.large",
        arch: "arm64",
        boot_image: "ami-0123",
        private_subnet_id: subnet.id,
        enable_ip4: true,
        use_separate_management_nic: true,
        storage_volumes: [
          {encrypted: true, size_gib: Config.postgres_boot_disk_size_gib},
          {encrypted: true, size_gib: 60},
        ],
      ).and_return(vm_strand)
      expect { nx.create_vm }.to hop("wait_vm")
      expect(ws.reload.vm_id).to eq vm_strand.id
      expect(ws.vm.vm_firewalls).to contain_exactly(internal_firewall)
    end

    it "resolves the boot image from the gce catalog on gcp locations" do
      postgres_server
      postgres_resource.update(location_id: Location[name: "gcp-us-central1"].id)
      PgWalshadowGceImage.create(gce_image_name: "ws-img", arch: "arm64", pg_versions: [nx.pg_version], family: ws.image_family)
      allow(Config).to receive(:postgres_gce_image_gcp_project_id).and_return("p")
      subnet = PrivateSubnet.create(
        name: "pg-subnet-gcp", project_id: project.id, location_id:,
        net4: "172.0.1.0/26", net6: "fdfa:b5aa:14a3:4a3e::/64",
      )
      postgres_resource.update(private_subnet_id: subnet.id)
      refresh_frame(nx, new_values: {"vm_size" => "m8gd.large", "storage_size_gib" => 60})
      vm_strand
      expect(Prog::Vm::Nexus).to receive(:assemble_with_sshable).with(project.id, hash_including(boot_image: "projects/p/global/images/ws-img")).and_return(vm_strand)
      expect { nx.create_vm }.to hop("wait_vm")
    end

    it "refuses to boot a walshadow for a metal-hosted resource" do
      postgres_server
      expect { nx.create_vm }.to raise_error("walshadow is not supported for metal-hosted PostgreSQL resources")
    end
  end

  describe "#wait_vm" do
    before { ws.update(vm_id: vm_strand.id) }

    it "naps until vm is ready" do
      expect { nx.wait_vm }.to nap(5)
    end

    it "hops when vm is ready" do
      vm_strand.update(label: "wait")
      expect { nx.wait_vm }.to hop("attach_backup_policy")
    end
  end

  describe "#attach_backup_policy" do
    it "hops to rhizome bootstrap" do
      expect { nx.attach_backup_policy }.to hop("bootstrap_rhizome")
    end
  end

  describe "#bootstrap_rhizome" do
    it "buds BootstrapRhizome for the postgres folder against vm and hops" do
      ws.update(vm_id: vm_strand.id)
      expect { nx.bootstrap_rhizome }.to hop("wait_bootstrap_rhizome")
      expect(st.children.map { |c| [c.prog, c.stack.first] }).to eq [
        ["BootstrapRhizome", {"subject_id" => vm_strand.id, "target_folder" => "postgres", "user" => "ubi", "no_bundler_install" => true}],
      ]
    end
  end

  describe "#wait_bootstrap_rhizome" do
    it "hops when bootstrap is complete" do
      expect { nx.wait_bootstrap_rhizome }.to hop("mount_instance_store")
    end

    it "naps while bootstrap is in progress" do
      Strand.create(parent_id: st.id, prog: "BootstrapRhizome", label: "start", stack: [{}], lease: Time.now + 10)
      expect { nx.wait_bootstrap_rhizome }.to nap(5)
    end
  end

  describe "#mount_instance_store" do
    before { ws.update(vm_id: vm_strand.id) }

    it "cleans the daemonizer unit and hops when succeeded" do
      expect(vm_sshable).to receive(:_cmd).with("common/bin/daemonizer2 check mount_walshadow_instance_store").and_return("Succeeded")
      expect(vm_sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean mount_walshadow_instance_store")
      expect { nx.mount_instance_store }.to hop("run_init_script")
    end

    ["Failed", "NotStarted"].each do |state|
      it "runs the mount script when #{state}" do
        expect(vm_sshable).to receive(:_cmd).with("common/bin/daemonizer2 check mount_walshadow_instance_store").and_return(state)
        expect(vm_sshable).to receive(:_cmd).with("common/bin/daemonizer2 run mount_walshadow_instance_store #{["sudo", "postgres/bin/mount-walshadow-instance-store", "/var/lib/walshadow"].shelljoin}", stdin: nil, log: true)
        expect { nx.mount_instance_store }.to nap(5)
      end
    end

    it "naps while in progress" do
      expect(vm_sshable).to receive(:_cmd).with("common/bin/daemonizer2 check mount_walshadow_instance_store").and_return("InProgress")
      expect { nx.mount_instance_store }.to nap(5)
    end
  end

  describe "#run_init_script" do
    before { ws.update(vm_id: vm_strand.id) }

    it "hops to install_packages without an init script" do
      expect { nx.run_init_script }.to hop("install_packages")
    end

    ["Failed", "NotStarted"].each do |state|
      it "runs the init script with walshadow role when #{state}" do
        PostgresInitScript.create_with_id(postgres_resource, init_script: "echo a\r\necho b")
        expect(vm_sshable).to receive(:_cmd).with("common/bin/daemonizer2 check run_init_script").and_return(state)
        expect(vm_sshable).to receive(:_cmd).with("sudo tee postgres/bin/init_script.sh > /dev/null", stdin: "echo a\necho b")
        expect(vm_sshable).to receive(:_cmd).with("sudo chmod +x postgres/bin/init_script.sh")
        expect(vm_sshable).to receive(:_cmd).with("common/bin/daemonizer2 run run_init_script #{["./postgres/bin/init_script.sh", "walshadow"].shelljoin}", stdin: postgres_resource.name, log: true)
        expect { nx.run_init_script }.to nap(5)
      end
    end

    it "naps while in progress" do
      PostgresInitScript.create_with_id(postgres_resource, init_script: "echo a")
      expect(vm_sshable).to receive(:_cmd).with("common/bin/daemonizer2 check run_init_script").and_return("InProgress")
      expect { nx.run_init_script }.to nap(5)
    end

    it "hops to install_packages when succeeded" do
      PostgresInitScript.create_with_id(postgres_resource, init_script: "echo a")
      expect(vm_sshable).to receive(:_cmd).with("common/bin/daemonizer2 check run_init_script").and_return("Succeeded")
      expect { nx.run_init_script }.to hop("install_packages")
    end
  end

  describe "#install_packages" do
    before { ws.update(vm_id: vm_strand.id) }

    it "cleans the daemonizer unit and hops when succeeded" do
      expect(vm_sshable).to receive(:_cmd).with("common/bin/daemonizer2 check install_postgresql_packages").and_return("Succeeded")
      expect(vm_sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean install_postgresql_packages")
      expect { nx.install_packages }.to hop("write_config")
    end

    ["Failed", "NotStarted"].each do |state|
      it "installs cached packages for source version when #{state}" do
        expect(vm_sshable).to receive(:_cmd).with("common/bin/daemonizer2 check install_postgresql_packages").and_return(state)
        expect(vm_sshable).to receive(:_cmd).with("common/bin/daemonizer2 run install_postgresql_packages #{["sudo", "install-postgresql-packages", postgres_server.version].shelljoin}", stdin: nil, log: true)
        expect { nx.install_packages }.to nap(5)
      end
    end

    it "naps while in progress" do
      expect(vm_sshable).to receive(:_cmd).with("common/bin/daemonizer2 check install_postgresql_packages").and_return("InProgress")
      expect { nx.install_packages }.to nap(5)
    end
  end

  describe "#unit_file" do
    it "configures ubi_replication certificate authentication and pg PATH" do
      postgres_server
      expect(nx.unit_file).to eq <<~UNIT
        [Unit]
        Description=walshadow catalog-replay daemon
        Wants=network-online.target
        After=network-online.target
        StartLimitIntervalSec=0

        [Service]
        User=postgres
        RuntimeDirectory=walshadow
        Environment=PATH=/usr/lib/postgresql/18/bin:/usr/bin:/bin
        Environment=WALSHADOW_SOURCE_HOST=#{postgres_server.vm.private_ipv4_string}
        Environment=WALSHADOW_SOURCE_SSLMODE=verify-ca
        Environment=PGSSLCERT=/etc/ssl/certs/client.crt
        Environment=PGSSLKEY=/etc/ssl/certs/client.key
        Environment=PGSSLROOTCERT=/etc/ssl/certs/server-ca.crt
        ExecStartPre=+/usr/bin/install -d -o postgres -g postgres /var/lib/walshadow /var/lib/walshadow/out /var/lib/walshadow/spill
        ExecStartPre=+/usr/bin/install -d -o postgres -g postgres -m 700 /var/lib/walshadow/shadow-data
        ExecStart=/usr/local/bin/walshadow-run
        ExecReload=/bin/kill -HUP $MAINPID
        Restart=always
        RestartSec=5
        KillMode=control-group

        [Install]
        WantedBy=multi-user.target
      UNIT
    end

    it "omits the root cert for publicly signed certificates so walshadow uses its webpki bundle" do
      postgres_server
      postgres_resource.update(root_cert_1: nil, root_cert_2: nil)

      expect(nx.unit_file).not_to include("PGSSLROOTCERT")
    end
  end

  describe "#write_certificates" do
    it "omits server CA bundle when source uses publicly signed certificates" do
      ws.update(vm_id: vm_strand.id)
      postgres_resource.update(root_cert_1: nil, root_cert_2: nil)
      certificate_commands.drop(1).each { |command, args| expect(vm_sshable).to receive(:_cmd).with(command, **args).ordered }

      nx.write_certificates
    end
  end

  describe "#configure_otel" do
    before { ws.update(vm_id: vm_strand.id) }

    it "skips straight to wait when otlp export is disabled" do
      allow(Config).to receive(:postgres_otel_otlp_export_enabled).and_return(false)
      expect { nx.configure_otel }.to hop("wait")
    end

    it "consumes a pending request, so a restart's own pass needs no second one" do
      allow(Config).to receive(:postgres_otel_otlp_export_enabled).and_return(false)
      nx.incr_configure_otel
      expect { nx.configure_otel }.to hop("wait")
      expect(Semaphore.where(strand_id: ws.id, name: "configure_otel")).to be_empty
    end

    it "skips straight to wait when the location has no otel destination" do
      allow(Config).to receive(:postgres_otel_otlp_export_enabled).and_return(true)
      expect { nx.configure_otel }.to hop("wait")
    end

    context "with otlp export enabled and a destination" do
      let(:destination) { instance_double(OtelOtlpDestination, logs_endpoint: "https://logs.example:4317", metrics_endpoint: "https://metrics.example:4317") }

      before do
        postgres_server
        allow(Config).to receive(:postgres_otel_otlp_export_enabled).and_return(true)
        allow(nx.postgres_wal_shadow).to receive(:otel_otlp_destination).and_return(destination)
      end

      it "writes the config from the control plane, enables the agents and hops to wait" do
        expect(vm_sshable).to receive(:_cmd).with("sudo -u otelcol tee /home/otelcol/otel-config-override.yaml > /dev/null", stdin: WalshadowOtelConfig.new(**nx.otel_config_params).to_config)
        expect(vm_sshable).to receive(:_cmd).with("sudo -u otelcol tee /home/otelcol/otel-config.yaml > /dev/null", stdin: WalshadowOtelConfig.base_config)
        expect(vm_sshable).to receive(:_cmd).with("sudo systemctl enable --now node_exporter")
        expect(vm_sshable).to receive(:_cmd).with("sudo systemctl enable --now otelcol-contrib")
        expect(vm_sshable).to receive(:_cmd).with("sudo systemctl reload otelcol-contrib || sudo systemctl restart otelcol-contrib")
        expect { nx.configure_otel }.to hop("wait")
      end

      it "builds otel_config_params from the destination and resource" do
        allow(Config).to receive(:postgres_otel_otlp_export_jwt_oidc_provider_id).and_return(nil)
        params = nx.otel_config_params
        expect(params).to include(
          instance: ws.ubid,
          postgres_server_ubid: postgres_resource.representative_server.ubid,
          postgres_resource_ubid: postgres_resource.ubid,
          logs_endpoint: "https://logs.example:4317",
          metrics_endpoint: "https://metrics.example:4317",
          auth: false,
        )
      end
    end
  end

  describe "#write_otel_token" do
    let(:oidc_provider) {
      OidcProvider.create(
        display_name: "test-provider", url: "https://test-auth.example.com/",
        authorization_endpoint: "/authorize", token_endpoint: "/oauth/token",
        userinfo_endpoint: "/userinfo", jwks_uri: "https://test-auth.example.com/.well-known/jwks.json",
        client_id: "test-client-id", client_secret: "test-client-secret",
      )
    }

    before do
      ws.update(vm_id: vm_strand.id)
      allow(Config).to receive(:postgres_otel_otlp_export_jwt_oidc_provider_id).and_return(oidc_provider.id)
      OtelOtlpDestination.create_with_id(postgres_resource.location, otlp_data_endpoint: "https://otel.example.com:4317", otlp_arrow_endpoint: "https://otel.example.com:4317", logs_endpoint: "https://otel.example.com:4317", metrics_endpoint: "https://otel.example.com:4317", auth_audience: "https://otel.example.com:4317")
    end

    it "returns early when OIDC provider is not configured" do
      allow(Config).to receive(:postgres_otel_otlp_export_jwt_oidc_provider_id).and_return(nil)
      expect(Excon).not_to receive(:post)
      nx.write_otel_token(ws)
    end

    it "fetches a token with audience + metadata and writes it" do
      server = postgres_server
      allow(Config).to receive(:postgres_otel_otlp_export_additional_metadata_field).and_return("aws_client_metadata")
      metadata_json = nil
      stub_request(:post, "https://test-auth.example.com/oauth/token")
        .with { |req|
          params = URI.decode_www_form(req.body).to_h
          metadata_json = JSON.parse(params["aws_client_metadata"]) if params["aws_client_metadata"]
          params["grant_type"] == "client_credentials" && params["audience"] == "https://otel.example.com:4317"
        }
        .to_return(status: 200, body: JSON.generate({"access_token" => "test-token"}))
      expect(vm_sshable).to receive(:write_file).with("/home/otelcol/otlp-export.token", "test-token", user: "otelcol")
      expect(vm_sshable).to receive(:_cmd).with("sudo chmod 600 /home/otelcol/otlp-export.token")
      expect(vm_sshable).to receive(:_cmd).with("sudo systemctl reload otelcol-contrib || sudo systemctl restart otelcol-contrib")
      nx.write_otel_token(ws)
      expect(metadata_json).to include("postgres_server_id" => server.ubid, "postgres_server_role" => "walshadow", "postgres_wal_shadow_id" => ws.ubid, "postgres_resource_id" => postgres_resource.ubid, "postgres_resource_uuid" => postgres_resource.id)
    end

    it "omits audience when the destination is gone" do
      postgres_resource.location.otel_otlp_destination.destroy
      stub_request(:post, "https://test-auth.example.com/oauth/token")
        .with { |req| !URI.decode_www_form(req.body).to_h.key?("audience") }
        .to_return(status: 200, body: JSON.generate({"access_token" => "test-token"}))
      expect(vm_sshable).to receive(:write_file).with("/home/otelcol/otlp-export.token", "test-token", user: "otelcol")
      expect(vm_sshable).to receive(:_cmd).with("sudo chmod 600 /home/otelcol/otlp-export.token")
      expect(vm_sshable).to receive(:_cmd).with("sudo systemctl reload otelcol-contrib || sudo systemctl restart otelcol-contrib")
      nx.write_otel_token(ws)
    end

    it "raises when the configured OIDC provider does not exist" do
      allow(Config).to receive(:postgres_otel_otlp_export_jwt_oidc_provider_id).and_return(SecureRandom.uuid)
      expect { nx.write_otel_token(ws) }.to raise_error(/does not correspond to an existing OidcProvider/)
    end

    it "raises when the OAuth response has no access_token" do
      stub_request(:post, "https://test-auth.example.com/oauth/token").to_return(status: 200, body: JSON.generate({"token_type" => "Bearer"}))
      expect { nx.write_otel_token(ws) }.to raise_error(/missing access_token/)
    end
  end

  describe "#otel_token_needs_refresh?" do
    before { ws.update(vm_id: vm_strand.id) }

    it "returns false when OIDC provider is not configured" do
      allow(Config).to receive(:postgres_otel_otlp_export_jwt_oidc_provider_id).and_return(nil)
      expect(nx.otel_token_needs_refresh?).to be false
    end

    context "when OIDC provider is configured" do
      before { allow(Config).to receive(:postgres_otel_otlp_export_jwt_oidc_provider_id).and_return(SecureRandom.uuid) }

      it "returns false without a token fetch when the cached jwt is still fresh" do
        now = Time.now.to_i
        nx.otel_token_jwt = {"iat" => now, "exp" => now + 3600}
        expect(vm_sshable).not_to receive(:_cmd)
        expect(nx.otel_token_needs_refresh?).to be false
      end

      it "returns true when the token file is empty" do
        expect(vm_sshable).to receive(:_cmd).with(anything, log: false).and_return("")
        expect(nx.otel_token_needs_refresh?).to be true
      end

      it "returns true when the jwt is missing iat/exp" do
        token = JWT.encode({"exp" => Time.now.to_i + 3600}, nil, "none")
        expect(vm_sshable).to receive(:_cmd).with(anything, log: false).and_return(token)
        expect(nx.otel_token_needs_refresh?).to be true
      end

      it "returns false and caches when the token is fresh" do
        now = Time.now.to_i
        token = JWT.encode({"iat" => now, "exp" => now + 3600}, nil, "none")
        expect(vm_sshable).to receive(:_cmd).with(anything, log: false).and_return(token)
        expect(nx.otel_token_needs_refresh?).to be false
        expect(st.stack.first["otel_token_jwt"]).to eq({"iat" => now, "exp" => now + 3600})
      end

      it "returns true once 2/3 of validity has passed" do
        now = Time.now.to_i
        token = JWT.encode({"iat" => now - 3000, "exp" => now - 3000 + 3600}, nil, "none")
        expect(vm_sshable).to receive(:_cmd).with(anything, log: false).and_return(token)
        expect(nx.otel_token_needs_refresh?).to be true
      end

      it "emits Clog and returns true on decode error" do
        expect(vm_sshable).to receive(:_cmd).with(anything, log: false).and_return("not-a-jwt")
        expect(Clog).to receive(:emit).with("OTel token JWT decode failed", hash_including(:otel_token_jwt_decode_error))
        expect(nx.otel_token_needs_refresh?).to be true
      end

      it "falls through a stale cache and keeps the matching cached jwt" do
        now = Time.now.to_i
        iat = now - 3000
        exp = now - 3000 + 3600
        nx.otel_token_jwt = {"iat" => iat, "exp" => exp}
        token = JWT.encode({"iat" => iat, "exp" => exp}, nil, "none")
        expect(vm_sshable).to receive(:_cmd).with(anything, log: false).and_return(token)
        expect(nx.otel_token_needs_refresh?).to be true
        expect(st.stack.first["otel_token_jwt"]).to eq({"iat" => iat, "exp" => exp})
      end
    end
  end

  describe "#write_config" do
    it "writes certificates, runner, unit file, configs, and source config and hops" do
      postgres_server
      ws.update(vm_id: vm_strand.id)
      certificate_commands.each { |command, args| expect(vm_sshable).to receive(:_cmd).with(command, **args).ordered }
      expect(vm_sshable).to receive(:_cmd).with("sudo install -m 755 postgres/bin/walshadow-run /usr/local/bin/walshadow-run")
      expect(vm_sshable).to receive(:_cmd).with("sudo install -m 600 /dev/null /etc/systemd/system/walshadow.service && sudo tee /etc/systemd/system/walshadow.service > /dev/null", stdin: nx.unit_file, log: false)
      expect(vm_sshable).to receive(:_cmd).with(base_config_cmd, stdin: "[ch]\nurl = \"h\"\n", log: false)
      expect(vm_sshable).to receive(:_cmd).with(backup_config_cmd, stdin: "")
      expect(vm_sshable).to receive(:_cmd).with(api_config_cmd, stdin: "", log: false)
      expect(vm_sshable).to receive(:_cmd).with("sudo install -m 600 -o postgres -g postgres /dev/null /etc/walshadow/ch-config.d/90-ctl.toml && sudo tee /etc/walshadow/ch-config.d/90-ctl.toml > /dev/null", stdin: "[source]\nhost = \"#{postgres_server.vm.private_ipv4_string}\"\n")
      expect { nx.write_config }.to hop("start_daemon")
    end
  end

  describe "#start_daemon" do
    it "enables and starts unit" do
      ws.update(vm_id: vm_strand.id)
      expect(vm_sshable).to receive(:_cmd).with("sudo systemctl daemon-reload && sudo systemctl enable --now walshadow")
      expect { nx.start_daemon }.to hop("configure_otel")
    end
  end

  describe ".upgrade" do
    it "sets the target and nudges the strand in one place" do
      described_class.upgrade(ws, "v1.2.3")
      expect(ws.reload.target_walshadow_version).to eq "v1.2.3"
      expect(Semaphore.where(strand_id: ws.id, name: "upgrade").count).to eq 1
    end
  end

  describe "#upgrade" do
    before { ws.update(vm_id: vm_strand.id, target_walshadow_version: "v1.2.3", status: {"source_timeline" => 2, "crossing_blocked_on" => ""}) }

    it "pins the version being installed and refreshes the rhizome tree first" do
      expect { nx.upgrade }.to hop("upgrade_rhizome")
      expect(nx.installing_version).to eq "v1.2.3"
    end

    it "goes back to wait when the target was retracted before it started" do
      ws.update(target_walshadow_version: nil)
      expect { nx.upgrade }.to hop("wait")
      expect(nx.installing_version).to be_nil
    end

    it "goes back to wait when the daemon stopped being upgradable" do
      ws.update(status: {"source_timeline" => 0})
      expect { nx.upgrade }.to hop("wait")
    end
  end

  describe "#upgrade_rhizome" do
    before { ws.update(vm_id: vm_strand.id) }

    it "buds InstallRhizome for the postgres folder on this VM and bounds the install" do
      expect { nx.upgrade_rhizome }.to hop("wait_upgrade_rhizome")
      expect(st.children.map { [it.prog, it.stack.first] }).to eq [
        ["InstallRhizome", {"target_folder" => "postgres", "subject_id" => ws.vm.id}],
      ]
      expect(nx.strand.stack.first["deadline_at"]).not_to be_nil
      expect(nx.strand.stack.first["deadline_target"]).to eq "wait"
    end
  end

  describe "#wait_upgrade_rhizome" do
    it "hops once the child is reaped" do
      expect { nx.wait_upgrade_rhizome }.to hop("install_release")
    end

    it "naps while the rhizome install is still running" do
      Strand.create(parent_id: st.id, prog: "InstallRhizome", label: "start", stack: [{}], lease: Time.now + 10)
      expect { nx.wait_upgrade_rhizome }.to nap(5)
    end
  end

  describe "#install_release" do
    before do
      postgres_server
      ws.update(vm_id: vm_strand.id, target_walshadow_version: "v1.2.3")
      nx.installing_version = "v1.2.3"
      allow(Config).to receive(:walshadow_release_base_url).and_return("https://rel.example")
      PgWalshadowRelease.create(walshadow_version: "v1.2.3", pg_version: postgres_resource.representative_server.version, arch: "x64", archive_sha256: "binsha", module_archive_sha256: "extsha")
    end

    it "installs the pinned version even when the target moved on mid-upgrade" do
      ws.update(target_walshadow_version: "v9.9.9")
      expect(vm_sshable).to receive(:_cmd).with("common/bin/daemonizer2 check install_walshadow").and_return("NotStarted")
      expect(vm_sshable).to receive(:_cmd).with("common/bin/daemonizer2 run install_walshadow sudo postgres/bin/install-walshadow https://rel.example/v1.2.3 v1.2.3 x64 #{postgres_resource.representative_server.version} binsha extsha ubuntu-2204", stdin: nil, log: true)
      expect { nx.install_release }.to nap(10)
    end

    it "runs the installer with the release base and the seeded digests" do
      expect(vm_sshable).to receive(:_cmd).with("common/bin/daemonizer2 check install_walshadow").and_return("NotStarted")
      expect(vm_sshable).to receive(:_cmd).with("common/bin/daemonizer2 run install_walshadow sudo postgres/bin/install-walshadow https://rel.example/v1.2.3 v1.2.3 x64 #{postgres_resource.representative_server.version} binsha extsha ubuntu-2204", stdin: nil, log: true)
      expect { nx.install_release }.to nap(10)
    end

    it "installs the archives built for the walshadow's own image family" do
      ws.update(image_family: "ubuntu-2604")
      PgWalshadowRelease.create(walshadow_version: "v1.2.3", pg_version: postgres_resource.representative_server.version, arch: "x64", archive_sha256: "binsha26", module_archive_sha256: "extsha26", family: "ubuntu-2604")
      expect(vm_sshable).to receive(:_cmd).with("common/bin/daemonizer2 check install_walshadow").and_return("NotStarted")
      expect(vm_sshable).to receive(:_cmd).with("common/bin/daemonizer2 run install_walshadow sudo postgres/bin/install-walshadow https://rel.example/v1.2.3 v1.2.3 x64 #{postgres_resource.representative_server.version} binsha26 extsha26 ubuntu-2604", stdin: nil, log: true)
      expect { nx.install_release }.to nap(10)
    end

    it "refuses to install a release whose digests were never seeded" do
      PgWalshadowRelease.where(walshadow_version: "v1.2.3").destroy
      expect(vm_sshable).to receive(:_cmd).with("common/bin/daemonizer2 check install_walshadow").and_return("NotStarted")
      expect { nx.install_release }.to raise_error(/No walshadow release found for v1.2.3/)
    end

    it "naps while the install is in progress" do
      expect(vm_sshable).to receive(:_cmd).with("common/bin/daemonizer2 check install_walshadow").and_return("InProgress")
      expect { nx.install_release }.to nap(10)
    end

    it "hops to restart when the install succeeded" do
      expect(vm_sshable).to receive(:_cmd).with("common/bin/daemonizer2 check install_walshadow").and_return("Succeeded")
      expect(vm_sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean install_walshadow")
      expect { nx.install_release }.to hop("restart_daemon")
    end

    it "pages and gives up when the install failed" do
      expect(vm_sshable).to receive(:_cmd).with("common/bin/daemonizer2 check install_walshadow").and_return("Failed")
      expect(vm_sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean install_walshadow")
      expect { nx.install_release }.to hop("wait")
      page = Page.from_tag_parts("WalShadowInstallFailed", ws.id)
      expect(page.summary).to eq "#{ws.ubid} walshadow binary install failed"
      expect(page.details["related_resources"]).to eq [ws.ubid, postgres_resource.ubid]
      expect(page.resource_id).to eq ws.id
    end
  end

  describe "#restart_daemon" do
    before do
      postgres_server
      ws.update(vm_id: vm_strand.id)
    end

    it "refreshes the certificates, runner and unit the daemon starts from, then restarts" do
      expect(vm_sshable).to receive(:_cmd).with(ctl_status_cmd).and_return("source_timeline = 2\ncrossing_blocked_on = \"\"\n")
      certificate_commands.each { |command, args| expect(vm_sshable).to receive(:_cmd).with(command, **args).ordered }
      expect(vm_sshable).to receive(:_cmd).with("sudo install -m 755 postgres/bin/walshadow-run /usr/local/bin/walshadow-run").ordered
      expect(vm_sshable).to receive(:_cmd).with("sudo install -m 600 /dev/null /etc/systemd/system/walshadow.service && sudo tee /etc/systemd/system/walshadow.service > /dev/null", stdin: nx.unit_file, log: false).ordered
      expect(vm_sshable).to receive(:_cmd).with("sudo systemctl daemon-reload && sudo systemctl reset-failed walshadow && sudo systemctl restart walshadow").ordered
      expect { nx.restart_daemon }.to hop("wait_daemon_healthy")
    end

    it "waits rather than restarting into a crossing that parked during the install" do
      expect(vm_sshable).to receive(:_cmd).with(ctl_status_cmd).and_return("source_timeline = 2\ncrossing_blocked_on = \"sibling_branch\"\n")
      expect(vm_sshable).not_to receive(:_cmd).with("sudo install -m 755 postgres/bin/walshadow-run /usr/local/bin/walshadow-run")
      expect(vm_sshable).not_to receive(:_cmd).with("sudo systemctl daemon-reload && sudo systemctl reset-failed walshadow && sudo systemctl restart walshadow")
      expect { nx.restart_daemon }.to nap(30)
    end
  end

  describe "#wait_daemon_healthy" do
    before do
      ws.update(vm_id: vm_strand.id, target_walshadow_version: "v1.2.3")
      nx.installing_version = "v1.2.3"
    end

    it "naps while the daemon has not rejoined the stream" do
      expect(vm_sshable).to receive(:_cmd).with(ctl_status_cmd).and_return("source_timeline = 0\n")
      expect { nx.wait_daemon_healthy }.to nap(30)
      expect(ws.reload.walshadow_version).to be_nil
    end

    it "does not record the version when the poll itself failed" do
      ws.update(status: {"source_timeline" => 3})
      expect(vm_sshable).to receive(:_cmd).with(ctl_status_cmd).and_raise(Sshable::SshError.new(ctl_status_cmd, "", "connect control socket", 1, nil))
      expect(vm_sshable).to receive(:_cmd).with(daemon_detail_cmd).and_return("SubState=activating\n")
      expect(Clog).to receive(:emit).with("walshadow status refresh failed", anything).and_call_original
      expect { nx.wait_daemon_healthy }.to nap(30)
      expect(ws.reload.walshadow_version).to be_nil
    end

    it "records the version once streaming resumes and resolves an earlier install page" do
      Prog::PageNexus.assemble("stale", ["WalShadowInstallFailed", ws.id], [ws.ubid], resource_id: ws.id)
      page = Page.from_tag_parts("WalShadowInstallFailed", ws.id)
      expect(vm_sshable).to receive(:_cmd).with(ctl_status_cmd).and_return("source_timeline = 3\n")
      expect(vm_sshable).to receive(:_cmd).with("cat /usr/local/share/walshadow/build-info").and_return("WALSHADOW_VERSION=v1.2.3\nWALSHADOW_INSTALLED_IN_PLACE=1\n")
      expect { nx.wait_daemon_healthy }.to hop("wait")
      expect(ws.reload.walshadow_version).to eq "v1.2.3"
      expect(Semaphore.where(strand_id: page.id, name: "resolve").count).to eq 1
    end

    it "records what the VM reports, not the version it was asked to install" do
      expect(vm_sshable).to receive(:_cmd).with(ctl_status_cmd).and_return("source_timeline = 3\n")
      expect(vm_sshable).to receive(:_cmd).with("cat /usr/local/share/walshadow/build-info").and_return("WALSHADOW_REF=main\nWALSHADOW_COMMIT=891e9c0\n")
      expect { nx.wait_daemon_healthy }.to hop("wait")
      expect(ws.reload.walshadow_version).to be_nil
      expect(ws.reload.needs_upgrade?).to be true
    end

    it "reverts the release when the daemon is restarting instead of running" do
      ws.update(status: {"source_timeline" => 3, "error_count" => 1, "daemon_restarts" => 4})
      expect(vm_sshable).to receive(:_cmd).with(ctl_status_cmd).and_raise(Sshable::SshError.new(ctl_status_cmd, "", "connect control socket", 1, nil))
      expect(vm_sshable).to receive(:_cmd).with(daemon_detail_cmd).and_return("SubState=failed\nNRestarts=5\n")
      expect(Clog).to receive(:emit).with("walshadow status refresh failed", anything).and_call_original
      expect { nx.wait_daemon_healthy }.to hop("revert_release")
    end
  end

  describe "#revert_release" do
    before do
      postgres_server
      ws.update(vm_id: vm_strand.id, target_walshadow_version: "v1.2.3")
    end

    it "puts the previous pair back, restarts, and pages without retracting the target" do
      expect(vm_sshable).to receive(:_cmd).with("sudo postgres/bin/revert-walshadow #{postgres_resource.representative_server.version}")
      expect(vm_sshable).to receive(:_cmd).with("sudo systemctl reset-failed walshadow && sudo systemctl restart walshadow")
      expect { nx.revert_release }.to hop("wait")

      page = Page.from_tag_parts("WalShadowInstallFailed", ws.id)
      expect(page.summary).to eq "#{ws.ubid} reverted a walshadow release that would not run"
      expect(page.details["related_resources"]).to eq [ws.ubid, postgres_resource.ubid]
      expect(ws.reload.target_walshadow_version).to eq "v1.2.3"
      expect(ws.needs_upgrade?).to be true
    end

    it "does not run again without a new request" do
      expect(vm_sshable).to receive(:_cmd).with(ctl_status_cmd).and_return("source_timeline = 2\ncrossing_blocked_on = \"\"\n")
      expect { nx.wait }.to nap(30)
    end
  end

  describe "#wait" do
    before { ws.update(vm_id: vm_strand.id) }

    it "refreshes status and naps" do
      expect(vm_sshable).to receive(:_cmd).with(ctl_status_cmd).and_return("paused = false\n")
      expect { nx.wait }.to nap(30)
      expect(ws.reload.status).to eq({"paused" => false})
    end

    it "hops to configure_otel when a switchover requested it, leaving the label to consume it" do
      nx.incr_configure_otel
      expect { nx.wait }.to hop("configure_otel")
      expect(Semaphore.where(strand_id: ws.id, name: "configure_otel").count).to eq(1)
    end

    it "arms a deadline before configure_otel, so an unreachable VM pages" do
      nx.incr_configure_otel
      expect { nx.wait }.to hop("configure_otel")
      expect(nx.strand.stack.first["deadline_target"]).to eq "wait"
      expect(nx.strand.stack.first["deadline_at"]).not_to be_nil
    end

    it "hops to upgrade once a requested version can be installed, consuming the request" do
      ws.update(target_walshadow_version: "v1.2.3")
      nx.incr_upgrade
      expect(vm_sshable).to receive(:_cmd).with(ctl_status_cmd).and_return("source_timeline = 2\ncrossing_blocked_on = \"\"\n")
      expect { nx.wait }.to hop("upgrade")
      expect(Semaphore.where(strand_id: ws.id, name: "upgrade")).to be_empty
    end

    it "holds the request while the daemon cannot be restarted yet" do
      ws.update(target_walshadow_version: "v1.2.3")
      nx.incr_upgrade
      expect(vm_sshable).to receive(:_cmd).with(ctl_status_cmd).and_return("source_timeline = 0\n")
      expect { nx.wait }.to nap(30)
      expect(Semaphore.where(strand_id: ws.id, name: "upgrade").count).to eq 1
      expect(ws.reload.needs_upgrade?).to be true
    end

    it "drops a request nothing can satisfy, rather than leaving it pending forever" do
      ws.update(target_walshadow_version: "v1.2.3", walshadow_version: "v1.2.3")
      nx.incr_upgrade
      expect(vm_sshable).to receive(:_cmd).with(ctl_status_cmd).and_return("source_timeline = 2\ncrossing_blocked_on = \"\"\n")
      expect { nx.wait }.to nap(30)
      expect(Semaphore.where(strand_id: ws.id, name: "upgrade")).to be_empty
    end

    it "does not re-enter upgrade without a new request" do
      ws.update(target_walshadow_version: "v1.2.3")
      expect(vm_sshable).to receive(:_cmd).with(ctl_status_cmd).and_return("source_timeline = 2\ncrossing_blocked_on = \"\"\n")
      expect { nx.wait }.to nap(30)
    end

    it "rewrites configs and reloads daemon on update_config" do
      nx.incr_update_config
      expect(vm_sshable).to receive(:_cmd).with(base_config_cmd, stdin: "[ch]\nurl = \"h\"\n", log: false)
      expect(vm_sshable).to receive(:_cmd).with(backup_config_cmd, stdin: "")
      expect(vm_sshable).to receive(:_cmd).with(api_config_cmd, stdin: "", log: false)
      expect(vm_sshable).to receive(:_cmd).with("sudo systemctl reload walshadow")
      expect(vm_sshable).to receive(:_cmd).with(ctl_status_cmd).and_return("paused = false\n")
      expect { nx.wait }.to nap(30)
      expect(Semaphore.where(strand_id: ws.id, name: "update_config")).to be_empty
    end

    it "clears the switchover pause on resume" do
      nx.incr_resume
      nx.register_deadline(nil, 10 * 60, message: "resume after a switchover")
      expect(vm_sshable).to receive(:_cmd).with("sudo -u postgres walshadow-stream ctl unset", stdin: "[stream]\npaused = \"\"\n")
      expect(vm_sshable).to receive(:_cmd).with(ctl_status_cmd).and_return("paused = false\n")
      expect { nx.wait }.to nap(30)
      expect(Semaphore.where(strand_id: ws.id, name: "resume")).to be_empty
      expect(nx.strand.stack.first.keys).not_to include("deadline_at", "deadline_target", "deadline_start", "deadline_page")
    end

    it "keeps resume set and still polls status when the daemon is unreachable" do
      nx.incr_resume
      expect(vm_sshable).to receive(:_cmd).with("sudo -u postgres walshadow-stream ctl unset", stdin: "[stream]\npaused = \"\"\n").and_raise(Errno::ECONNREFUSED)
      expect(vm_sshable).to receive(:_cmd).with(ctl_status_cmd).and_return("paused = true\n")
      expect(Clog).to receive(:emit).with("walshadow switchover resume failed", anything).and_call_original
      expect { nx.wait }.to nap(30)
      expect(Semaphore.where(strand_id: ws.id, name: "resume").count).to eq 1
      # a resume that fails while ctl status answers pages through this, not through refresh_status
      expect(nx.strand.stack.first["deadline_target"]).to be_nil
      expect(Time.new(nx.strand.stack.first["deadline_at"])).to be_within(5).of(Time.now + 10 * 60)
    end

    it "rewrites certificates on refresh_certificates" do
      nx.incr_refresh_certificates
      certificate_commands.each { |command, args| expect(vm_sshable).to receive(:_cmd).with(command, **args).ordered }
      expect(vm_sshable).to receive(:_cmd).with(ctl_status_cmd).and_return("paused = false\n")
      expect { nx.wait }.to nap(30)
      expect(Semaphore.where(strand_id: ws.id, name: "refresh_certificates")).to be_empty
    end

    context "with otlp export enabled and a destination" do
      before do
        allow(Config).to receive(:postgres_otel_otlp_export_enabled).and_return(true)
        allow(nx.postgres_wal_shadow).to receive(:otel_otlp_destination).and_return(instance_double(OtelOtlpDestination))
      end

      it "refreshes the otel token when it needs refresh" do
        expect(nx).to receive(:otel_token_needs_refresh?).and_return(true)
        expect(nx).to receive(:write_otel_token)
        expect(vm_sshable).to receive(:_cmd).with(ctl_status_cmd).and_return("paused = false\n")
        expect { nx.wait }.to nap(30)
      end

      it "leaves the otel token alone when it is still fresh" do
        expect(nx).to receive(:otel_token_needs_refresh?).and_return(false)
        expect(nx).not_to receive(:write_otel_token)
        expect(vm_sshable).to receive(:_cmd).with(ctl_status_cmd).and_return("paused = false\n")
        expect { nx.wait }.to nap(30)
      end
    end

    it "never touches the otel token when the location has no destination" do
      allow(Config).to receive(:postgres_otel_otlp_export_enabled).and_return(true)
      expect(nx).not_to receive(:otel_token_needs_refresh?)
      expect(nx).not_to receive(:write_otel_token)
      expect(vm_sshable).to receive(:_cmd).with(ctl_status_cmd).and_return("paused = false\n")
      expect { nx.wait }.to nap(30)
    end
  end

  describe "#refresh_status" do
    # the symptom the failed ctl call reports (a missing control socket) is not
    # the cause; the daemon's own Error: line in the journal is
    let(:ctl_socket_stderr) { "Error: connect control socket /run/walshadow/control.sock\n\nCaused by:\n    No such file or directory (os error 2)\n" }
    let(:crashed_journal) {
      <<~JOURNAL
        Result=exit-code
        NRestarts=6
        SubState=failed
        2026-09-15T13:27:38.779905Z  INFO walshadow::control: control socket listening socket=/run/walshadow/control.sock
        Error: shadow data dir /var/lib/walshadow/shadow-data contains walshadow_bootstrap.incomplete; bootstrap incomplete, automatic rebootstrap unsupported, choose a new empty data dir or use operator recovery
        walshadow.service: Main process exited, code=exited, status=1/FAILURE
        walshadow.service: Failed with result 'exit-code'.
        walshadow.service: Start request repeated too quickly.
        Failed to start walshadow catalog-replay daemon.
      JOURNAL
    }
    let(:bootstrap_error) { "shadow data dir /var/lib/walshadow/shadow-data contains walshadow_bootstrap.incomplete; bootstrap incomplete, automatic rebootstrap unsupported, choose a new empty data dir or use operator recovery" }

    before { ws.update(vm_id: vm_strand.id) }

    def fail_ctl_status(stderr = ctl_socket_stderr)
      expect(vm_sshable).to receive(:_cmd).with(ctl_status_cmd).and_raise(Sshable::SshError.new(ctl_status_cmd, "", stderr, 1, nil))
    end

    it "caches the parsed control-socket status" do
      expect(vm_sshable).to receive(:_cmd).with(ctl_status_cmd).and_return("paused = true\nrows_synced = 5\nlag_seconds = 1.5\n")
      nx.refresh_status
      expect(ws.reload.status).to eq({"paused" => true, "rows_synced" => 5, "lag_seconds" => 1.5})
      expect(ws.status_at).not_to be_nil
    end

    it "keeps the stale counters and reports the daemon's own error, not the socket symptom" do
      ws.update(status: {"paused" => false, "rows_synced" => 7}, status_at: Time.now - 60)
      fail_ctl_status
      expect(vm_sshable).to receive(:_cmd).with(daemon_detail_cmd).and_return(crashed_journal)
      expect(Clog).to receive(:emit).with("walshadow status refresh failed", hash_including(:postgres_wal_shadow, :error, :error_count))

      status_at = ws.reload.status_at
      nx.refresh_status

      status = ws.reload.status
      expect(status["rows_synced"]).to eq 7
      expect(status["error"]).to eq bootstrap_error
      expect(status["error"]).not_to include "control.sock"
      expect(status["error_detail"]).to include "connect control socket"
      expect(status["error_detail"]).to include "Start request repeated too quickly"
      expect(status["daemon_state"]).to eq "failed"
      expect(status["daemon_result"]).to eq "exit-code"
      expect(status["daemon_restarts"]).to eq 6
      expect(status["error_count"]).to eq 1
      expect(status["error_at"]).not_to be_nil
      expect(ws.status_at).to eq status_at
      expect(Page.active.count).to eq 0
    end

    it "treats the same error on every poll as one incident" do
      ws.update(status: {"error" => bootstrap_error, "error_detail" => "first detail", "error_at" => "2026-09-26T00:00:00Z", "error_count" => 2})
      fail_ctl_status
      expect(vm_sshable).to receive(:_cmd).with(daemon_detail_cmd).and_return(crashed_journal)
      expect(Clog).to receive(:emit).with("walshadow status refresh failed", anything)

      nx.refresh_status

      status = ws.reload.status
      expect(status["error_at"]).to eq "2026-09-26T00:00:00Z"
      expect(status["error_detail"]).to eq "first detail"
      expect(status["error_count"]).to eq 3
    end

    it "stops counting once the failure has been paged, so a restart loop cannot inflate it" do
      ws.update(status: {"error" => bootstrap_error, "error_at" => "2026-09-26T00:00:00Z", "error_count" => PostgresWalShadow::STATUS_FAILURE_THRESHOLD})
      fail_ctl_status
      expect(vm_sshable).to receive(:_cmd).with(daemon_detail_cmd).and_return(crashed_journal)
      expect(Clog).to receive(:emit).with("walshadow status refresh failed", anything)

      nx.refresh_status

      expect(ws.reload.status["error_count"]).to eq PostgresWalShadow::STATUS_FAILURE_THRESHOLD
    end

    it "starts a new incident when the error itself changes" do
      ws.update(status: {"error" => "an older failure", "error_detail" => "older detail", "error_at" => "2026-09-26T00:00:00Z", "error_count" => 2})
      fail_ctl_status
      expect(vm_sshable).to receive(:_cmd).with(daemon_detail_cmd).and_return(crashed_journal)
      expect(Clog).to receive(:emit).with("walshadow status refresh failed", anything)

      nx.refresh_status

      status = ws.reload.status
      expect(status["error"]).to eq bootstrap_error
      expect(status["error_at"]).not_to eq "2026-09-26T00:00:00Z"
      expect(status["error_detail"]).to include "connect control socket"
    end

    it "keeps the rust Caused by context with the error" do
      fail_ctl_status
      expect(vm_sshable).to receive(:_cmd).with(daemon_detail_cmd)
        .and_return("SubState=failed\nError: bootstrap failed\n\nCaused by:\n    disk full (os error 28)\nwalshadow.service: Failed.\n")
      nx.refresh_status
      expect(ws.reload.status["error"]).to eq "bootstrap failed\nCaused by:\n    disk full (os error 28)"
    end

    it "reports the newest error when a restart loop repeats it" do
      fail_ctl_status
      expect(vm_sshable).to receive(:_cmd).with(daemon_detail_cmd).and_return("Error: old reason\nnoise\nError: current reason\nwalshadow.service: Failed.\n")
      nx.refresh_status
      expect(ws.reload.status["error"]).to eq "current reason"
    end

    it "falls back to the ctl error when the journal has no daemon error" do
      fail_ctl_status
      expect(vm_sshable).to receive(:_cmd).with(daemon_detail_cmd).and_return("SubState=activating\nINFO starting up\n")
      nx.refresh_status
      status = ws.reload.status
      expect(status["error"]).to eq "connect control socket /run/walshadow/control.sock\nCaused by:\n    No such file or directory (os error 2)"
      expect(status["daemon_state"]).to eq "activating"
      expect(status["daemon_restarts"]).to be_nil
    end

    it "records the failure when the status output is not valid TOML" do
      expect(vm_sshable).to receive(:_cmd).with(ctl_status_cmd).and_return("not = = toml")
      expect(vm_sshable).to receive(:_cmd).with(daemon_detail_cmd).and_return("SubState=running\n")
      nx.refresh_status
      status = ws.reload.status
      expect(status["error_count"]).to eq 1
      expect(status["daemon_state"]).to eq "running"
    end

    it "falls back to the ssh error when the vm is unreachable too" do
      fail_ctl_status("")
      expect(vm_sshable).to receive(:_cmd).with(daemon_detail_cmd).and_raise(Errno::ECONNREFUSED)
      nx.refresh_status
      status = ws.reload.status
      expect(status["error"]).to eq "command exited with an error: #{ctl_status_cmd}"
      expect(status["daemon_state"]).to be_nil
    end

    it "uses the first stderr line when nothing matches the daemon error format" do
      fail_ctl_status("some noise\nmore noise\n")
      expect(vm_sshable).to receive(:_cmd).with(daemon_detail_cmd).and_return("SubState=failed\n")
      nx.refresh_status
      expect(ws.reload.status["error"]).to eq "some noise"
    end

    it "truncates a long failure detail" do
      fail_ctl_status("x")
      expect(vm_sshable).to receive(:_cmd).with(daemon_detail_cmd).and_return("y" * 5000)
      nx.refresh_status
      expect(ws.reload.status["error_detail"].bytesize).to eq PostgresWalShadow::STATUS_ERROR_MAX_BYTES
    end

    it "truncates a multibyte failure message to whole characters within the byte limit" do
      fail_ctl_status("x")
      expect(vm_sshable).to receive(:_cmd).with(daemon_detail_cmd).and_return("Error: #{"字" * 5000}")
      nx.refresh_status
      status = ws.reload.status
      [status["error"], status["error_detail"]].each do |text|
        expect(text.bytesize).to be <= PostgresWalShadow::STATUS_ERROR_MAX_BYTES
        expect(text).to be_valid_encoding
        expect(text).to end_with "字"
      end
    end

    it "pages once the failures pass the threshold, and resolves on recovery" do
      ws.update(status: {"error_count" => PostgresWalShadow::STATUS_FAILURE_THRESHOLD - 1})
      ws.strand.update(label: "wait")
      fail_ctl_status
      expect(vm_sshable).to receive(:_cmd).with(daemon_detail_cmd).and_return(crashed_journal)

      nx.refresh_status

      expect(ws.reload.status_failing?).to be true
      expect(ws.display_state).to eq "unavailable"
      page = Page.active.first
      expect(page.summary).to eq "Walshadow status unavailable on #{ws.ubid} for #{PostgresWalShadow::STATUS_FAILURE_THRESHOLD} polls: #{bootstrap_error[0, 200]}"
      expect(page.summary).not_to include "control.sock"
      expect(page.details["error"]).to eq bootstrap_error
      expect(page.details["error_count"]).to eq PostgresWalShadow::STATUS_FAILURE_THRESHOLD
      expect(page.details["daemon_substate"]).to eq "failed"
      expect(page.details["daemon_nrestarts"]).to eq "6"
      expect(page.details["related_resources"]).to eq [ws.ubid, postgres_resource.ubid]

      expect(vm_sshable).to receive(:_cmd).with(ctl_status_cmd).and_return("paused = false\n")
      nx.refresh_status
      expect(ws.reload.status).to eq({"paused" => false})
      expect(SemSnap.new(page.id).set?("resolve")).to be true
    end
  end

  describe "#destroy" do
    it "flags vm for destruction and hops" do
      ws.update(vm_id: vm_strand.id)
      nx.incr_destroy
      expect { nx.destroy }.to hop("wait_vm_destroyed")
      expect(Semaphore.where(strand_id: vm_strand.id, name: "destroy").count).to eq 1
      expect(Semaphore.where(strand_id: ws.id, name: "destroy")).to be_empty
    end

    it "hops without vm" do
      expect { nx.destroy }.to hop("wait_vm_destroyed")
    end

    it "naps while children are still running" do
      Strand.create(parent_id: st.id, prog: "BootstrapRhizome", label: "start", stack: [{}], lease: Time.now + 10)
      expect { nx.destroy }.to nap(5)
    end
  end

  describe "on gcp" do
    let(:location_id) { Location[name: "gcp-us-east4"].id }
    let(:vm) {
      v = create_vm(project_id: project.id, location_id:)
      Strand.create_with_id(v, prog: "Vm::Gcp::Nexus", label: "wait")
      v
    }
    let(:storage_client) { instance_double(Google::Cloud::Storage::Project) }
    let(:bucket) { instance_double(Google::Cloud::Storage::Bucket) }
    let(:policy) { Google::Cloud::Storage::PolicyV3.new("etag", 3, []) }

    before do
      LocationCredentialGcp.create_with_id(Location[location_id], project_id: "test-gcp-project",
        service_account_email: "test@test-gcp-project.iam.gserviceaccount.com", credentials_json: "{}")
      VmGcpResource.create_with_id(vm, location_az_id: LocationAz.create(location_id:, az: "a").id,
        service_account_email: "vm-#{vm.ubid}@test-gcp-project.iam.gserviceaccount.com")
      PostgresServer.create(resource: postgres_resource, timeline: create_postgres_timeline(location_id:),
        vm_id: create_vm(project_id: project.id, location_id:, name: "pg-vm").id,
        is_representative: true, synchronization_status: "ready", timeline_access: "push", version: PostgresResource.default_version)
      postgres_resource.update(target_vm_size: "c4a-standard-lssd-8")
      ws.update(vm_id: vm.id)
      allow(Google::Auth::ServiceAccountCredentials).to receive(:make_creds).and_return(instance_double(Google::Auth::ServiceAccountCredentials))
      allow(Google::Cloud::Storage).to receive(:new).and_return(storage_client)
      expect(bucket).to receive(:policy).with(requested_policy_version: 3).and_return(policy)
    end

    it "grants the vm service account on the timeline bucket and hops" do
      expect(Config).to receive(:gcp_postgres_iam_access).and_return(true)
      expect(storage_client).to receive(:bucket).with(nx.postgres_wal_shadow.timeline.ubid, skip_lookup: true).and_return(bucket)
      expect(bucket).to receive(:policy=).with(policy)
      expect { nx.attach_backup_policy }.to hop("bootstrap_rhizome")
      expect(policy.bindings.map { [it.role, it.members] }).to eq [[PostgresWalShadow::Gcp::BUCKET_ROLE, ["serviceAccount:#{vm.vm_gcp_resource.service_account_email}"]]]
    end

    it "revokes the grant on destroy while the vm service account still exists" do
      nx.incr_destroy
      expect(storage_client).to receive(:bucket).with(nx.postgres_wal_shadow.timeline.ubid) do
        expect(Semaphore.where(strand_id: vm.id, name: "destroy")).to be_empty
        bucket
      end
      expect { nx.destroy }.to hop("wait_vm_destroyed")
      expect(Semaphore.where(strand_id: vm.id, name: "destroy").count).to eq 1
    end
  end

  describe "#wait_vm_destroyed" do
    it "naps while vm exists" do
      ws.update(vm_id: vm_strand.id)
      expect { nx.wait_vm_destroyed }.to nap(5)
    end

    it "destroys the postgres_wal_shadow row and pops once vm is gone" do
      ws_id = ws.id
      expect { nx.wait_vm_destroyed }.to exit({"msg" => "walshadow destroyed"})
      expect(PostgresWalShadow[ws_id]).to be_nil
    end

    it "resolves pages about the walshadow so none outlives it" do
      Prog::PageNexus.assemble("Walshadow status unavailable on #{ws.ubid}", ["WalShadowStatusUnavailable", ws.id], ws.ubid, resource_id: ws.id)
      page = Page.active.first
      expect { nx.wait_vm_destroyed }.to exit({"msg" => "walshadow destroyed"})
      expect(SemSnap.new(page.id).set?("resolve")).to be true
    end

    # vm_id FK is ON DELETE SET NULL so the vm nexus can delete the vm row while
    # this strand still references it; otherwise teardown deadlocks (the vm delete
    # is FK-blocked, and wait_vm_destroyed never sees the vm go away).
    it "has ON DELETE SET NULL on the vm_id foreign key" do
      fk = DB.foreign_key_list(:postgres_wal_shadow).find { it[:columns] == [:vm_id] }
      expect(fk[:on_delete]).to eq :set_null
    end
  end
end
