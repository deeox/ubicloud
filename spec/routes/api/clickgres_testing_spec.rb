# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Clover, "clickgres-testing" do
  let(:user) { create_account }
  let(:project) { project_with_default_policy(user) }

  before do
    login_api
    postgres_project = Project.create(name: "default")
    allow(Config).to receive(:postgres_service_project_id).and_return(postgres_project.id)
    ENV["ENABLE_FAILURE_INJECTION"] = "true"
  end

  after do
    ENV.delete("ENABLE_FAILURE_INJECTION")
  end

  def create_pg(name)
    Prog::Postgres::PostgresResourceNexus.assemble(
      project_id: project.id,
      location_id: Location::HETZNER_FSN1_ID,
      name:,
      target_vm_size: "standard-2",
      target_storage_size_gib: 128,
    ).subject
  end

  # A sync_wal_listener resource in an AWS location with a registered cluster, its
  # EKS discovery stubbed at the SDK; the Kubernetes API itself is stubbed per test.
  def listener_with_cluster(name)
    location = Location.create(name: "us-west-2", provider: "aws", ui_name: "AWS", display_name: "AWS us-west-2", visible: true)
    LocationCredentialAws.create_with_id(location, access_key: "AKIAEXAMPLEKEYID1234", secret_key: "secret")
    PostgresWalListenerCluster.create_with_id(location, cluster_name: "c")
    PostgresWalListenerCluster::DESCRIPTION_CACHE.clear
    pg = create_pg(name)
    pg.update(location_id: location.id)
    listener = PostgresWalListener.create(postgres_resource_id: pg.id, name: "#{pg.ubid}-listener", connection_status: "connected")

    ca_pem = Util.create_root_certificate(common_name: "eks ca", duration: 60 * 60).first
    eks = Aws::EKS::Client.new(stub_responses: true, region: "us-west-2")
    eks.stub_responses(:describe_cluster, {cluster: {endpoint: "https://eks.example.com", certificate_authority: {data: Base64.strict_encode64(ca_pem)}}})
    expect(Aws::EKS::Client).to receive(:new).and_return(eks)
    [pg, listener]
  end

  def stub_api_resources(url, group_version, resource)
    stub_request(:get, url).to_return(
      headers: {"Content-Type" => "application/json"},
      body: {kind: "APIResourceList", groupVersion: group_version, resources: [resource]}.to_json,
    )
  end

  # Temporarily replaces _cmd on the SSH module for the duration of the block,
  # restoring the original method in ensure to prevent leaking across examples.
  def with_stub_sshable(cmds = [], raise_error: nil, outputs: {})
    original = NetSsh::WarnUnsafe::Sshable.instance_method(:_cmd)
    NetSsh::WarnUnsafe::Sshable.define_method(:_cmd) do |cmd, **|
      cmds << cmd
      raise raise_error if raise_error
      outputs.fetch(cmd, "")
    end
    # inject-failure deliberately issues SSH from the route (test tooling gated
    # by ENABLE_FAILURE_INJECTION); bypass the route-spec SSH guard for the block
    # while keeping the _cmd stub so placeholder substitution still happens.
    route_spec, Thread.current[:route_spec] = Thread.current[:route_spec], nil
    yield cmds
  ensure
    Thread.current[:route_spec] = route_spec
    NetSsh::WarnUnsafe::Sshable.define_method(:_cmd, original)
  end

  def inject_failure_path(pg_or_name)
    name_or_id = pg_or_name.is_a?(String) ? pg_or_name : pg_or_name.name
    "/project/#{project.ubid}/clickgres-testing/#{name_or_id}/inject-failure"
  end

  def convergence_path(pg_or_name)
    name_or_id = pg_or_name.is_a?(String) ? pg_or_name : pg_or_name.name
    "/project/#{project.ubid}/clickgres-testing/#{name_or_id}/convergence"
  end

  def upgrade_path(pg_or_name, kind)
    name_or_id = pg_or_name.is_a?(String) ? pg_or_name : pg_or_name.name
    "/project/#{project.ubid}/clickgres-testing/#{name_or_id}/upgrade-#{kind}"
  end

  def rhizome_status_path(pg_or_name)
    name_or_id = pg_or_name.is_a?(String) ? pg_or_name : pg_or_name.name
    "/project/#{project.ubid}/clickgres-testing/#{name_or_id}/rhizome-status"
  end

  def record_rhizome(pg, commit:, folder: "postgres", digest: "ignored-digest")
    RhizomeInstallation.dataset.insert(
      id: pg.representative_server.vm_id, folder:, commit:, digest:, installed_at: Time.now,
    )
  end

  describe "POST /project/:project_id/clickgres-testing/:pg_name_or_id/inject-failure" do
    it "returns 403 when failure injection is disabled" do
      ENV.delete("ENABLE_FAILURE_INJECTION")
      pg = create_pg("test-pg-disabled")
      post inject_failure_path(pg), {failure_type: "pg_restart"}.to_json
      expect(last_response.status).to eq(403)
      expect(JSON.parse(last_response.body).dig("error", "message")).to eq("Failure injection is not enabled for this deployment")
    end

    it "returns 404 for nonexistent postgres resource" do
      post inject_failure_path("nonexistent"), {failure_type: "pg_restart"}.to_json
      expect(last_response.status).to eq(404)
    end

    it "rejects missing failure_type at schema validation" do
      pg = create_pg("test-pg-missing")
      expect {
        post inject_failure_path(pg), "{}"
      }.to raise_error(Committee::InvalidRequest, /missing required parameters: failure_type/)
    end

    it "rejects invalid failure_type at schema validation" do
      pg = create_pg("test-pg-invalid")
      expect {
        post inject_failure_path(pg), {failure_type: "invalid"}.to_json
      }.to raise_error(Committee::InvalidRequest, /isn't part of the enum/)
    end

    it "injects pg_restart failure" do
      pg = create_pg("test-pg-restart")
      version = pg.representative_server.version
      with_stub_sshable do |cmds|
        post inject_failure_path(pg), {failure_type: "pg_restart"}.to_json
        expect(last_response.status).to eq(204)
        expect(last_response.body).to be_empty
        expect(cmds).to include("sudo pg_ctlcluster #{version} main restart")
      end
    end

    it "propagates SSH errors for pg_restart" do
      pg = create_pg("test-pg-restart-fail")
      with_stub_sshable(raise_error: Errno::ECONNREFUSED) do
        expect {
          post inject_failure_path(pg), {failure_type: "pg_restart"}.to_json
        }.to raise_error(Errno::ECONNREFUSED)
      end
    end

    it "handles SSH errors gracefully for os_shutdown" do
      pg = create_pg("test-pg-shutdown")
      with_stub_sshable(raise_error: Errno::ECONNRESET) do
        post inject_failure_path(pg), {failure_type: "os_shutdown"}.to_json
        expect(last_response.status).to eq(204)
      end
    end

    it "injects pg_service_stop failure" do
      pg = create_pg("test-pg-svc-stop")
      version = pg.representative_server.version
      with_stub_sshable do |cmds|
        post inject_failure_path(pg), {failure_type: "pg_service_stop"}.to_json
        expect(last_response.status).to eq(204)
        expect(cmds).to include("sudo pg_ctlcluster #{version} main stop -m smart")
      end
    end

    it "looks up postgres resource by UBID" do
      pg = create_pg("test-pg-ubid")
      with_stub_sshable do
        post "/project/#{project.ubid}/clickgres-testing/#{pg.ubid}/inject-failure",
          {failure_type: "pg_restart"}.to_json
        expect(last_response.status).to eq(204)
      end
    end

    it "writes an audit_log row tagged with the failure type" do
      pg = create_pg("test-pg-audit")
      with_stub_sshable do
        expect {
          post inject_failure_path(pg), {failure_type: "pg_restart"}.to_json
        }.to change { DB[:audit_log].where(action: "inject_failure_pg_restart").count }.by(1)
        expect(last_response.status).to eq(204)
      end
    end

    it "returns 400 when the resource has no representative server" do
      pg = create_pg("test-pg-no-server")
      # Demote all servers so PostgresResource#representative_server returns nil.
      # allow_any_instance_of doesn't work in frozen mode (the model class is frozen).
      pg.servers_dataset.update(is_representative: false)
      post inject_failure_path(pg), {failure_type: "pg_restart"}.to_json
      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body).dig("error", "message"))
        .to eq("No representative server found for this database")
    end
  end

  describe "POST /project/:project_id/clickgres-testing/:pg_name_or_id/inject-standby-failure" do
    def inject_standby_failure_path(pg)
      "/project/#{project.ubid}/clickgres-testing/#{pg.name}/inject-standby-failure"
    end

    it "returns 403 when failure injection is disabled" do
      ENV.delete("ENABLE_FAILURE_INJECTION")
      pg = create_pg("test-pg-sb-disabled")
      post inject_standby_failure_path(pg), {}.to_json
      expect(last_response.status).to eq(403)
    end

    it "rejects a non-positive recover_time at schema validation" do
      pg = create_pg("test-pg-sb-bad-time")
      expect {
        post inject_standby_failure_path(pg), {recover_time: 0}.to_json
      }.to raise_error(Committee::InvalidRequest, /recover_time/)
    end

    it "returns 400 when the resource has no standby" do
      pg = create_pg("test-pg-sb-none")
      post inject_standby_failure_path(pg), {}.to_json
      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body).dig("error", "message")).to eq("No standby server found for this database")
    end

    it "kills postgres on the standby without scheduling a recovery" do
      pg = create_pg("test-pg-sb-kill")
      standby = create_postgres_server(resource: pg, is_representative: false)
      with_stub_sshable do |cmds|
        post inject_standby_failure_path(pg), {}.to_json
        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)).to eq("server" => standby.ubid)
        expect(cmds).to eq(["sudo systemctl kill --signal=SIGKILL postgresql@#{standby.version}-main"])
      end
    end

    it "schedules the recovery before killing postgres when recover_time is given" do
      pg = create_pg("test-pg-sb-recover")
      standby = create_postgres_server(resource: pg, is_representative: false)
      with_stub_sshable do |cmds|
        post inject_standby_failure_path(pg), {recover_time: 30}.to_json
        expect(last_response.status).to eq(200)
        expect(cmds).to eq([
          "sudo systemd-run --collect --on-active=30 --timer-property=AccuracySec=1s systemctl start postgresql@#{standby.version}-main",
          "sudo systemctl kill --signal=SIGKILL postgresql@#{standby.version}-main",
        ])
      end
    end

    it "picks one of the standbys when there are several" do
      pg = create_pg("test-pg-sb-sync")
      standbys = Array.new(2) { create_postgres_server(resource: pg, is_representative: false) }
      with_stub_sshable do |cmds|
        post inject_standby_failure_path(pg), {}.to_json
        expect(last_response.status).to eq(200)
        expect(standbys.map(&:ubid)).to include(JSON.parse(last_response.body)["server"])
        expect(cmds.length).to eq(1)
      end
    end

    it "writes an audit_log row tagged inject_failure_standby_pg_kill" do
      pg = create_pg("test-pg-sb-audit")
      create_postgres_server(resource: pg, is_representative: false)
      with_stub_sshable do
        expect {
          post inject_standby_failure_path(pg), {}.to_json
        }.to change { DB[:audit_log].where(action: "inject_failure_standby_pg_kill").count }.by(1)
      end
    end
  end

  describe "POST /project/:project_id/clickgres-testing/:pg_name_or_id/inject-standby-replication-delay" do
    def inject_replication_delay_path(pg)
      "/project/#{project.ubid}/clickgres-testing/#{pg.name}/inject-standby-replication-delay"
    end

    it "returns 403 when failure injection is disabled" do
      ENV.delete("ENABLE_FAILURE_INJECTION")
      pg = create_pg("test-pg-rd-disabled")
      post inject_replication_delay_path(pg), {delay_ms: 200, duration: 60}.to_json
      expect(last_response.status).to eq(403)
    end

    it "requires delay_ms and duration at schema validation" do
      pg = create_pg("test-pg-rd-missing")
      expect {
        post inject_replication_delay_path(pg), {delay_ms: 200}.to_json
      }.to raise_error(Committee::InvalidRequest, /duration/)
    end

    it "rejects a delay_ms above the cap at schema validation" do
      pg = create_pg("test-pg-rd-too-long")
      expect {
        post inject_replication_delay_path(pg), {delay_ms: 10001, duration: 60}.to_json
      }.to raise_error(Committee::InvalidRequest, /delay_ms/)
    end

    it "returns 400 when the resource has no primary" do
      pg = create_pg("test-pg-rd-no-primary")
      pg.representative_server.update(is_representative: false)
      post inject_replication_delay_path(pg), {delay_ms: 200, duration: 60}.to_json
      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body).dig("error", "message")).to eq("No representative server found for this database")
    end

    it "returns 400 when the resource has no standby" do
      pg = create_pg("test-pg-rd-no-standby")
      post inject_replication_delay_path(pg), {delay_ms: 200, duration: 60}.to_json
      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body).dig("error", "message")).to eq("No standby server found for this database")
    end

    it "schedules the removal, then delays the standby's packets to the primary" do
      pg = create_pg("test-pg-rd-delay")
      primary_ip = pg.representative_server.vm.private_ipv4_string
      standby = create_postgres_server(resource: pg, is_representative: false)
      outputs = {"ip -o route get #{primary_ip}" => "#{primary_ip} dev ens5 src 10.0.0.2 uid 0 \\    cache \n"}
      with_stub_sshable(outputs:) do |cmds|
        post inject_replication_delay_path(pg), {delay_ms: 250, duration: 120}.to_json
        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)).to eq("server" => standby.ubid)
        expect(cmds).to eq([
          "ip -o route get #{primary_ip}",
          "sudo systemctl stop clickgres-replication-delay-clear.timer || true",
          "sudo systemd-run --collect --unit=clickgres-replication-delay-clear --on-active=120 --timer-property=AccuracySec=1s tc qdisc del dev ens5 root",
          "sudo tc qdisc del dev ens5 root || true",
          "sudo tc qdisc add dev ens5 root handle 1: prio bands 4",
          "sudo tc qdisc add dev ens5 parent 1:4 handle 40: netem delay 250ms limit 100000",
          "sudo tc filter add dev ens5 parent 1: protocol ip prio 1 u32 match ip dst #{primary_ip} flowid 1:4",
        ])
      end
    end

    it "writes an audit_log row tagged inject_failure_standby_replication_delay" do
      pg = create_pg("test-pg-rd-audit")
      create_postgres_server(resource: pg, is_representative: false)
      with_stub_sshable do
        expect {
          post inject_replication_delay_path(pg), {delay_ms: 200, duration: 60}.to_json
        }.to change { DB[:audit_log].where(action: "inject_failure_standby_replication_delay").count }.by(1)
      end
    end
  end

  describe "POST /project/:project_id/clickgres-testing/:pg_name_or_id/inject-archival-failure" do
    def inject_archival_failure_path(pg)
      "/project/#{project.ubid}/clickgres-testing/#{pg.name}/inject-archival-failure"
    end

    it "returns 403 when failure injection is disabled" do
      ENV.delete("ENABLE_FAILURE_INJECTION")
      pg = create_pg("test-pg-arch-disabled")
      post inject_archival_failure_path(pg), {duration: 60}.to_json
      expect(last_response.status).to eq(403)
    end

    it "requires duration at schema validation" do
      pg = create_pg("test-pg-arch-missing")
      expect {
        post inject_archival_failure_path(pg), {}.to_json
      }.to raise_error(Committee::InvalidRequest, /duration/)
    end

    it "returns 400 when the resource has no primary" do
      pg = create_pg("test-pg-arch-no-primary")
      pg.representative_server.update(is_representative: false)
      post inject_archival_failure_path(pg), {duration: 60}.to_json
      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body).dig("error", "message")).to eq("No representative server found for this database")
    end

    it "schedules the restart, then stops wal-g on the primary" do
      pg = create_pg("test-pg-arch-stop")
      with_stub_sshable do |cmds|
        post inject_archival_failure_path(pg), {duration: 90}.to_json
        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)).to eq("server" => pg.representative_server.ubid)
        expect(cmds).to eq([
          "sudo systemd-run --collect --on-active=90 --timer-property=AccuracySec=1s systemctl start wal-g",
          "sudo systemctl stop wal-g",
        ])
      end
    end

    it "writes an audit_log row tagged inject_failure_archival_stop" do
      pg = create_pg("test-pg-arch-audit")
      with_stub_sshable do
        expect {
          post inject_archival_failure_path(pg), {duration: 60}.to_json
        }.to change { DB[:audit_log].where(action: "inject_failure_archival_stop").count }.by(1)
      end
    end
  end

  describe "POST /project/:project_id/clickgres-testing/:pg_name_or_id/inject-listener-restart" do
    def inject_listener_restart_path(pg)
      "/project/#{project.ubid}/clickgres-testing/#{pg.name}/inject-listener-restart"
    end

    it "returns 403 when failure injection is disabled" do
      ENV.delete("ENABLE_FAILURE_INJECTION")
      pg = create_pg("test-pg-lr-disabled")
      post inject_listener_restart_path(pg), {}.to_json
      expect(last_response.status).to eq(403)
    end

    it "returns 400 when the resource has no wal-listener" do
      pg = create_pg("test-pg-lr-none")
      post inject_listener_restart_path(pg), {}.to_json
      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body).dig("error", "message")).to eq("No wal-listener found for this database")
    end

    it "merge-patches a restart nonce into the listener's custom resource" do
      pg, listener = listener_with_cluster("test-pg-lr-restart")
      api = "https://eks.example.com/apis/wal-listener.pg.clickhouse.com/v1"
      stub_api_resources(api, "wal-listener.pg.clickhouse.com/v1", {name: "wallisteners", singularName: "wallistener", namespaced: true, kind: "WalListener", verbs: ["get", "patch"]})
      patches = []
      stub_request(:patch, "#{api}/namespaces/wal-listeners/wallisteners/#{listener.name}")
        .with(headers: {"Content-Type" => "application/merge-patch+json"}) { patches << JSON.parse(it.body) }
        .to_return(headers: {"Content-Type" => "application/json"}, body: {kind: "WalListener", metadata: {name: listener.name}}.to_json)

      expect {
        post inject_listener_restart_path(pg), {}.to_json
      }.to change { DB[:audit_log].where(action: "inject_failure_listener_restart").count }.by(1)
      expect(last_response.status).to eq(200)
      body = JSON.parse(last_response.body)
      expect(body["listener"]).to eq(listener.ubid)
      expect(patches).to eq([{"spec" => {"objectStore" => {"params" => {"WAL_LISTENER_RESTART_NONCE" => body["nonce"]}}}}])
    end
  end

  describe "POST /project/:project_id/clickgres-testing/:pg_name_or_id/inject-listener-force-delete" do
    def inject_listener_force_delete_path(pg)
      "/project/#{project.ubid}/clickgres-testing/#{pg.name}/inject-listener-force-delete"
    end

    it "returns 403 when failure injection is disabled" do
      ENV.delete("ENABLE_FAILURE_INJECTION")
      pg = create_pg("test-pg-lfd-disabled")
      post inject_listener_force_delete_path(pg), {}.to_json
      expect(last_response.status).to eq(403)
    end

    it "returns 400 when the resource has no wal-listener" do
      pg = create_pg("test-pg-lfd-none")
      post inject_listener_force_delete_path(pg), {}.to_json
      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body).dig("error", "message")).to eq("No wal-listener found for this database")
    end

    it "deletes the listener pod with no grace period" do
      pg, listener = listener_with_cluster("test-pg-lfd-delete")
      api = "https://eks.example.com/api/v1"
      stub_api_resources(api, "v1", {name: "pods", singularName: "pod", namespaced: true, kind: "Pod", verbs: ["get", "delete"]})
      deletes = []
      stub_request(:delete, "#{api}/namespaces/wal-listeners/pods/wal-listener-#{pg.ubid}-0")
        .with { deletes << JSON.parse(it.body) }
        .to_return(headers: {"Content-Type" => "application/json"}, body: {kind: "Status", status: "Success"}.to_json)

      expect {
        post inject_listener_force_delete_path(pg), {}.to_json
      }.to change { DB[:audit_log].where(action: "inject_failure_listener_force_delete").count }.by(1)
      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)).to eq("listener" => listener.ubid)
      expect(deletes).to eq([{"apiVersion" => "v1", "kind" => "DeleteOptions", "gracePeriodSeconds" => 0}])
    end
  end

  describe "POST /project/:project_id/clickgres-testing/:pg_name_or_id/upgrade-rhizome" do
    it "returns 404 for nonexistent postgres resource" do
      post upgrade_path("nonexistent", "rhizome"), {}.to_json
      expect(last_response.status).to eq(404)
    end

    it "rolls install_rhizome across all servers standby-first when no list is given" do
      pg = create_pg("test-pg-rhizome")
      standby = create_postgres_server(resource: pg, is_representative: false)
      primary = pg.representative_server

      post upgrade_path(pg, "rhizome"), {}.to_json
      expect(last_response.status).to eq(200)
      body = JSON.parse(last_response.body)
      expect(body["servers"]).to eq([standby.ubid, primary.ubid])
      expect(body["semaphores_triggered"]).to eq(["install_rhizome"])

      strand = pg.strand.children_dataset.first(prog: "Postgres::TriggerServerUpgrade")
      expect(strand).not_to be_nil
      expect(strand.stack.first["server_ids"]).to contain_exactly(primary.id, standby.id)
      expect(strand.stack.first["semaphores"]).to eq(["install_rhizome"])
    end

    it "limits the rollout to the given servers list" do
      pg = create_pg("test-pg-rhizome-subset")
      standby = create_postgres_server(resource: pg, is_representative: false)

      post upgrade_path(pg, "rhizome"), {servers: [standby.ubid]}.to_json
      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)["servers"]).to eq([standby.ubid])
      strand = pg.strand.children_dataset.first(prog: "Postgres::TriggerServerUpgrade")
      expect(strand.stack.first["server_ids"]).to eq([standby.id])
    end

    it "treats an empty servers list as all servers" do
      pg = create_pg("test-pg-rhizome-empty")
      post upgrade_path(pg, "rhizome"), {servers: []}.to_json
      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)["servers"]).to eq([pg.representative_server.ubid])
    end

    it "deduplicates repeated server UBIDs" do
      pg = create_pg("test-pg-rhizome-dup")
      server = pg.representative_server

      post upgrade_path(pg, "rhizome"), {servers: [server.ubid, server.ubid]}.to_json
      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)["servers"]).to eq([server.ubid])
      strand = pg.strand.children_dataset.first(prog: "Postgres::TriggerServerUpgrade")
      expect(strand.stack.first["server_ids"]).to eq([server.id])
    end

    it "returns 404 when a given server does not belong to the resource" do
      pg = create_pg("test-pg-rhizome-badsrv")
      post upgrade_path(pg, "rhizome"), {servers: ["stnotarealserver000000000"]}.to_json
      expect(last_response.status).to eq(404)
    end

    it "writes an audit_log row tagged upgrade_rhizome" do
      pg = create_pg("test-pg-rhizome-audit")
      expect {
        post upgrade_path(pg, "rhizome"), {}.to_json
      }.to change { DB[:audit_log].where(action: "upgrade_rhizome").count }.by(1)
      expect(last_response.status).to eq(200)
    end

    it "looks up postgres resource by UBID" do
      pg = create_pg("test-pg-rhizome-ubid")
      post "/project/#{project.ubid}/clickgres-testing/#{pg.ubid}/upgrade-rhizome", {}.to_json
      expect(last_response.status).to eq(200)
    end
  end

  describe "POST /project/:project_id/clickgres-testing/:pg_name_or_id/upgrade-telemetry" do
    it "returns 404 for nonexistent postgres resource" do
      post upgrade_path("nonexistent", "telemetry"), {}.to_json
      expect(last_response.status).to eq(404)
    end

    it "rolls configure_metrics and configure_logs across the resource's servers" do
      pg = create_pg("test-pg-telemetry")

      post upgrade_path(pg, "telemetry"), {}.to_json
      expect(last_response.status).to eq(200)
      body = JSON.parse(last_response.body)
      expect(body["servers"]).to eq([pg.representative_server.ubid])
      expect(body["semaphores_triggered"]).to eq(["configure_metrics", "configure_logs"])

      strand = pg.strand.children_dataset.first(prog: "Postgres::TriggerServerUpgrade")
      expect(strand.stack.first["semaphores"]).to eq(["configure_metrics", "configure_logs"])
    end

    it "writes an audit_log row tagged upgrade_telemetry" do
      pg = create_pg("test-pg-telemetry-audit")
      expect {
        post upgrade_path(pg, "telemetry"), {}.to_json
      }.to change { DB[:audit_log].where(action: "upgrade_telemetry").count }.by(1)
      expect(last_response.status).to eq(200)
    end

    it "looks up postgres resource by UBID" do
      pg = create_pg("test-pg-telemetry-ubid")
      post "/project/#{project.ubid}/clickgres-testing/#{pg.ubid}/upgrade-telemetry", {}.to_json
      expect(last_response.status).to eq(200)
    end
  end

  describe "GET /project/:project_id/clickgres-testing/:pg_name_or_id/rhizome-status" do
    it "returns 404 for nonexistent postgres resource" do
      get rhizome_status_path("nonexistent")
      expect(last_response.status).to eq(404)
    end

    it "reports up_to_date when the recorded commit matches the current control plane commit" do
      allow(Config).to receive(:git_commit_hash).and_return("commit-current")
      pg = create_pg("test-pg-rhz-ok")
      record_rhizome(pg, commit: "commit-current")

      get rhizome_status_path(pg)
      expect(last_response.status).to eq(200)
      body = JSON.parse(last_response.body)
      expect(body["folder"]).to eq("postgres")
      expect(body["expected_commit"]).to eq("commit-current")
      expect(body["up_to_date"]).to be(true)
      expect(body["servers"].length).to eq(1)
      expect(body["servers"][0]).to include(
        "server" => pg.representative_server.ubid,
        "representative" => true,
        "commit" => "commit-current",
        "up_to_date" => true,
      )
      expect(body["servers"][0]["installed_at"]).to be_a(String)
    end

    it "reports not up_to_date when a server's recorded commit is stale" do
      allow(Config).to receive(:git_commit_hash).and_return("commit-current")
      pg = create_pg("test-pg-rhz-stale")
      record_rhizome(pg, commit: "commit-old")

      get rhizome_status_path(pg)
      body = JSON.parse(last_response.body)
      expect(body["up_to_date"]).to be(false)
      expect(body["servers"][0]["up_to_date"]).to be(false)
    end

    it "reports null fields and not up_to_date when rhizome was never installed" do
      pg = create_pg("test-pg-rhz-missing")

      get rhizome_status_path(pg)
      body = JSON.parse(last_response.body)
      expect(body["up_to_date"]).to be(false)
      expect(body["servers"][0]).to include(
        "commit" => nil, "installed_at" => nil, "up_to_date" => false,
      )
    end

    it "does not write an audit_log row" do
      pg = create_pg("test-pg-rhz-audit")
      expect { get rhizome_status_path(pg) }
        .not_to change { DB[:audit_log].count }
      expect(last_response.status).to eq(200)
    end
  end

  describe "GET /project/:project_id/clickgres-testing/:pg_name_or_id/availability-zones" do
    def availability_zones_path(pg_or_name)
      name_or_id = pg_or_name.is_a?(String) ? pg_or_name : pg_or_name.name
      "/project/#{project.ubid}/clickgres-testing/#{name_or_id}/availability-zones"
    end

    it "returns 404 for nonexistent postgres resource" do
      get availability_zones_path("nonexistent")
      expect(last_response.status).to eq(404)
    end

    it "reports the zone name and physical zone id of AWS servers, primary first" do
      location = Location.create(name: "us-east-1", provider: "aws", ui_name: "AWS", display_name: "AWS us-east-1", visible: true)
      pg = create_pg("test-pg-az-aws")
      standby = create_postgres_server(resource: pg, is_representative: false)
      provisioning = create_postgres_server(resource: pg, is_representative: false)
      pg.update(location_id: location.id)
      primary = pg.representative_server
      NicAwsResource.create_with_id(primary.vm.user_nic, subnet_az: "a")
      AwsInstance.create_with_id(primary.vm, az_id: "use1-az4")
      NicAwsResource.create_with_id(standby.vm.user_nic, subnet_az: "b")
      NicAwsResource.create_with_id(provisioning.vm.user_nic)

      expect { get availability_zones_path(pg) }.not_to change { DB[:audit_log].count }
      expect(last_response.status).to eq(200)
      body = JSON.parse(last_response.body)
      expect(body.slice("provider", "location")).to eq("provider" => "aws", "location" => "us-east-1")
      expect(body["servers"][0]).to eq("server" => primary.ubid, "role" => "primary", "representative" => true, "availability_zone" => "us-east-1a", "availability_zone_id" => "use1-az4")
      expect(body["servers"][1..]).to contain_exactly(
        {"server" => standby.ubid, "role" => "standby", "representative" => false, "availability_zone" => "us-east-1b", "availability_zone_id" => nil},
        {"server" => provisioning.ubid, "role" => "standby", "representative" => false, "availability_zone" => nil, "availability_zone_id" => nil},
      )
    end

    it "reports the zone name as both fields for GCP servers" do
      location = Location.create(name: "gcp-us-central1", provider: "gcp", ui_name: "GCP", display_name: "GCP us-central1", visible: true)
      pg = create_pg("test-pg-az-gcp")
      standby = create_postgres_server(resource: pg, is_representative: false)
      pg.update(location_id: location.id)
      VmGcpResource.create_with_id(pg.representative_server.vm, location_az_id: LocationAz.create(location_id: location.id, az: "c").id)

      get availability_zones_path(pg)
      expect(JSON.parse(last_response.body)["servers"]).to eq([
        {"server" => pg.representative_server.ubid, "role" => "primary", "representative" => true, "availability_zone" => "us-central1-c", "availability_zone_id" => "us-central1-c"},
        {"server" => standby.ubid, "role" => "standby", "representative" => false, "availability_zone" => nil, "availability_zone_id" => nil},
      ])
    end

    it "reports null zones for servers without availability zones and replica roles for read replicas" do
      pg = create_pg("test-pg-az-metal")
      pg.representative_server.update(timeline_access: "fetch")

      get availability_zones_path(pg)
      expect(JSON.parse(last_response.body)).to eq(
        "provider" => "hetzner",
        "location" => pg.location.name,
        "servers" => [
          {"server" => pg.representative_server.ubid, "role" => "replica", "representative" => true, "availability_zone" => nil, "availability_zone_id" => nil},
        ],
      )
    end
  end

  describe "GET /project/:project_id/clickgres-testing/:pg_name_or_id/convergence" do
    it "is reachable even when failure injection is disabled" do
      ENV.delete("ENABLE_FAILURE_INJECTION")
      pg = create_pg("test-pg-conv-no-gate")
      get convergence_path(pg)
      expect(last_response.status).to eq(200)
    end

    it "returns 404 for nonexistent postgres resource" do
      get convergence_path("nonexistent")
      expect(last_response.status).to eq(404)
    end

    it "reports not converged for a freshly assembled resource" do
      pg = create_pg("test-pg-conv-fresh")
      get convergence_path(pg)
      expect(last_response.status).to eq(200)
      body = JSON.parse(last_response.body)
      expect(body["converged"]).to be(false)
      # A freshly assembled resource hasn't reached `wait` on its servers yet,
      # so at minimum servers_not_ready should be reported.
      expect(body["reasons"]).to include("servers_not_ready")
    end

    it "reports converged when all checks pass" do
      pg = create_pg("test-pg-conv-ok")
      # Drive real state instead of stubs (allow_any_instance_of doesn't work
      # in frozen mode): move all strands to `wait` and clear assemble-time
      # semaphores like initial_provisioning.
      strand_ids = pg.servers.map(&:id) + [pg.id]
      DB[:strand].where(id: strand_ids).update(label: "wait")
      DB[:semaphore].where(strand_id: strand_ids).delete

      get convergence_path(pg)
      expect(last_response.status).to eq(200)
      body = JSON.parse(last_response.body)
      expect(body).to eq("converged" => true, "reasons" => [], "pending_semaphores" => [])
    end

    it "lists each failed check in reasons" do
      pg = create_pg("test-pg-conv-failing")
      # Leave strands at their initial (non-wait) labels → servers_not_ready.
      # incr_recycle_unavailable_server → needs_recycling? → needs_convergence?
      # incr_unplanned_take_over → taking_over? → ongoing_failover?
      # Both also count as pending semaphores.
      server = pg.representative_server
      server.incr_recycle_unavailable_server
      server.incr_unplanned_take_over

      get convergence_path(pg)
      body = JSON.parse(last_response.body)
      expect(body["converged"]).to be(false)
      expect(body["reasons"]).to include("needs_convergence", "servers_not_ready", "ongoing_failover", "pending_semaphores")
    end

    it "reports pending_semaphores excluding persistent markers" do
      pg = create_pg("test-pg-conv-sems")
      strand_ids = pg.servers.map(&:id) + [pg.id]
      DB[:strand].where(id: strand_ids).update(label: "wait")
      DB[:semaphore].where(strand_id: strand_ids).delete

      server = pg.representative_server
      server.incr_restart
      server.incr_checkup
      server.incr_ignore_instance_size_mismatch
      pg.incr_use_different_az
      pg.incr_storage_auto_scale_action_performed_80
      pg.incr_storage_auto_scale_action_performed_85
      pg.incr_storage_auto_scale_action_performed_90
      pg.incr_storage_auto_scale_canceled

      get convergence_path(pg)
      body = JSON.parse(last_response.body)
      expect(body["converged"]).to be(false)
      expect(body["reasons"]).to eq(["pending_semaphores"])
      expect(body["pending_semaphores"]).to eq(["restart"])
    end

    it "reports pending_upgrade_rollout while a TriggerServerUpgrade strand is active" do
      pg = create_pg("test-pg-conv-rollout")
      strand_ids = pg.servers.map(&:id) + [pg.id]
      DB[:strand].where(id: strand_ids).update(label: "wait")
      DB[:semaphore].where(strand_id: strand_ids).delete
      Strand.create(
        prog: "Postgres::TriggerServerUpgrade", label: "wait_primary", parent_id: pg.id,
        stack: [{"subject_id" => pg.id, "server_ids" => pg.servers.map(&:id), "semaphores" => ["install_rhizome"]}],
      )

      get convergence_path(pg)
      body = JSON.parse(last_response.body)
      expect(body["converged"]).to be(false)
      expect(body["reasons"]).to eq(["pending_upgrade_rollout"])
    end

    it "reports converging while a ConvergePostgresResource strand is active" do
      pg = create_pg("test-pg-conv-converging")
      strand_ids = pg.servers.map(&:id) + [pg.id]
      DB[:strand].where(id: strand_ids).update(label: "wait")
      DB[:semaphore].where(strand_id: strand_ids).delete
      Strand.create(prog: "Postgres::ConvergePostgresResource", label: "wait_for_maintenance_window", parent_id: pg.id, stack: [{"subject_id" => pg.id}])

      get convergence_path(pg)
      body = JSON.parse(last_response.body)
      expect(body["converged"]).to be(false)
      expect(body["reasons"]).to eq(["converging"])
    end

    it "reports servers_busy when a server beyond the target count is not in wait" do
      pg = create_pg("test-pg-conv-busy")
      standby = create_postgres_server(resource: pg, is_representative: false)
      strand_ids = pg.servers.map(&:id) + [pg.id]
      DB[:strand].where(id: strand_ids).update(label: "wait")
      DB[:semaphore].where(strand_id: strand_ids).delete
      standby.strand.update(label: "configure")

      get convergence_path(pg)
      body = JSON.parse(last_response.body)
      expect(body["converged"]).to be(false)
      expect(body["reasons"]).to include("servers_busy")
      expect(body["reasons"]).not_to include("servers_not_ready")
    end

    it "reports wal_listener_not_ready until the listener strand reaches wait" do
      pg = create_pg("test-pg-conv-listener")
      strand_ids = pg.servers.map(&:id) + [pg.id]
      DB[:strand].where(id: strand_ids).update(label: "wait")
      DB[:semaphore].where(strand_id: strand_ids).delete
      listener = PostgresWalListener.create(postgres_resource_id: pg.id, name: "#{pg.ubid}-listener", connection_status: "connected")
      Strand.create_with_id(listener, prog: "Postgres::PostgresWalListenerNexus", label: "wait_synchronized")

      get convergence_path(pg)
      expect(JSON.parse(last_response.body)["reasons"]).to eq(["needs_convergence", "wal_listener_not_ready"])

      listener.strand.update(label: "wait")
      get convergence_path(pg)
      expect(JSON.parse(last_response.body)["reasons"]).to eq(["needs_convergence"])
    end

    it "looks up postgres resource by UBID" do
      pg = create_pg("test-pg-conv-ubid")
      get "/project/#{project.ubid}/clickgres-testing/#{pg.ubid}/convergence"
      expect(last_response.status).to eq(200)
    end

    it "does not write an audit_log row" do
      pg = create_pg("test-pg-conv-audit")
      expect { get convergence_path(pg) }
        .not_to change { DB[:audit_log].where(Sequel.lit("? = ANY(object_ids)", pg.id)).count }
      expect(last_response.status).to eq(200)
    end
  end
end
