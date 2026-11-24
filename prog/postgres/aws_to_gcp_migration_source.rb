# frozen_string_literal: true

require "aws-sdk-iam"

# Source half of an AWS -> GCP move, run in the AWS Clover. Lets one GCP VM
# read this resource's backups, then on cutover locks clients out, pushes out
# the last WAL, fences the server and leaves the final LSN in the bucket, where
# the target's promote reads it. The target half is
# Prog::Postgres::AwsToGcpMigrationTarget.
class Prog::Postgres::AwsToGcpMigrationSource < Prog::Base
  subject_is :postgres_resource
  semaphore :cutover, :rollback, :finish

  frame_accessor :final_lsn, :final_segment, :fenced
  frame_reader :gcp_service_account_id, :target_ubid

  WALG_ENV = "/etc/postgresql/wal-g.env"

  def self.role_name(target_ubid)
    "clover-migrate-#{target_ubid}"
  end

  # Where cutover leaves the final LSN for the target to find.
  def self.marker_key(target_ubid)
    "migration/#{target_ubid}/final_lsn"
  end

  # Where the target says it has started to promote, so rollback must not run.
  def self.promoting_key(target_ubid)
    "migration/#{target_ubid}/promoting"
  end

  def self.resource(ubid)
    PostgresResource[UBID.to_uuid(ubid)] || fail("no postgres resource #{ubid}")
  end

  # Nil before assemble and after the prog finishes.
  def self.strand(ubid, prog: "Postgres::AwsToGcpMigrationSource")
    Strand.where(prog:).first(Sequel.pg_jsonb_op(:stack).contains(Sequel.pg_jsonb([{"subject_id" => resource(ubid).id}])))
  end

  def self.running(ubid)
    strand(ubid) || fail("no migration running for #{ubid}")
  end

  def self.cutover(ubid)
    Semaphore.incr(running(ubid).id, "cutover")
  end

  def self.rollback(ubid)
    Semaphore.incr(running(ubid).id, "rollback")
  end

  def self.finish(ubid)
    Semaphore.incr(running(ubid).id, "finish")
  end

  def self.status(ubid)
    st = strand(ubid)
    [st.label, st.stack[0]["final_lsn"]] if st
  end

  # What the target half needs; paste the result into its assemble in GCP pry.
  # "info" and "warnings" are for the operator: sizing, and what stays manual.
  def self.facts(postgres_resource)
    r = postgres_resource
    fail "#{r.ubid} is a read replica; migrate its parent" if r.parent_id
    s = r.representative_server
    databases = s.run_query("SELECT datname FROM pg_database WHERE datallowconn AND NOT datistemplate").split("\n")
    extensions = databases.flat_map { s.run_query("SELECT extname FROM pg_extension", dbname: PostgresServer.conninfo(it)).split("\n") }.uniq.sort
    {
      "project_id" => r.project_id, "name" => r.name, "target_version" => r.target_version,
      "image_family" => s.image_family, "tags" => r.tags, "user_config" => r.user_config,
      "pgbouncer_user_config" => r.pgbouncer_user_config, "cert_auth_users" => r.cert_auth_users,
      "superuser_password" => r.superuser_password, "trusted_ca_certs" => r.trusted_ca_certs,
      "init_script" => r.init_script&.init_script,
      "maintenance_window_start_at" => r.maintenance_window_start_at, "maintenance_window_days_bitmask" => r.maintenance_window_days_bitmask,
      "firewall_rules" => r.pg_firewall_rules.map { {"cidr" => it.cidr.to_s, "port" => it.port_range.begin, "description" => it.description} },
      "metric_destinations" => r.metric_destinations.map { {"url" => it.url, "username" => it.username, "password" => it.password, "options" => it.options} },
      "log_destinations" => r.log_destinations.map { {"name" => it.name, "type" => it.type, "url" => it.url, "options" => it.options} },
      "source_version_num" => s.run_query("SHOW server_version_num").strip.to_i, "source_extensions" => extensions,
      "bucket" => s.timeline.ubid, "aws_region" => r.location.name,
      "aws_account_id" => r.location.location_credential_aws.aws_iam_account_id,
      "info" => {
        "vm_size" => r.target_vm_size, "vcpus" => s.vm.vcpus, "memory_gib" => s.vm.memory_gib,
        "storage_gib" => r.target_storage_size_gib, "used_storage_gib" => s.data_disk_usage.fdiv(1024 * 1024).round(1), "ha_type" => r.ha_type,
      },
      "warnings" => [
        ("HA is #{r.ha_type}: turn it back on after the first backup" unless r.ha_type == PostgresResource::HaType::NONE),
        ("read replicas #{r.read_replicas.map(&:ubid).join(", ")}: recreate them on GCP" unless r.read_replicas.empty?),
        ("private link service: set up the GCP equivalent by hand" if r.private_link_service),
        ("#{r.vpc_endpoints.count} VPC endpoint(s): set up the GCP equivalent by hand" unless r.vpc_endpoints.empty?),
        ("#{r.private_dns_zones.count} private DNS zone(s): set up the GCP equivalent by hand" unless r.private_dns_zones.empty?),
        ("WAL listener: check whether the target needs one" if r.wal_listener),
        ("WAL shadow: check whether the target needs one" if r.postgres_wal_shadow),
      ].compact,
    }
  end

  def self.assemble(postgres_resource, gcp_service_account_id:, target_ubid:)
    fail "#{postgres_resource.ubid} is a read replica; migrate its parent" if postgres_resource.parent_id
    fail "gcp_service_account_id must be the numeric Google service account id" unless gcp_service_account_id.to_s.match?(/\A\d+\z/)
    fail "target_ubid is not a postgres resource ubid" unless UBID.parse(target_ubid).to_uuid && target_ubid.start_with?("pg")
    # start can't change an existing role's trust, so a retry with a fixed id
    # has to go through finish, which deletes the role.
    fail "migration already running for #{postgres_resource.ubid}; finish it first" if strand(postgres_resource.ubid)
    Strand.create(prog: "Postgres::AwsToGcpMigrationSource", label: "start",
      stack: [{"subject_id" => postgres_resource.id, "gcp_service_account_id" => gcp_service_account_id.to_s, "target_ubid" => target_ubid}])
  end

  def primary
    postgres_resource.representative_server
  end

  def role_name
    self.class.role_name(target_ubid)
  end

  def marker_key
    self.class.marker_key(target_ubid)
  end

  def iam_client
    @iam_client ||= postgres_resource.location.location_credential_aws.iam_client
  end

  def policy_arn
    "arn:aws:iam::#{postgres_resource.location.location_credential_aws.aws_iam_account_id}:policy/#{role_name}"
  end

  label def start
    trust = {Version: "2012-10-17", Statement: [{
      Effect: "Allow", Principal: {Federated: "accounts.google.com"}, Action: "sts:AssumeRoleWithWebIdentity",
      Condition: {StringEquals: {"accounts.google.com:sub" => gcp_service_account_id, "accounts.google.com:oaud" => "sts.amazonaws.com"}},
    }]}.to_json
    bucket = primary.timeline.ubid
    read = {Version: "2012-10-17", Statement: [
      {Effect: "Allow", Action: ["s3:ListBucket", "s3:GetBucketLocation"], Resource: "arn:aws:s3:::#{bucket}"},
      {Effect: "Allow", Action: ["s3:GetObject"], Resource: ["arn:aws:s3:::#{bucket}/basebackups_005/*", "arn:aws:s3:::#{bucket}/wal_005/*", "arn:aws:s3:::#{bucket}/#{marker_key}"]},
      {Effect: "Allow", Action: ["s3:PutObject", "s3:DeleteObject"], Resource: "arn:aws:s3:::#{bucket}/#{self.class.promoting_key(target_ubid)}"},
    ]}.to_json

    # Managed policy + attach, like Prog::Vm::Aws::Nexus: Clover's IAM identity
    # may create roles and policies but not write inline role policies.
    ignoring(Aws::IAM::Errors::EntityAlreadyExists) { iam_client.create_role(role_name:, assume_role_policy_document: trust, max_session_duration: 43200, tags: Util.aws_tags(role_name)) }
    ignoring(Aws::IAM::Errors::EntityAlreadyExists) { iam_client.create_policy(policy_name: role_name, policy_document: read, tags: Util.aws_tags(role_name)) }
    hop_attach_access_policy
  end

  label def attach_access_policy
    iam_client.attach_role_policy(role_name:, policy_arn:)
    Clog.emit("Migration role ready; the target can now read backups", {migration: {source: postgres_resource.ubid, target: target_ubid, role: role_name}})
    hop_wait_cutover
  end

  label def wait_cutover
    # Only a cutover can be rolled back; an earlier rollback would undo the next one.
    decr_rollback
    when_finish_set? do
      decr_finish
      hop_delete_role
    end
    when_cutover_set? do
      decr_cutover
      hop_stop_writes
    end
    nap 60 * 60
  end

  # Rejects every client connection except replication and kills the open
  # sessions.
  label def stop_writes
    primary.vm.sshable.cmd("sudo postgres/bin/lockout :version", version: primary.version)
    # Clients are locked out from here, so a stuck cutover has to page.
    register_deadline("wait_finish", 10 * 60, message: "finish the cutover after stopping writes")
    hop_wait_writers_gone
  end

  label def wait_writers_gone
    hop_rollback_cutover if rollback_set?
    left = primary.run_query("SELECT count(*) FROM pg_stat_activity WHERE backend_xid IS NOT NULL AND pid <> pg_backend_pid()").strip.to_i
    nap 1 if left > 0
    hop_switch_wal
  end

  label def switch_wal
    self.final_lsn = primary.run_query("CHECKPOINT; SELECT pg_switch_wal()").lines.last.strip
    self.final_segment = primary.run_query(DB.select(Sequel.function(:pg_walfile_name, Sequel.cast(final_lsn, :pg_lsn)))).strip
    hop_wait_archived
  end

  # Vacuum and checkpoints can still write WAL after the switch, but no client
  # data, so the target only has to reach final_lsn.
  label def wait_archived
    hop_rollback_cutover if rollback_set?
    archived = primary.run_query("SELECT coalesce(last_archived_wal, '') FROM pg_stat_archiver").strip
    # A .history file can be the last one archived and sorts after any segment name.
    nap 1 unless archived.match?(/\A\h{24}\z/) && archived >= final_segment
    primary.incr_fence
    self.fenced = true
    hop_wait_fenced
  end

  # The server's own fence stops Postgres and keeps Clover from restarting it.
  label def wait_fenced
    hop_rollback_cutover if rollback_set?
    nap 5 unless primary.strand.label == "wait_in_fence"
    # Written with the VM's own wal-g credentials, the ones that archive WAL here.
    primary.vm.sshable.cmd("printf %s :lsn | sudo -u postgres wal-g st put -s -f --no-compress --no-encrypt :key --config :env", lsn: final_lsn, key: marker_key, env: WALG_ENV)
    Clog.emit("Source is stopped and its last WAL is archived; the target can be promoted", {migration: {source: postgres_resource.ubid, final_lsn:}})
    hop_wait_finish
  end

  # The source stays fenced until the operator either confirms the move or rolls back.
  label def wait_finish
    hop_rollback_cutover if rollback_set?
    when_finish_set? do
      decr_finish
      hop_delete_role
    end
    nap 60 * 60
  end

  # Also reachable while cutover is stuck. Rollback only helps before the target
  # promotes. It removes the marker, then refuses to let clients back in if the
  # marker is still there or the target has written promoting. The target writes
  # promoting before it reads the marker again, so one side always sees the other.
  label def rollback_cutover
    decr_rollback
    script = <<~SH
      set -euo pipefail
      sudo -u postgres wal-g st rm #{marker_key} --config #{WALG_ENV} >/dev/null 2>&1 || true
      left=$(sudo -u postgres wal-g st ls migration/#{target_ubid}/ --config #{WALG_ENV})
      if grep -qE ' (final_lsn|promoting) *$' <<<"$left"; then exit 2; fi
    SH
    begin
      primary.vm.sshable.cmd("sudo bash -s", stdin: script)
    rescue Sshable::SshError => ex
      raise unless ex.exit_code == 2
      Clog.emit("Rollback refused; the target has started to promote", {migration: {source: postgres_resource.ubid, target: target_ubid}})
      hop_wait_finish
    end
    # Unfence and configure both rewrite the normal pg_hba.conf.
    fenced ? primary.incr_unfence : primary.incr_configure
    self.final_lsn = nil
    self.fenced = nil
    unregister_deadline("wait_finish")
    hop_wait_cutover
  end

  label def delete_role
    ignoring(Aws::IAM::Errors::NoSuchEntity) { iam_client.detach_role_policy(role_name:, policy_arn:) }
    ignoring(Aws::IAM::Errors::NoSuchEntity) { iam_client.delete_policy(policy_arn:) }
    ignoring(Aws::IAM::Errors::NoSuchEntity) { iam_client.delete_role(role_name:) }
    pop "migration role deleted"
  end

  # For IAM calls that are safe to repeat: the role or policy is already there, or already gone.
  def ignoring(error)
    yield
  rescue error
    nil
  end
end
