# frozen_string_literal: true

class Clover
  # Audit-log action strings written by postgres_inject_failure.
  # Defined here (not in helpers/general.rb's SUPPORTED_ACTIONS) so the entire
  # failure-injection feature stays in clickhouse-fork-only files.
  POSTGRES_FAILURE_INJECTION_ACTIONS = %w[
    inject_failure_os_shutdown
    inject_failure_pg_restart
    inject_failure_pg_service_stop
    inject_failure_standby_pg_kill
    inject_failure_standby_replication_delay
    inject_failure_archival_stop
    inject_failure_listener_restart
    inject_failure_listener_force_delete
  ].freeze

  REPLICATION_DELAY_CLEAR_UNIT = "clickgres-replication-delay-clear"

  def postgres_inject_failure(pg, failure_type)
    server = pg.representative_server
    raise CloverError.new(400, "InvalidRequest", "No representative server found for this database") unless server

    sshable = server.vm.sshable
    # Audit the attempt before issuing the SSH command so the audit row survives
    # even if the command (or the SSH connection) fails — the request itself
    # is the auditable event.
    write_failure_injection_audit_log(pg, failure_type)
    no_audit_log
    case failure_type
    when "pg_service_stop"
      sshable.cmd("sudo pg_ctlcluster :version main stop -m smart", version: server.version)
    when "os_shutdown"
      begin
        sshable.cmd("sudo shutdown -h now")
      rescue *::Sshable::SSH_CONNECTION_ERRORS, ::Sshable::SshError
        # Expected: SSH connection drops when the machine goes down.
        nil
      end
    else # "pg_restart" — least consequential default; OpenAPI enum constrains failure_type to one of three values
      sshable.cmd("sudo pg_ctlcluster :version main restart", version: server.version)
    end

    204
  end

  def postgres_inject_standby_failure(pg, recover_time)
    server = pg.servers.select(&:standby?).sample
    raise CloverError.new(400, "InvalidRequest", "No standby server found for this database") unless server

    sshable = server.vm.sshable
    write_failure_injection_audit_log(pg, "standby_pg_kill")
    no_audit_log
    # Scheduled before the kill so a dropped connection can't strand the standby down.
    if recover_time
      sshable.cmd("sudo systemd-run --collect --on-active=:recover_time --timer-property=AccuracySec=1s systemctl start postgresql@:version-main", recover_time:, version: server.version)
    end
    sshable.cmd("sudo systemctl kill --signal=SIGKILL postgresql@:version-main", version: server.version)

    {server: server.ubid}
  end

  def postgres_inject_standby_replication_delay(pg, delay_ms, duration)
    primary = pg.representative_server
    raise CloverError.new(400, "InvalidRequest", "No representative server found for this database") unless primary
    server = pg.servers.select(&:standby?).sample
    raise CloverError.new(400, "InvalidRequest", "No standby server found for this database") unless server

    primary_ip = primary.vm.private_ipv4_string
    sshable = server.vm.sshable
    write_failure_injection_audit_log(pg, "standby_replication_delay")
    no_audit_log
    dev = sshable.cmd("ip -o route get :primary_ip", primary_ip:)[/\bdev (\S+)/, 1]

    sshable.cmd("sudo systemctl stop :unit.timer || true", unit: REPLICATION_DELAY_CLEAR_UNIT)
    sshable.cmd("sudo systemd-run --collect --unit=:unit --on-active=:duration --timer-property=AccuracySec=1s tc qdisc del dev :dev root", unit: REPLICATION_DELAY_CLEAR_UNIT, duration:, dev:)
    # The default priomap never uses band 4; netem's default limit of 1000 packets overflows.
    sshable.cmd("sudo tc qdisc del dev :dev root || true", dev:)
    sshable.cmd("sudo tc qdisc add dev :dev root handle 1: prio bands 4", dev:)
    sshable.cmd("sudo tc qdisc add dev :dev parent 1:4 handle 40: netem delay :delay limit 100000", dev:, delay: "#{delay_ms}ms")
    sshable.cmd("sudo tc filter add dev :dev parent 1: protocol ip prio 1 u32 match ip dst :primary_ip flowid 1:4", dev:, primary_ip:)

    {server: server.ubid}
  end

  def postgres_inject_archival_failure(pg, duration)
    server = pg.representative_server
    raise CloverError.new(400, "InvalidRequest", "No representative server found for this database") unless server

    sshable = server.vm.sshable
    write_failure_injection_audit_log(pg, "archival_stop")
    no_audit_log
    sshable.cmd("sudo systemd-run --collect --on-active=:duration --timer-property=AccuracySec=1s systemctl start wal-g", duration:)
    sshable.cmd("sudo systemctl stop wal-g")

    {server: server.ubid}
  end

  def postgres_inject_listener_restart(pg)
    listener = pg.wal_listener
    raise CloverError.new(400, "InvalidRequest", "No wal-listener found for this database") unless listener

    write_failure_injection_audit_log(pg, "listener_restart")
    no_audit_log
    nonce = Time.now.to_i.to_s
    pg.wal_listener_cluster.client.inject_failure_restart_wal_listener(listener.name, nonce)

    {listener: listener.ubid, nonce:}
  end

  def postgres_inject_listener_force_delete(pg)
    listener = pg.wal_listener
    raise CloverError.new(400, "InvalidRequest", "No wal-listener found for this database") unless listener

    write_failure_injection_audit_log(pg, "listener_force_delete")
    no_audit_log
    pg.wal_listener_cluster.client.inject_failure_delete_pod("wal-listener-#{pg.ubid}-0")

    {listener: listener.ubid}
  end

  private

  # Writes an audit_log row directly, bypassing helpers/general.rb's
  # SUPPORTED_ACTIONS guard. Keeps the SUPPORTED_ACTIONS list (which upstream
  # actively edits) untouched in this fork.
  def write_failure_injection_audit_log(pg, failure_type)
    action = "inject_failure_#{failure_type}"
    DB[:audit_log].returning(nil).insert(
      project_id: @project.id,
      ubid_type: ::PostgresResource.ubid_type,
      action:,
      subject_id: current_account.id,
      object_ids: Sequel.pg_array([pg.id], :uuid),
    )
  end
end
