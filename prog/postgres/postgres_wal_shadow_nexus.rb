# frozen_string_literal: true

class Prog::Postgres::PostgresWalShadowNexus < Prog::Base
  include OtelTokenMethods

  subject_is :postgres_wal_shadow

  frame_accessor :vm_size, :storage_size_gib, :otel_token_jwt, :installing_version

  DAEMON_ERROR_LINE = /\A\s*(?:Error|ERROR|error):\s*(\S.*)\z/
  PAGE_SUMMARY_ERROR_CHARS = 200

  def self.assemble(postgres_resource_id, ch_config:, vm_size: nil, storage_size_gib: nil)
    postgres_resource = PostgresResource[postgres_resource_id]
    fail "No existing PostgresResource" unless postgres_resource
    fail "walshadow already exists for this PostgresResource" if postgres_resource.postgres_wal_shadow

    location = postgres_resource.location
    vm_size ||= PostgresWalShadow.default_vm_size(location, PostgresWalShadow.vm_size_option(postgres_resource.target_vm_size))
    chosen = Validation.validate_vm_size(vm_size, PostgresWalShadow.vm_size_option(vm_size)&.arch)
    Validation.validate_billing_rate("VmVCpu", chosen.family, location.name)
    unless PostgresWalShadow.instance_store?(location, chosen)
      fail Validation::ValidationFailed.new({vm_size: "\"#{vm_size}\" has no instance store for walshadow state"})
    end
    storage_size_gib ||= PostgresWalShadow::DEFAULT_STORAGE_SIZE_GIB
    PostgresWalShadow.validate_ch_config!(ch_config)

    DB.transaction do
      postgres_wal_shadow = PostgresWalShadow.create(
        project_id: postgres_resource.project_id,
        postgres_resource_id:,
        base_ch_config: ch_config,
        image_family: postgres_resource.target_image_family,
      )
      # child of the resource strand: destroy fans out here and reaps the VM before subnet teardown
      Strand.create_with_id(postgres_wal_shadow, prog: "Postgres::PostgresWalShadowNexus", label: "start", parent_id: postgres_resource_id, stack: [{"vm_size" => vm_size, "storage_size_gib" => storage_size_gib}])
    end
  end

  # operator escape hatch to replace the base config; the API path mutates api_ch_config
  def self.update_config(postgres_wal_shadow, ch_config)
    PostgresWalShadow.validate_ch_config!(ch_config)
    postgres_wal_shadow.update(base_ch_config: ch_config)
    postgres_wal_shadow.incr_update_config
  end

  def self.upgrade(postgres_wal_shadow, version)
    postgres_wal_shadow.update(target_walshadow_version: version)
    postgres_wal_shadow.incr_upgrade
  end

  def postgres_resource
    postgres_wal_shadow.postgres_resource
  end

  def vm
    postgres_wal_shadow.vm
  end

  def pg_version
    postgres_resource.representative_server.version
  end

  def before_run
    when_destroy_set? do
      hop_destroy unless %w[destroy wait_vm_destroyed].include?(strand.label)
    end

    # primary changed mid-provision; earlier labels have not yet read source host
    when_restart_set? do
      decr_restart
      if %w[start_daemon configure_otel wait].include?(strand.label)
        # registered before any ssh so an unreachable VM still pages
        register_deadline("wait", 30 * 60, message: "finish restarting")
        hop_restart
      end
    end
  end

  # unpaused state from old primary cannot cross promotion, see walshadow docs/failover.md.
  # daemon-reload since start_daemon may not have loaded the unit yet
  label def restart
    vm.sshable.cmd("sudo systemctl daemon-reload && sudo systemctl stop walshadow && sudo find /var/lib/walshadow -mindepth 1 -delete")
    # wipe drops state from abandoned branch, stuck rebuild pages via wait deadline
    Page.from_tag_parts("WalShadowSwitchoverGateTimeout", postgres_wal_shadow.id)&.incr_resolve
    hop_write_config
  end

  label def start
    # bound the whole provision so a stuck step pages instead of retrying invisibly
    register_deadline("wait", 30 * 60, message: "finish provisioning")
    wal_level = postgres_resource.representative_server.run_query("SHOW wal_level")
    fail "walshadow requires wal_level=logical, got #{wal_level}; set via user_config and restart servers first" unless wal_level == "logical"
    hop_create_vm
  end

  label def create_vm
    arch = PostgresWalShadow.vm_size_option(vm_size).arch
    boot_image = postgres_wal_shadow.boot_image(pg_version, arch)
    vm_st = Prog::Vm::Nexus.assemble_with_sshable(
      postgres_resource.project_id,
      sshable_unix_user: "ubi",
      location_id: postgres_resource.location_id,
      name: "#{postgres_resource.ubid}-pw",
      size: vm_size,
      arch:,
      boot_image:,
      private_subnet_id: postgres_resource.private_subnet_id,
      enable_ip4: true,
      use_separate_management_nic: postgres_resource.location.aws?,
      # GCE bundles its local SSDs with the -lssd machine type, which it only
      # picks when a non-boot volume is requested.
      storage_volumes: [
        {encrypted: true, size_gib: Config.postgres_boot_disk_size_gib},
        {encrypted: true, size_gib: storage_size_gib},
      ],
    )
    postgres_wal_shadow.update(vm_id: vm_st.id)
    postgres_wal_shadow.vm.add_vm_firewall(postgres_resource.internal_firewall)
    hop_wait_vm
  end

  label def wait_vm
    nap 5 unless vm.strand.label == "wait"
    hop_attach_backup_policy
  end

  # Policy changes are eventually consistent; rhizome bootstrap and config
  # writes that follow are the slack before the daemon first reads the bucket.
  label def attach_backup_policy
    postgres_wal_shadow.attach_backup_policy_if_needed
    hop_bootstrap_rhizome
  end

  label def bootstrap_rhizome
    bud Prog::BootstrapRhizome, {"target_folder" => "postgres", "subject_id" => vm.id, "user" => "ubi", "no_bundler_install" => true}
    hop_wait_bootstrap_rhizome
  end

  label def wait_bootstrap_rhizome
    reap(:mount_instance_store, nap: 5)
  end

  label def mount_instance_store
    case vm.sshable.d_check("mount_walshadow_instance_store")
    when "Succeeded"
      vm.sshable.d_clean("mount_walshadow_instance_store")
      hop_run_init_script
    when "Failed", "NotStarted"
      vm.sshable.d_run("mount_walshadow_instance_store", "sudo", "postgres/bin/mount-walshadow-instance-store", "/var/lib/walshadow")
    end
    nap 5
  end

  # resource init script stages extension debs into package cache, as on servers
  label def run_init_script
    hop_install_packages unless (init_script = postgres_resource.init_script)

    case vm.sshable.d_check("run_init_script")
    when "Succeeded"
      hop_install_packages
    when "Failed", "NotStarted"
      vm.sshable.cmd("sudo tee postgres/bin/init_script.sh > /dev/null", stdin: init_script.init_script.gsub("\r\n", "\n"))
      vm.sshable.cmd("sudo chmod +x postgres/bin/init_script.sh")
      vm.sshable.d_run("run_init_script", "./postgres/bin/init_script.sh", "walshadow", stdin: postgres_resource.name)
    end
    nap 5
  end

  # shadow and bootstrap oracle need every library source can load
  # unlike container image, VM images always ship package cache, so no PostgresSetup#install_packages guard
  label def install_packages
    case vm.sshable.d_check("install_postgresql_packages")
    when "Succeeded"
      vm.sshable.d_clean("install_postgresql_packages")
      hop_write_config
    when "Failed", "NotStarted"
      vm.sshable.d_run("install_postgresql_packages", "sudo", "install-postgresql-packages", pg_version)
    end
    nap 5
  end

  label def write_config
    write_certificates
    install_runner
    write_unit_file
    write_base_config
    write_backup_config
    write_api_config
    write_source_config
    hop_start_daemon
  end

  label def start_daemon
    vm.sshable.cmd("sudo systemctl daemon-reload && sudo systemctl enable --now walshadow")
    hop_configure_otel
  end

  label def configure_otel
    decr_configure_otel
    hop_wait unless Config.postgres_otel_otlp_export_enabled && postgres_wal_shadow.otel_otlp_destination

    vm.sshable.write_file("/home/otelcol/otel-config-override.yaml", WalshadowOtelConfig.new(**otel_config_params).to_config, user: "otelcol")
    vm.sshable.write_file("/home/otelcol/otel-config.yaml", WalshadowOtelConfig.base_config, user: "otelcol")
    write_otel_token(postgres_wal_shadow)
    vm.sshable.cmd("sudo systemctl enable --now node_exporter")
    vm.sshable.cmd("sudo systemctl enable --now otelcol-contrib")
    vm.sshable.cmd("sudo systemctl reload otelcol-contrib || sudo systemctl restart otelcol-contrib")
    hop_wait
  end

  label def wait
    when_refresh_certificates_set? do
      decr_refresh_certificates
      write_certificates
    end

    when_update_config_set? do
      decr_update_config
      write_base_config
      write_backup_config
      write_api_config
      vm.sshable.cmd("sudo systemctl reload walshadow")
    end

    # kept set on failure so next pass retries
    when_resume_set? do
      postgres_wal_shadow.switchover_resume
      decr_resume
      unregister_deadline(nil)
    rescue Sshable::SshError, *Sshable::SSH_CONNECTION_ERRORS => e
      register_deadline(nil, 10 * 60, message: "resume after a switchover")
      Clog.emit("walshadow switchover resume failed", Util.exception_to_hash(e, into: {postgres_wal_shadow: postgres_wal_shadow.ubid}))
    end

    when_configure_otel_set? do
      register_deadline("wait", 15 * 60, message: "configure OpenTelemetry")
      hop_configure_otel
    end

    write_otel_token(postgres_wal_shadow) if Config.postgres_otel_otlp_export_enabled && postgres_wal_shadow.otel_otlp_destination && otel_token_needs_refresh?

    refresh_status

    when_upgrade_set? do
      if !postgres_wal_shadow.needs_upgrade?
        decr_upgrade
      elsif postgres_wal_shadow.upgradable?
        decr_upgrade
        hop_upgrade
      end
    end

    nap 30
  end

  label def upgrade
    hop_wait unless postgres_wal_shadow.needs_upgrade? && postgres_wal_shadow.upgradable?

    self.installing_version = postgres_wal_shadow.target_walshadow_version
    hop_upgrade_rhizome
  end

  label def upgrade_rhizome
    register_deadline("wait", 30 * 60, message: "upgrade rhizome")
    bud Prog::InstallRhizome, {"target_folder" => "postgres", "subject_id" => vm.id}
    hop_wait_upgrade_rhizome
  end

  label def wait_upgrade_rhizome
    reap(:install_release, nap: 5)
  end

  label def install_release
    case vm.sshable.d_check("install_walshadow")
    when "Succeeded"
      vm.sshable.d_clean("install_walshadow")
      hop_restart_daemon
    when "Failed"
      Prog::PageNexus.assemble("#{postgres_wal_shadow.ubid} walshadow binary install failed",
        ["WalShadowInstallFailed", postgres_wal_shadow.id],
        [postgres_wal_shadow.ubid, postgres_resource.ubid],
        resource_id: postgres_wal_shadow.id)
      vm.sshable.d_clean("install_walshadow")
      hop_wait
    when "NotStarted"
      arch = PostgresWalShadow.vm_size_option(vm_size).arch
      release = postgres_wal_shadow.release_checksums(installing_version, pg_version, arch)
      vm.sshable.d_run("install_walshadow", "sudo", "postgres/bin/install-walshadow",
        postgres_wal_shadow.release_base(installing_version), installing_version, arch, pg_version,
        release.archive_sha256, release.module_archive_sha256, postgres_wal_shadow.image_family)
    end

    nap 10
  end

  label def restart_daemon
    register_deadline("wait", 15 * 60, message: "restart the walshadow daemon")
    refresh_status
    nap 30 unless postgres_wal_shadow.upgradable?

    write_certificates
    install_runner
    write_unit_file
    # so NRestarts counts only what this restart provokes
    vm.sshable.cmd("sudo systemctl daemon-reload && sudo systemctl reset-failed walshadow && sudo systemctl restart walshadow")
    hop_wait_daemon_healthy
  end

  label def wait_daemon_healthy
    refresh_status
    unless postgres_wal_shadow.status_fresh? && postgres_wal_shadow.status["source_timeline"].to_i > 0
      hop_revert_release if postgres_wal_shadow.daemon_restarting?
      nap 30
    end

    postgres_wal_shadow.update(walshadow_version: postgres_wal_shadow.installed_walshadow_version)
    Page.from_tag_parts("WalShadowInstallFailed", postgres_wal_shadow.id)&.incr_resolve
    hop_wait
  end

  label def revert_release
    vm.sshable.cmd("sudo postgres/bin/revert-walshadow :pg_version", pg_version:)
    vm.sshable.cmd("sudo systemctl reset-failed walshadow && sudo systemctl restart walshadow")
    Prog::PageNexus.assemble("#{postgres_wal_shadow.ubid} reverted a walshadow release that would not run",
      ["WalShadowInstallFailed", postgres_wal_shadow.id],
      [postgres_wal_shadow.ubid, postgres_resource.ubid],
      resource_id: postgres_wal_shadow.id)
    hop_wait
  end

  label def destroy
    decr_destroy
    reap(nap: 5) do
      postgres_wal_shadow.detach_backup_policy_if_needed
      vm&.incr_destroy
      hop_wait_vm_destroyed
    end
  end

  label def wait_vm_destroyed
    nap 5 if vm
    # resolve every page about the walshadow so none orphans after it is gone
    Page.incr_resolve(Page.active.for_resource(postgres_wal_shadow.id).select(:id))
    postgres_wal_shadow.destroy
    pop "walshadow destroyed"
  end

  # base config is operator-owned; the API fragment lives in ch-config.d/50-api.toml
  def write_base_config
    vm.sshable.cmd("sudo install -d /etc/walshadow && sudo install -d -o postgres -g postgres /etc/walshadow/ch-config.d && sudo install -m 600 -o postgres -g postgres /dev/null /etc/walshadow/ch-config.toml && sudo tee /etc/walshadow/ch-config.toml > /dev/null", stdin: postgres_wal_shadow.base_ch_config, log: false)
  end

  def write_backup_config
    vm.sshable.cmd("sudo install -m 600 -o postgres -g postgres /dev/null /etc/walshadow/ch-config.d/10-backup.toml && sudo tee /etc/walshadow/ch-config.d/10-backup.toml > /dev/null", stdin: postgres_wal_shadow.backup_config_toml)
  end

  # API-owned fragment, deep-merged over base by the daemon in filename order
  def write_api_config
    vm.sshable.cmd("sudo install -m 600 -o postgres -g postgres /dev/null /etc/walshadow/ch-config.d/50-api.toml && sudo tee /etc/walshadow/ch-config.d/50-api.toml > /dev/null", stdin: postgres_wal_shadow.api_config_toml, log: false)
  end

  # seeds the ctl-owned fragment before first start, later switchover repoints merge into it
  def write_source_config
    vm.sshable.cmd("sudo install -m 600 -o postgres -g postgres /dev/null /etc/walshadow/ch-config.d/90-ctl.toml && sudo tee /etc/walshadow/ch-config.d/90-ctl.toml > /dev/null", stdin: postgres_wal_shadow.source_config_toml(postgres_resource.representative_server))
  end

  # temp file + atomic rename so a refresh never exposes a truncated key while
  # the daemon is running; root:cert_readers 640 keeps the key off world read
  # while postgres (a cert_readers member per setup_base.sh) can still read it
  def write_certificates
    if (ca_certs = postgres_resource.ca_certificates)
      vm.sshable.cmd("sudo install -m 640 -g cert_readers /dev/null /etc/ssl/certs/server-ca.crt.tmp && sudo tee /etc/ssl/certs/server-ca.crt.tmp > /dev/null && sudo mv /etc/ssl/certs/server-ca.crt.tmp /etc/ssl/certs/server-ca.crt", stdin: ca_certs)
    end
    vm.sshable.cmd("sudo install -m 640 -g cert_readers /dev/null /etc/ssl/certs/client.crt.tmp && sudo tee /etc/ssl/certs/client.crt.tmp > /dev/null && sudo mv /etc/ssl/certs/client.crt.tmp /etc/ssl/certs/client.crt", stdin: postgres_resource.client_cert)
    vm.sshable.cmd("sudo install -m 640 -g cert_readers /dev/null /etc/ssl/certs/client.key.tmp && sudo tee /etc/ssl/certs/client.key.tmp > /dev/null && sudo mv /etc/ssl/certs/client.key.tmp /etc/ssl/certs/client.key", stdin: postgres_resource.client_cert_key, log: false)
  end

  def install_runner
    vm.sshable.cmd("sudo install -m 755 postgres/bin/walshadow-run /usr/local/bin/walshadow-run")
  end

  def write_unit_file
    vm.sshable.cmd("sudo install -m 600 /dev/null /etc/systemd/system/walshadow.service && sudo tee /etc/systemd/system/walshadow.service > /dev/null", stdin: unit_file, log: false)
  end

  # best-effort status poll; keeps the stale snapshot rather than crash-looping
  # when the daemon is starting or the VM is briefly unreachable. a failure is
  # recorded into the snapshot so the API can report why the numbers are stale;
  # a good poll replaces the whole snapshot, which clears it
  def refresh_status
    postgres_wal_shadow.update(status: postgres_wal_shadow.ctl_status, status_at: Time.now)
    Page.from_tag_parts("WalShadowStatusUnavailable", postgres_wal_shadow.id)&.incr_resolve
  rescue Sshable::SshError, ChConfig::ParseError, *Sshable::SSH_CONNECTION_ERRORS => e
    record_status_failure(e)
  end

  def record_status_failure(e)
    detail = daemon_detail
    unit = unit_properties(detail)
    error = daemon_error(detail) || ctl_error(e)
    previous = postgres_wal_shadow.status || {}
    repeat = previous["error"] == error
    count = [postgres_wal_shadow.status_error_count + 1, PostgresWalShadow::STATUS_FAILURE_THRESHOLD].min

    # status_at is left alone: it dates the counters, which are still the last
    # good ones, while error_at dates the failure
    postgres_wal_shadow.update(status: previous.merge(
      "error" => error,
      "error_detail" => repeat ? previous["error_detail"] : full_failure_text(e, detail),
      "error_at" => repeat ? previous["error_at"] : Time.now.iso8601,
      "error_count" => count,
      "daemon_state" => unit["SubState"],
      "daemon_result" => unit["Result"],
      "daemon_restarts" => unit["NRestarts"]&.to_i,
    ))
    Clog.emit("walshadow status refresh failed", {postgres_wal_shadow: postgres_wal_shadow.ubid, error:, error_count: count})

    if count >= PostgresWalShadow::STATUS_FAILURE_THRESHOLD
      Prog::PageNexus.assemble(
        "Walshadow status unavailable on #{postgres_wal_shadow.ubid} for #{count} polls: #{error.each_line.first.to_s.strip[0, PAGE_SUMMARY_ERROR_CHARS]}",
        ["WalShadowStatusUnavailable", postgres_wal_shadow.id],
        [postgres_wal_shadow.ubid, postgres_resource.ubid],
        resource_id: postgres_wal_shadow.id,
        extra_data: {error:, error_count: count}.merge(unit.transform_keys { "daemon_#{it.downcase}" }),
      )
    end
  end

  # the daemon's own account of the crash, which the failed ctl status call
  # cannot give; best-effort, since the VM itself may be unreachable
  def daemon_detail
    vm.sshable.cmd("sudo systemctl show -p SubState -p Result -p NRestarts walshadow && sudo journalctl -u walshadow -n 50 --no-pager -o cat")
  rescue Sshable::SshError, *Sshable::SSH_CONNECTION_ERRORS
    nil
  end

  def unit_properties(detail)
    detail.to_s.scan(/^(SubState|Result|NRestarts)=(.*)$/).to_h { [it[0], it[1].strip] }
  end

  # The daemon logs its fatal reason as an "Error: ..." line before systemd
  # reports the exit, so that line is the cause; everything systemd adds after
  # it, and the ctl socket failure itself, are only symptoms of it. Take the
  # last one: a restart loop repeats the same reason, and the newest is current.
  def daemon_error(detail)
    extract_error(detail, :rindex)
  end

  # SshError#message carries only the command, so the daemon's complaint on
  # stderr is the only account of the failure left when the journal is unreadable
  def ctl_error(e)
    stderr = e.stderr.to_s if e.is_a?(Sshable::SshError)
    extract_error(stderr, :index) || clamp((stderr.to_s.each_line.first || e.message).strip)
  end

  def extract_error(text, pick)
    lines = text.to_s.lines.map(&:chomp)
    index = lines.public_send(pick) { DAEMON_ERROR_LINE.match?(it) }
    return unless index

    # a rust error carries its context in an indented "Caused by:" block below,
    # separated from the message by a blank line
    cause = lines[(index + 1)..]
      .take_while { it.strip.empty? || it.start_with?(" ", "\t", "Caused by:") }
      .reject { it.strip.empty? }
    clamp([lines[index][DAEMON_ERROR_LINE, 1], *cause].join("\n").strip)
  end

  def full_failure_text(e, detail)
    stderr = e.stderr if e.is_a?(Sshable::SshError)
    clamp([e.message, stderr, detail].filter_map { it&.strip }.reject(&:empty?).join("\n"))
  end

  # byteslice can cut a multibyte character in half; scrub drops the remnant
  def clamp(text)
    text.byteslice(0, PostgresWalShadow::STATUS_ERROR_MAX_BYTES).scrub("")
  end

  def otel_config_params
    destination = postgres_wal_shadow.otel_otlp_destination
    {
      instance: postgres_wal_shadow.ubid,
      postgres_server_ubid: postgres_resource.representative_server.ubid,
      postgres_resource_ubid: postgres_resource.ubid,
      postgres_resource_uuid: postgres_resource.id,
      location_name: postgres_resource.location.name,
      logs_endpoint: destination.logs_endpoint,
      metrics_endpoint: destination.metrics_endpoint,
      auth: !Config.postgres_otel_otlp_export_jwt_oidc_provider_id.nil?,
    }
  end

  # PATH lets the shadow spawn find pg_ctl/initdb; RuntimeDirectory gives the daemon
  # /run/walshadow for its control socket; '+' ExecStartPre runs as root to recreate
  # state dirs after an instance-store wipe (empty shadow-data re-bootstraps only when
  # [bootstrap] mode is configured); StartLimitIntervalSec=0 drops systemd's 5-starts-
  # per-10s ceiling, past which it would stop retrying and leave the unit failed
  def unit_file
    # verify-ca (not verify-full) because switchover repoints the source by IP,
    # which no cert SAN matches; set PGSSLROOTCERT only for the internal CA, else
    # walshadow-stream falls back to its webpki bundle for publicly-signed sources
    pgsslrootcert = "\nEnvironment=PGSSLROOTCERT=/etc/ssl/certs/server-ca.crt" if postgres_resource.ca_certificates
    <<~UNIT
      [Unit]
      Description=walshadow catalog-replay daemon
      Wants=network-online.target
      After=network-online.target
      StartLimitIntervalSec=0

      [Service]
      User=postgres
      RuntimeDirectory=walshadow
      Environment=PATH=/usr/lib/postgresql/#{pg_version}/bin:/usr/bin:/bin
      Environment=WALSHADOW_SOURCE_HOST=#{postgres_resource.representative_server.vm.private_ipv4_string}
      Environment=WALSHADOW_SOURCE_SSLMODE=verify-ca
      Environment=PGSSLCERT=/etc/ssl/certs/client.crt
      Environment=PGSSLKEY=/etc/ssl/certs/client.key#{pgsslrootcert}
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
end
