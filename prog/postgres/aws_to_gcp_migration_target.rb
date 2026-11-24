# frozen_string_literal: true

require "shellwords"

# Target half of an AWS -> GCP move, run in the GCP Clover. Creates the GCP
# resource, restores the AWS backup into it and keeps it replaying the AWS WAL
# as a standby for as long as needed. .promote is the gate: it promotes at the
# final LSN the source's cutover left in the bucket. The source half is
# Prog::Postgres::AwsToGcpMigrationSource.
#
# While Postgres is swapped out the server and timeline strand leases are held,
# so Clover does not restart, recycle or back up the server. The prog renews them every few
# minutes; if the prog stops, Clover takes the server back within LEASE_HOLD.
class Prog::Postgres::AwsToGcpMigrationTarget < Prog::Base
  subject_is :postgres_resource
  semaphore :promote, :enable_writes

  frame_accessor :gcp_service_account_id, :restore_try_count, :promote_lsn, :promoted_at
  frame_reader :bucket, :aws_region, :role_arn, :source_version_num, :source_extensions

  LEASE_HOLD = 60 * 60
  PG_PORTS = [5432, 6432].freeze
  TOKEN_FILE = "/etc/postgresql/aws-wif-token"
  WALG_ENV = "/etc/postgresql/wal-g-mig.env"
  WALG = "/usr/local/bin/walg-mig"
  READONLY_CONF = "/etc/postgresql/%s/main/conf.d/999-mig-readonly.conf"
  METADATA = "http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/identity?audience=sts.amazonaws.com&format=full"

  # facts: Prog::Postgres::AwsToGcpMigrationSource.facts from AWS pry.
  def self.assemble(facts, location_id:, target_vm_size:, target_storage_size_gib:)
    f = facts.transform_keys(&:to_s)
    # These end up in shell scripts on the VM, so check them before creating anything.
    fail "bucket is not a timeline ubid" unless f.fetch("bucket").match?(/\Apt[0-9a-z]{24}\z/)
    fail "aws_region looks wrong" unless f.fetch("aws_region").match?(/\A[a-z]{2}(-[a-z]+)+-\d\z/)
    fail "aws_account_id looks wrong" unless f.fetch("aws_account_id").match?(/\A\d{12}\z/)
    fail "superuser_password is missing" if f.fetch("superuser_password").to_s.empty?
    rules = f.fetch("firewall_rules").map do |rule|
      fail "firewall rule port must be 5432 or 6432" unless PG_PORTS.include?(rule.fetch("port"))
      {cidr: Validation.validate_cidr(rule.fetch("cidr")).to_s, port_range: Sequel.pg_range(rule["port"]..rule["port"]), description: rule["description"]}
    end
    f.fetch("metric_destinations").each do |md|
      Validation.validate_url(md.fetch("url"))
      Validation.validate_metric_destination_auth(md["username"], md["password"], md["options"])
    end
    f.fetch("log_destinations").each { Validation.validate_log_destination_options(it.fetch("type"), it.fetch("options")) }

    # All or nothing: a bad value further down leaves no half-made target behind.
    DB.transaction do
      st = Prog::Postgres::PostgresResourceNexus.assemble(
        project_id: f.fetch("project_id"), location_id:, name: f.fetch("name"), target_vm_size:, target_storage_size_gib:,
        target_version: f.fetch("target_version"), ha_type: PostgresResource::HaType::NONE, target_image_family: f.fetch("image_family"),
        tags: f.fetch("tags"), user_config: f.fetch("user_config"), pgbouncer_user_config: f.fetch("pgbouncer_user_config"),
        init_script: f.fetch("init_script"), with_firewall_rules: false,
      )
      target = PostgresResource[st.id]
      # The restored data keeps the source's superuser password; store the same one
      # (encrypted on the resource, never in the strand stack) so the console shows it.
      target.update(cert_auth_users: Sequel.pg_jsonb(f.fetch("cert_auth_users")), superuser_password: f["superuser_password"],
        trusted_ca_certs: f.fetch("trusted_ca_certs"), maintenance_window_start_at: f.fetch("maintenance_window_start_at"),
        maintenance_window_days_bitmask: f.fetch("maintenance_window_days_bitmask"))
      firewall = target.customer_firewall
      rules.each { firewall.insert_firewall_rule(it[:cidr], it[:port_range], description: it[:description]) }
      f["metric_destinations"].each { PostgresMetricDestination.create(postgres_resource_id: target.id, **it.transform_keys(&:to_sym)) }
      f["log_destinations"].each { PostgresLogDestination.create(postgres_resource_id: target.id, **it.transform_keys(&:to_sym)) }
      target.server_incr("configure")
      target.server_incr("configure_metrics") unless f["metric_destinations"].empty?
      target.server_incr("configure_logs") unless f["log_destinations"].empty?

      role_arn = "arn:aws:iam::#{f["aws_account_id"]}:role/#{Prog::Postgres::AwsToGcpMigrationSource.role_name(target.ubid)}"
      Strand.create(prog: "Postgres::AwsToGcpMigrationTarget", label: "wait_target",
        stack: [{"subject_id" => target.id, "bucket" => f["bucket"], "aws_region" => f["aws_region"], "role_arn" => role_arn,
                 "source_version_num" => f.fetch("source_version_num"), "source_extensions" => f.fetch("source_extensions")}])
    end
  end

  def self.strand(ubid)
    Prog::Postgres::AwsToGcpMigrationSource.strand(ubid, prog: "Postgres::AwsToGcpMigrationTarget")
  end

  def self.running(ubid)
    strand(ubid) || fail("no migration target running for #{ubid}")
  end

  def self.status(ubid)
    st = strand(ubid)
    [st.label, st.stack[0]["gcp_service_account_id"]] if st
  end

  # Called from GCP pry once the logical slots exist. Until then the promoted target is read-only.
  def self.enable_writes(ubid)
    Semaphore.incr(running(ubid).id, "enable_writes")
  end

  # Called from GCP pry when ready to switch. Without an LSN it uses the one the
  # source's cutover left in the bucket, waiting for it if cutover has not run.
  def self.promote(ubid, final_lsn = nil)
    fail "final_lsn must look like 1A/2B3C4D5E" unless final_lsn.nil? || final_lsn.match?(%r{\A[0-9A-F]+/[0-9A-F]+\z})
    st = running(ubid)
    if final_lsn
      st.stack[0]["promote_lsn"] = final_lsn
      st.modified!(:stack)
      st.save_changes
    end
    Semaphore.incr(st.id, "promote")
  end

  def before_run
    pop "target is gone" if postgres_resource.nil?
    if postgres_resource.destroy_set?
      # The servers can only act on their destroy once the leases are back.
      # There is no server left when the destroy came before the restore.
      release_lease if server
      pop "target is gone"
    end
    super
  end

  def server
    postgres_resource.representative_server
  end

  def sshable
    server.vm.sshable
  end

  def version
    server.version
  end

  def readonly_conf
    format(READONLY_CONF, version)
  end

  # The timeline strand too: its daily backup is not stopped by the server lease.
  # Only free leases or ours are taken: overwriting the short lease of a running
  # strand makes its release fail with "lease violated".
  def hold_lease
    now = Sequel::CURRENT_TIMESTAMP
    held = DB[:strand].where(id: [server.id, server.timeline_id])
      .where(Sequel.|(Sequel[:lease] < now, Sequel[:lease] > now + Sequel.cast("600 seconds", :interval)))
      .update(lease: now + Sequel.cast("#{LEASE_HOLD} seconds", :interval))
    nap 5 unless held == 2
  end

  def release_lease
    DB[:strand].where(id: [server.id, server.timeline_id]).where(Sequel[:lease] > Sequel::CURRENT_TIMESTAMP + Sequel.cast("600 seconds", :interval))
      .update(lease: Sequel::CURRENT_TIMESTAMP - Sequel.cast("1000 years", :interval))
  end

  # Running, configured, and Clover's first backup of the empty server is done,
  # so no backup is in flight when Postgres is swapped out.
  label def wait_target
    nap 30 unless postgres_resource.display_state == "running" && server.strand.label == "wait" && !server.configure_set?
    timeline = server.timeline
    nap 30 unless timeline.strand.label == "wait" && timeline.latest_backup_started_at
    if (problem = compatibility_problem)
      Prog::PageNexus.assemble("#{postgres_resource.ubid} migration blocked: #{problem}",
        ["PGMigrationBlocked", postgres_resource.id], postgres_resource.ubid, resource_id: postgres_resource.id)
      Clog.emit("Migration target blocked", {migration: {target: postgres_resource.ubid, problem:}})
      nap 60 * 60
    end
    Page.from_tag_parts("PGMigrationBlocked", postgres_resource.id)&.incr_resolve

    token = sshable.cmd("curl -sf -H 'Metadata-Flavor: Google' :url", url: METADATA)
    payload = token.split(".")[1]
    self.gcp_service_account_id = JSON.parse(Base64.urlsafe_decode64(payload + "=" * (-payload.length % 4)))["sub"]
    Clog.emit("Migration target is up; create the source role with this gcp_service_account_id", {migration: {target: postgres_resource.ubid, gcp_service_account_id:}})
    hop_setup_walg
  end

  # A standby can't safely replay WAL from a newer minor release, and every
  # extension the source uses has to exist on the target image.
  def compatibility_problem
    target_version_num = server.run_query("SHOW server_version_num").strip.to_i
    return "target PG #{target_version_num} is older than source #{source_version_num}" if target_version_num < source_version_num
    missing = source_extensions - server.run_query("SELECT name FROM pg_available_extensions").split("\n")
    "extensions missing on the target image: #{missing.join(", ")}" unless missing.empty?
  end

  # A wal-g wrapper that reads the AWS bucket with the VM's Google identity.
  label def setup_walg
    env = "WALG_S3_PREFIX=s3://#{bucket}\nAWS_REGION=#{aws_region}\nAWS_ENDPOINT=https://s3.#{aws_region}.amazonaws.com\n" \
      "AWS_S3_FORCE_PATH_STYLE=true\nWALG_DOWNLOAD_CONCURRENCY=#{server.vm.vcpus}\nPGHOST=/var/run/postgresql\n"
    script = <<~SH
      set -euo pipefail
      printf %s #{Shellwords.escape(env)} > #{WALG_ENV}
      chown postgres:postgres #{WALG_ENV}; chmod 600 #{WALG_ENV}
      cat > #{WALG} <<'W'
      #!/bin/bash
      set -euo pipefail
      umask 077
      refresh() {
        curl -sf -H 'Metadata-Flavor: Google' '#{METADATA}' > #{TOKEN_FILE}.tmp
        mv #{TOKEN_FILE}.tmp #{TOKEN_FILE}
      }
      # The identity token lasts an hour; the loop keeps it fresh through a long backup-fetch.
      if [ -z "$(find #{TOKEN_FILE} -mmin -30 2>/dev/null)" ]; then refresh; fi
      if [ "${1:-}" = backup-fetch ]; then
        (while sleep 1200; do refresh || true; done) &
        loop=$!
        trap 'pkill -P $loop 2>/dev/null; kill $loop 2>/dev/null || true' EXIT
      fi
      env AWS_ROLE_ARN=#{Shellwords.escape(role_arn)} AWS_ROLE_SESSION_NAME=gcp-restore AWS_WEB_IDENTITY_TOKEN_FILE=#{TOKEN_FILE} /usr/bin/wal-g "$@" --config #{WALG_ENV}
      W
      chmod 755 #{WALG}
    SH
    sshable.cmd("sudo bash -s", stdin: script)
    hop_wait_source_role
  end

  # The source half creates the role once it has our gcp_service_account_id.
  label def wait_source_role
    sshable.cmd("sudo -u postgres :walg backup-list", walg: WALG)
    hop_start_restore
  rescue Sshable::SshError => ex
    Clog.emit("Migration target waiting for the source role", {migration: {target: postgres_resource.ubid, error: ex.stderr.to_s[-300..] || ex.stderr.to_s}})
    nap 60
  end

  label def start_restore
    hold_lease
    data = "/dat/#{version}/data"
    # The empty cluster's WAL on /wal shares segment names with the source's,
    # so it goes before the restore. Clover's own restore places pg_wal after.
    script = <<~SH
      set -euo pipefail
      pg_ctlcluster #{version} main stop -m fast || true
      if [ -e #{data}.clover-empty ]; then rm -rf #{data}; else mv #{data} #{data}.clover-empty; fi
      rm -rf /wal/#{version}/pg_wal
      install -d -o postgres -g postgres -m 700 #{data}
      sudo -u postgres #{WALG} backup-fetch #{data} LATEST
      ruby -r ./postgres/lib/postgres_setup -e 'PostgresSetup.new(ARGV[0]).after_backup_fetch' #{version}
      echo "restore_command = '#{WALG} wal-fetch %f %p'" > /etc/postgresql/#{version}/main/conf.d/999-mig-recovery.conf
      sudo -u postgres touch #{data}/standby.signal
      pg_ctlcluster #{version} main start
    SH
    sshable.d_run("mig_restore", "sudo", "bash", "-s", stdin: script)
    hop_wait_restore
  end

  label def wait_restore
    hold_lease
    case sshable.d_check("mig_restore")
    when "Succeeded"
      sshable.d_clean("mig_restore")
      Page.from_tag_parts("PGMigrationRestoreFailed", postgres_resource.id)&.incr_resolve
      Clog.emit("Migration target restored and replaying as a standby", {migration: {target: postgres_resource.ubid}})
      hop_wait_promote
    when "Failed", "NotStarted"
      self.restore_try_count = (restore_try_count || 0) + 1
      if restore_try_count >= 3
        Prog::PageNexus.assemble("#{postgres_resource.ubid} migration restore failed #{restore_try_count} times",
          ["PGMigrationRestoreFailed", postgres_resource.id], postgres_resource.ubid, resource_id: postgres_resource.id)
      end
      sshable.d_clean("mig_restore")
      hop_start_restore
    end
    nap 60
  end

  # Stays a standby until promote is asked for and the final LSN is known.
  label def wait_promote
    hold_lease
    nap 5 * 60 unless promote_set?
    lsn = promote_lsn || cutover_lsn
    nap 30 unless lsn
    # Stops a source rollback. The marker is read again after this write, so a
    # rollback racing it is seen by one side; see the source's rollback_cutover.
    sshable.cmd("printf %s :lsn | sudo -u postgres :walg st put -s -f --no-compress --no-encrypt :key", lsn:, walg: WALG, key: promoting_key)
    unless promote_lsn || cutover_lsn
      sshable.cmd("sudo -u postgres :walg st rm :key", walg: WALG, key: promoting_key)
      nap 30
    end
    self.promote_lsn = lsn
    # The source is down from here, so a stuck promote has to page.
    register_deadline("wait_enable_writes", 10 * 60, message: "promote and enable writes")
    # Promote locked out and read-only, so nothing writes before the logical
    # slots exist. Slots are made over the local socket, which lockout allows.
    sshable.cmd("sudo postgres/bin/lockout :version", version:)
    sshable.cmd("echo 'default_transaction_read_only = on' | sudo tee :conf >/dev/null && sudo -u postgres pg_ctlcluster :version main reload", conf: readonly_conf, version:)
    decr_promote
    hop_catch_up
  end

  def promoting_key
    Prog::Postgres::AwsToGcpMigrationSource.promoting_key(postgres_resource.ubid)
  end

  # The final LSN the source's cutover left in the bucket, if it has run.
  def cutover_lsn
    lsn = sshable.cmd("sudo -u postgres :walg st cat :key", walg: WALG, key: Prog::Postgres::AwsToGcpMigrationSource.marker_key(postgres_resource.ubid)).strip
    lsn if lsn.match?(%r{\A[0-9A-F]+/[0-9A-F]+\z})
  rescue Sshable::SshError
    nil
  end

  label def catch_up
    hold_lease
    caught_up = server.run_query(DB.select(Sequel.function(:pg_wal_lsn_diff, Sequel.function(:pg_last_wal_replay_lsn), Sequel.cast(promote_lsn, :pg_lsn)) >= 0)).strip
    # Empty means replay has not reached a consistent point yet.
    nap 1 unless caught_up == "t"
    server.run_query("SELECT pg_promote(false)")
    self.promoted_at = Time.now.to_s
    hop_wait_promoted
  end

  label def wait_promoted
    hold_lease
    nap 1 if server.run_query("SELECT pg_is_in_recovery()").strip == "t"
    sshable.cmd("sudo rm -f :conf && sudo -u postgres pg_ctlcluster :version main reload", conf: "/etc/postgresql/#{version}/main/conf.d/999-mig-recovery.conf", version:)
    release_lease
    server.timeline.incr_take_backup_for_converge
    Clog.emit("Migration target promoted and handed back to Clover", {migration: {target: postgres_resource.ubid, promote_lsn:}})
    hop_wait_enable_writes
  end

  # The password update is an ALTER ROLE, so it waits until writes are on.
  label def wait_enable_writes
    nap 5 * 60 unless enable_writes_set?
    sshable.cmd("sudo rm -f :conf && sudo -u postgres pg_ctlcluster :version main reload", conf: readonly_conf, version:)
    decr_enable_writes
    # Configure writes the normal pg_hba.conf back over the lockout one.
    server.incr_configure
    server.incr_update_superuser_password
    Clog.emit("Migration target accepts writes", {migration: {target: postgres_resource.ubid}})
    hop_wait_first_backup
  end

  label def wait_first_backup
    timeline = server.timeline
    nap 60 unless timeline.strand.label == "wait" && timeline.latest_backup_started_at && timeline.latest_backup_started_at > Time.parse(promoted_at)
    data = "/dat/#{version}/data"
    sshable.cmd("sudo rm -rf :shelljoin_files", shelljoin_files: [TOKEN_FILE, WALG_ENV, WALG, "#{data}.clover-empty"])
    pop "migrated #{postgres_resource.ubid}"
  end
end
