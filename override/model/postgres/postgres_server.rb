# frozen_string_literal: true

class PostgresServer
  BACKUP_BUCKET_SIZE_METRIC = "pg_cp_backup_bucket_size_bytes"
  BACKUP_BILLABLE_METRIC = "pg_cp_billable_backup_storage_bytes"
  BACKUP_LSN_METRIC = "pg_cp_last_backup_lsn_bytes"

  module PrependClassMethods
    # One statement for any number of servers, and never raises: a failed write
    # must not replace the SSH error the monitor classifies.
    def bulk_record_cp_metrics(values_by_server_id)
      return unless Config.postgres_cp_metrics_export_enabled

      observed_at = Sequel.function(:now)
      rows = values_by_server_id.flat_map do |postgres_server_id, values|
        values.map { |metric_name, value| {postgres_server_id:, metric_name:, value:, observed_at:} }
      end
      return if rows.empty?

      # Callers run inside a transaction, which a failed write would abort.
      DB.transaction(savepoint: true) do
        DB[:postgres_int_metric_monitor]
          .insert_conflict(target: [:postgres_server_id, :metric_name], update: {value: Sequel[:excluded][:value], observed_at: Sequel[:excluded][:observed_at]})
          .multi_insert(rows)
      end
    rescue Sequel::Error => ex
      Clog.emit("postgres cp metric write failed", Util.exception_to_hash(ex, into:
        {servers: values_by_server_id.length, ubids: values_by_server_id.keys.first(3).map { UBID.to_ubid(it) }}))
    end
  end

  module PrependMethods
    # Provider modules require uniform methods before this override loads,
    # so dispatch by provider here.
    def instance_store_device_glob
      case vm.location.provider_dispatcher_group_name
      when "aws" then "/dev/disk/by-id/nvme-Amazon_EC2_NVMe_Instance_Storage*"
      when "gcp" then "/dev/disk/by-id/google-local-nvme-ssd-*"
      else fail "no instance-store devices on #{vm.location.provider_dispatcher_group_name}"
      end
    end

    # The non-boot volumes, in the order the guest sees them.
    def data_volumes
      vm.vm_storage_volumes.reject(&:boot).sort_by(&:disk_index)
    end

    def network_volume = data_volumes.find(&:network_volume_id)&.network_volume

    # Decided by the server's own volumes: during a storage switch, the
    # resource's target describes the replacement servers.
    def network_backed? = data_volumes.any?(&:network_volume_id)

    # Read from the server's own volume, which can differ from the
    # resource's target during a switch.
    def jolt_cache? = network_backed? && PostgresStorageConfiguration.cache_kind(network_volume.storage_configuration&.configuration) == PostgresStorageConfiguration::Kind::JOLT

    # Device paths in stripe order, which jolt stripes by.
    def network_device_paths
      by_id = vm.vm_storage_volumes_dataset.exclude(network_volume_id: nil).eager(:network_volume).all.to_h { [it.network_volume.storage_configuration_volume, it.device_path] }
      PostgresStorageConfiguration.network_volume_specs(network_volume.storage_configuration.configuration).map { by_id.fetch(it[PostgresStorageConfiguration::JsonField::ID]) }
    end

    # The jolt status fields Clover pages on, with each page's tag and
    # severity.
    JOLT_PAGES = {
      "journal_broken" => ["PGJoltJournalBroken", "warning"],
      "failed" => ["PGJoltDeviceFailed", "warning"],
    }.freeze

    def export_metrics(session:, tsdb_client:)
      count = super
      observe_jolt(session) if session[:export_count] % 12 == 1 && jolt_cache?
      count
    end

    # For each field in JOLT_PAGES, send a page if the field reads 1, or look
    # up and resolve an existing page if it reads 0. If the field is missing
    # from the status (e.g. when dmsetup fails), do nothing.
    def observe_jolt(session)
      status = session[:ssh_session].exec!("sudo dmsetup status jolt-dat 2>/dev/null || true")
      fields = status.split.filter_map { it.split("=", 2) if it.include?("=") }.to_h
      JOLT_PAGES.each do |field, (tag, severity)|
        case fields[field]
        when "1" then Prog::PageNexus.assemble("#{ubid} jolt #{field}", [tag, id], ubid, resource_id: id, severity:)
        when "0" then Page.from_tag_parts(tag, id)&.incr_resolve
        end
      end
    end

    # The jolt profile of the server's own volume.
    def jolt_profile = jolt_data_device_spec[PostgresStorageConfiguration::JsonField::PROFILE]

    # The chunk size the server's own volume was built for.
    def jolt_chunk_n = jolt_data_device_spec.fetch(PostgresStorageConfiguration::JsonField::CHUNK_N)

    def jolt_data_device_spec = PostgresStorageConfiguration.data_device_spec(network_volume.storage_configuration.configuration)

    def needs_recycling?
      super || storage_layout_mismatch?
    end

    # A configuration's ID changes only when its devices do.
    def storage_layout_mismatch?
      return resource.network_backed? unless (volume = network_volume)
      return true unless resource.network_backed?

      volume.storage_configuration_id != resource.storage_configuration_id
    end

    # The smallest WAL filesystem the guest's assembler reserves (WAL_MIN_BYTES).
    MIN_WAL_MOUNT_SIZE_GIB = 16

    # Keep the WAL filesystem size in the strand frame because the guest
    # may be unreachable when it is needed.
    def wal_mount_size_gib
      return unless network_backed?

      strand.stack.first["wal_mount_size_gib"] || measure_wal_mount_size_gib
    end

    def measure_wal_mount_size_gib
      Integer(vm.sshable.cmd("findmnt -bno SIZE /wal"), 10) / 1024**3
    rescue Sshable::SshError, ArgumentError, *Sshable::SSH_CONNECTION_ERRORS => ex
      # Request paths can reach this before /wal is mounted.
      Clog.emit("Failed to measure WAL partition size", Util.exception_to_hash(ex, into: {postgres_server_id: id}))
      nil
    end

    # max_wal_size triggers checkpoints but does not cap WAL. Network storage can
    # slow checkpoints enough to fill /wal, so keep the trigger well below that
    # filesystem's capacity rather than a share of the data volume.
    def max_wal_size_gib
      return super unless network_backed?

      ((wal_mount_size_gib || MIN_WAL_MOUNT_SIZE_GIB) / 8).clamp(1, super)
    end

    # Scaled by VM size and HA type.
    def checkpoint_timeout_minutes
      ha = resource.ha_type != PostgresResource::HaType::NONE
      case vm.vcpus
      when 0..1 then 5
      when 2..3 then 10
      when 4..7 then ha ? 20 : 15
      when 8..15 then ha ? 30 : 15
      else ha ? 40 : 20
      end
    end

    # WAL backlog must fit on the filesystem holding the segments.
    def archival_backlog_threshold
      return super unless (backlog_device_gib = wal_mount_size_gib)

      [(backlog_device_gib * 1024 / (16 * 100)) * 5, 1000].min
    end

    def billed_storage_size_gib
      network_backed? ? resource.target_storage_size_gib : super
    end

    # The pulse result never leaves the monitor process otherwise; persist the
    # latest reading so the respirate exporter can publish it as pg_cp_up, a
    # witness for the instance-down alarm independent of the database VM.
    # reading_rpt resets to 1 on a transition and 1 % 6 == 1, so transitions
    # write immediately and unchanged readings heartbeat every ~30s, keeping
    # at least one point in every one-minute alarm window.
    def check_pulse(session:, previous_pulse:)
      super.tap do |pulse|
        if pulse[:reading_rpt] % 6 == 1
          record_cp_pulse((pulse[:reading] == "up") ? 1 : 0)
        end
      end
    end

    # A VM that is unreachable over SSH never gets a pulse at all: the monitor
    # re-raises here before check_pulse can run. This is the only signal for a
    # fully dead VM, the exact case pg_cp_up exists to detect. The failure
    # recurs every cycle, so the row keeps refreshing while the VM is dead.
    def init_health_monitor_session
      super
    rescue *Sshable::SSH_CONNECTION_ERRORS
      record_cp_pulse(0)
      raise
    end

    def cp_metric_monitor_ds
      DB[:postgres_int_metric_monitor].where(postgres_server_id: id)
    end

    # After the row delete, which waits out a metering write holding the row's share lock.
    def after_destroy
      super
      cp_metric_monitor_ds.delete
    end

    # Lock first: meter_batch share-locks the servers it writes and skips locked ones.
    def switch_to_new_timeline(...)
      this.for_no_key_update.get(:id)
      super.tap do
        cp_metric_monitor_ds.where(metric_name: [BACKUP_BUCKET_SIZE_METRIC, BACKUP_BILLABLE_METRIC, BACKUP_LSN_METRIC]).delete
      end
    end

    def configure_hash
      result = super
      extra_configs = {
        "pg_stat_ch.extra_attributes" => "'#{pg_stat_ch_extra_attributes}'",
        "pg_stat_ch.queue_capacity" => pg_stat_ch_queue_capacity.to_s,
        "pg_stat_ch.string_area_size" => pg_stat_ch_string_area_size.to_s,
        "pg_stat_ch.use_otel" => "on",
        "pg_stat_ch.otel_arrow_passthrough" => "on",
      }
      extra_configs["pg_stat_ch.track_labels"] = "on" if Config.postgres_pg_stat_ch_track_labels
      base_libs = result[:configs]["shared_preload_libraries"].tr("'", "")
      extra_configs["shared_preload_libraries"] = "'#{base_libs},pg_stat_ch'"
      extra_configs["checkpoint_timeout"] = "#{checkpoint_timeout_minutes}min" if resource.project.get_ff_postgres_checkpoint_timeout_tuning
      configs = result[:configs].merge(extra_configs)
      # SYNC_WAL_LISTENER: the wal-listener listener joins the `ANY 1` synchronous quorum as a
      # second acker once it is caught up (base already lists the streaming standbys).
      # Standbys get the listener alone, live from promote. If it can't stream from the
      # promoted server, commits wait until update_primary drops it after the backfill.
      if (primary? || standby?) && timeline.blob_storage && resource.ha_type == PostgresResource::HaType::SYNC_WAL_LISTENER && (listener = resource.wal_listener)&.connected?
        members = primary? ? resource.servers.select { it.standby? && it.synchronization_status == "ready" }.map(&:ubid) : []
        # It's expected that the listener comes up before the standby and is the first
        # quorum member, as it keeps the data durability premise earlier than the
        # standby comes up.
        members << listener.application_name
        configs[:synchronous_standby_names] = "'ANY 1 (#{members.join(",")})'"
      end

      # The wal-listener's cert CN and role, for the pg_hba/pg_ident entries, and
      # its slot name. Standbys get them too, so the listener can connect to one
      # as soon as it is promoted.
      if (primary? || standby?) && (listener = resource.wal_listener)
        result = result.merge(
          wal_listener_identity: listener.certificate_common_name,
          wal_listener_user: PostgresWalListener::REPLICATION_USER,
          listener_slot: listener.slot_name,
        )
      end

      # pamjwt_config drives both the pg_hba pam line and the pam_pgjwt files
      # that rhizome writes; a pam line with no pam.d file would fall through to
      # /etc/pam.d/other, so the single gate keeps them together.
      if (pamjwt_config = resource.vercel_pamjwt_config)
        result = result.merge(pamjwt_config:)
      end
      result.merge(configs:)
    end

    def read_replica_type
      resource.read_replica_type
    end

    def otel_token_audience
      resource.otel_otlp_destination&.auth_audience
    end

    def otel_token_metadata
      {
        postgres_server_id: ubid,
        postgres_resource_id: resource.ubid,
        postgres_resource_uuid: resource.id,
        postgres_server_role: (id == resource.representative_server.id) ? "primary" : "standby",
      }
    end

    def pg_stat_ch_extra_attributes
      [
        "instance_ubid:#{resource.ubid}",
        "server_ubid:#{ubid}",
        "server_role:#{primary? ? "primary" : "standby"}",
        "read_replica_type:#{read_replica_type}",
        "region:#{resource.location.name}",
        "host_id:#{vm.aws_instance&.instance_id || vm.vm_host_id}",
      ].join(";")
    end

    # Shmem ring buffer for pending events. Power of 2. Sized by vCPUs since
    # event rate scales with query throughput.
    def pg_stat_ch_queue_capacity
      case vm.vcpus
      when 0..2 then 262_144
      when 3..4 then 524_288
      when 5..8 then 1_048_576
      else 2_097_152
      end
    end

    # DSA pool for in-flight event strings. Sized to ~queue_capacity × 200 B
    # so dsa_oom_count tracks queue saturation, not string-pool exhaustion.
    # Value is in MiB.
    def pg_stat_ch_string_area_size
      case vm.vcpus
      when 0..2 then 64
      when 3..4 then 128
      when 5..8 then 256
      else 512
      end
    end

    def record_cp_metrics(values)
      self.class.bulk_record_cp_metrics({id => values})
    end

    # The disk size the backup allowance is measured against. Decimal GB on AWS,
    # whose instance-store sizes are option-tree spec figures, binary GiB
    # elsewhere. Network-backed resources are not metered, so only instance
    # store reaches this.
    def billed_storage_bytes
      billed_storage_size_gib * (resource.location.aws? ? 1_000_000_000 : 1024**3)
    end

    private

    # The role is in another account than the bucket, so it needs a grant on both sides.
    def aws_attach_s3_policy_if_needed
      return super if vm.location_id == timeline.location_id
      return unless Config.aws_postgres_iam_access && vm.aws_instance.iam_role

      iam_client = vm.location.location_credential_aws.iam_client
      policy_name = aws_cross_region_s3_policy_name(timeline)
      begin
        iam_client.create_policy(policy_name:, policy_document: timeline.download_blob_storage_policy.to_json, tags: Util.aws_tags(policy_name))
      rescue ::Aws::IAM::Errors::EntityAlreadyExists
      end
      iam_client.attach_role_policy(role_name: vm.aws_instance.iam_role, policy_arn: aws_cross_region_s3_policy_arn(timeline))
      timeline.refresh_aws_bucket_policy
    end

    # A same-region policy dies with the VM's role. VM cleanup only detaches,
    # so the cross-region one is deleted here.
    def aws_detach_s3_policy(detached_timeline)
      return if vm.location_id == detached_timeline.location_id || !vm.aws_instance&.iam_role

      iam_client = vm.location.location_credential_aws.iam_client
      policy_arn = aws_cross_region_s3_policy_arn(detached_timeline)
      begin
        iam_client.detach_role_policy(role_name: vm.aws_instance.iam_role, policy_arn:)
      rescue ::Aws::IAM::Errors::NoSuchEntity
      end
      begin
        iam_client.delete_policy(policy_arn:)
      rescue ::Aws::IAM::Errors::NoSuchEntity
      end
      detached_timeline.refresh_aws_bucket_policy(except: self)
    end

    def aws_cross_region_s3_policy_name(tl)
      "#{vm.name}-#{tl.ubid}-xregion-read"
    end

    def aws_cross_region_s3_policy_arn(tl)
      "arn:aws:iam::#{vm.location.location_credential_aws.aws_iam_account_id}:policy/#{aws_cross_region_s3_policy_name(tl)}"
    end

    # A replica in another region only reads its parent's backups.
    GCP_CROSS_REGION_BUCKET_ROLE = "roles/storage.objectViewer"

    def gcp_attach_s3_policy_if_needed
      return super if vm.location_id == timeline.location_id || !Config.gcp_postgres_iam_access || !(vm_sa_email = vm.vm_gcp_resource.service_account_email)

      member = "serviceAccount:#{vm_sa_email}"
      # The bucket belongs to the parent's location, not the replica's.
      bucket = timeline.location.location_credential_gcp.storage_client.bucket(timeline.ubid)
      policy = bucket.policy requested_policy_version: 3
      # A condition-scoped binding grants less than the whole bucket.
      if (role_binding = policy.bindings.find { it.role == GCP_CROSS_REGION_BUCKET_ROLE && it.condition.nil? })
        return if role_binding.members.include?(member)
        role_binding.members << member
      else
        policy.bindings.insert(role: GCP_CROSS_REGION_BUCKET_ROLE, members: [member])
      end
      bucket.policy = policy
    end

    # Upstream detach only removes objectAdmin grants.
    def gcp_detach_s3_policy(detached_timeline)
      return super if vm.location_id == detached_timeline.location_id
      return unless (vm_sa_email = vm.vm_gcp_resource&.service_account_email)
      return unless (bucket = detached_timeline.location.location_credential_gcp.storage_client.bucket(detached_timeline.ubid))

      member = "serviceAccount:#{vm_sa_email}"
      policy = bucket.policy requested_policy_version: 3
      granted = policy.bindings.select { it.role == GCP_CROSS_REGION_BUCKET_ROLE && it.members.include?(member) }
      return if granted.empty?

      granted.each { it.members.delete(member) }
      # A binding cannot be left with no members.
      policy.bindings.remove(*granted.select { it.members.empty? })
      bucket.policy = policy
    end

    def record_cp_pulse(value)
      record_cp_metrics({"pg_cp_up" => value})
    end
  end
end
