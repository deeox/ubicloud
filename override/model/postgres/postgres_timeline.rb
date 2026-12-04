# frozen_string_literal: true

class PostgresTimeline
  BUCKET_SIZE_PERIOD_SECONDS = 60 * 60 * 24

  # Buckets publish on a ~48h lag, and an empty reply reads as an empty bucket.
  BUCKET_SIZE_LOOKBACK_SECONDS = BUCKET_SIZE_PERIOD_SECONDS * 7

  # CloudWatch takes at most 500 metric queries per GetMetricData call.
  BUCKET_SIZE_QUERIES_PER_CALL = 500

  module Aws
    def self.bucket_size_bytes(location, timelines, deadline:)
      client = location.location_credential_aws.cloudwatch_client
      now = Time.now
      sizes = {}
      pending = timelines

      until pending.empty?
        batch = pending.take(BUCKET_SIZE_QUERIES_PER_CALL)
        queries = batch.each_with_index.map do |timeline, i|
          {
            id: "m#{i}",
            metric_stat: {
              metric: {
                namespace: "AWS/S3",
                metric_name: "BucketSizeBytes",
                dimensions: [
                  {name: "BucketName", value: timeline.bucket_name},
                  {name: "StorageType", value: "StandardStorage"},
                ],
              },
              period: BUCKET_SIZE_PERIOD_SECONDS,
              stat: "Maximum",
            },
          }
        end

        next_token = nil
        loop do
          response = client.get_metric_data(
            metric_data_queries: queries,
            start_time: now - BUCKET_SIZE_LOOKBACK_SECONDS,
            end_time: now,
            scan_by: "TimestampDescending",
            next_token:,
          )

          response.metric_data_results.each do |result|
            value = result.values.first
            next unless value
            # Newest first, so keep the first value seen for a bucket.
            sizes[batch[result.id.delete_prefix("m").to_i].bucket_name] ||= value.round
          end

          next_token = response.next_token
          break if next_token.to_s.empty? || Time.now > deadline
        end

        return [sizes, true] unless next_token.to_s.empty?

        pending = pending.drop(BUCKET_SIZE_QUERIES_PER_CALL)
        return [sizes, true] if !pending.empty? && Time.now > deadline
      end

      [sizes, false]
    end
  end

  module Gcp
    def self.bucket_size_bytes(location, timelines, deadline:)
      credential = location.location_credential_gcp
      now = Time.now
      sizes = {}
      newest = {}
      page_token = nil

      loop do
        response = credential.monitoring_client.list_project_time_series(
          "projects/#{credential.project_id}",
          filter: "metric.type=\"storage.googleapis.com/storage/total_bytes\" AND " \
                  "resource.labels.bucket_name=starts_with(\"#{UBID::TYPE_POSTGRES_TIMELINE}\")",
          interval_start_time: (now - BUCKET_SIZE_LOOKBACK_SECONDS).utc.iso8601,
          interval_end_time: now.utc.iso8601,
          aggregation_alignment_period: "#{BUCKET_SIZE_PERIOD_SECONDS}s",
          aggregation_per_series_aligner: "ALIGN_MAX",
          aggregation_cross_series_reducer: "REDUCE_SUM",
          aggregation_group_by_fields: ["resource.labels.bucket_name"],
          view: "FULL",
          page_token:,
        )

        response.time_series&.each do |series|
          # end_time is a String, and RFC3339 does not sort across mixed precision.
          point = series.points&.max_by { Time.iso8601(it.interval.end_time) }
          next unless point

          # pageSize caps points, not series, so one series can span pages.
          at = Time.iso8601(point.interval.end_time)
          name = series.resource.labels["bucket_name"]
          next if newest[name] && newest[name] >= at

          newest[name] = at
          sizes[name] = point.value.double_value.round
        end

        # A truncated walk restarts here next wake and misses the same tail, so
        # those buckets never bill. One page holds ~14k series at this
        # alignment and truncating needs ~15 of them; the largest cell has 472.
        page_token = response.next_page_token
        break if page_token.to_s.empty? || Time.now > deadline
      end

      [sizes, !page_token.to_s.empty?]
    end
  end

  module Metal
    def self.bucket_size_bytes(*, **)
      fail "backup bucket size is not measurable on metal"
    end
  end

  module PrependMethods
    def aws_create_bucket
      super
      blob_storage_client.put_bucket_abac(bucket: ubid, abac_status: {status: "Enabled"}) if Config.aws_postgres_blob_storage_abac
      grant_listener_s3_bucket_access
    end

    # Give the listener's cluster principal access to this timeline's bucket.
    # Dispatched per provider.
    def grant_listener_s3_bucket_access
      # postgres_timeline.location_id is nullable, unlike postgres_resource's,
      # and provider_dispatcher_group_name reads through location.
      return unless location

      send(:"#{provider_dispatcher_group_name}_grant_listener_s3_bucket_access")
    end

    # Undo grant_listener_s3_bucket_access, once the resource no longer has a listener.
    def revoke_listener_s3_bucket_access
      return unless location

      send(:"#{provider_dispatcher_group_name}_revoke_listener_s3_bucket_access")
    end

    def aws_listener_principal
      location.wal_listener_cluster&.aws&.s3_principal_arn
    end

    def aws_grant_listener_s3_bucket_access
      principal = aws_listener_principal
      return if principal.to_s.empty?

      put_aws_bucket_policy(*aws_listener_statements(principal))
    end

    # Keys follow the listener's layout (wal-listener uploader.rs). A wal_005/
    # PUT without If-None-Match is denied, so existing segments can't be overwritten.
    def aws_listener_statements(principal)
      [
        {Sid: "WalListenerCreateArchiveSegments", Effect: "Allow", Principal: {AWS: principal}, Action: "s3:PutObject", Resource: "arn:aws:s3:::#{ubid}/wal_005/*", Condition: {Null: {"s3:if-none-match": "false"}}},
        {Sid: "WalListenerWriteDRTail", Effect: "Allow", Principal: {AWS: principal}, Action: "s3:PutObject", Resource: "arn:aws:s3:::#{ubid}/dr-tail/*"},
        {Sid: "WalListenerManageStamp", Effect: "Allow", Principal: {AWS: principal}, Action: ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"], Resource: "arn:aws:s3:::#{ubid}/listener-state.json"},
      ]
    end

    # except: a leaving server whose row still exists.
    def refresh_aws_bucket_policy(except: nil)
      return unless location

      principal = aws_listener_principal
      listener = leader&.resource&.wal_listener
      # Listener destroy clears its semaphore before revoking, so check the label too.
      keep_listener = !principal.to_s.empty? && listener && !listener.destroy_set? &&
        !%w[destroy wait_pod_deleted drop_slot].include?(listener.strand.label)
      put_aws_bucket_policy(*(aws_listener_statements(principal) if keep_listener), except:)
    rescue ::Aws::S3::Errors::NoSuchBucket
    end

    def aws_revoke_listener_s3_bucket_access
      return if aws_listener_principal.to_s.empty?

      put_aws_bucket_policy
    end

    # A bucket has a single policy, so the listener's statements replace the
    # one aws_create_bucket puts, and must carry its DenyInsecureTransport
    # statement and replica grants along.
    def put_aws_bucket_policy(*statements, except: nil)
      deny_insecure_transport = {
        Sid: "DenyInsecureTransport",
        Effect: "Deny",
        Principal: "*",
        Action: "s3:*",
        Resource: ["arn:aws:s3:::#{ubid}", "arn:aws:s3:::#{ubid}/*"],
        Condition: {Bool: {"aws:SecureTransport": "false"}},
      }
      policy = {Version: "2012-10-17", Statement: [deny_insecure_transport, *statements, *aws_cross_region_replica_statements(except)]}
      blob_storage_client.put_bucket_policy(bucket: ubid, policy: policy.to_json)
    end

    # Cross-account reads need a bucket grant. Granting the account but matching
    # the role keeps other roles out and works before the role exists.
    def aws_cross_region_replica_statements(except)
      replicas = PostgresServer.where(timeline_id: id).exclude(id: except&.id)
        .eager(vm: [:aws_instance, {location: :location_credential_aws}]).all
        .select { it.vm.location_id != location_id && it.vm.aws_instance&.iam_role }
      return [] if replicas.empty?

      accounts = replicas.map { it.vm.location.location_credential_aws.aws_iam_account_id }
      roles = replicas.zip(accounts).map { |server, account| "arn:aws:iam::#{account}:role/#{server.vm.aws_instance.iam_role}" }
      download_blob_storage_policy[:Statement].map.with_index do |statement, i|
        statement.merge(Sid: "CrossRegionReplicaRead#{i}", Principal: {AWS: accounts.uniq.map { "arn:aws:iam::#{it}:root" }}, Condition: {ArnEquals: {"aws:PrincipalArn": roles}})
      end
    end

    def gcp_create_bucket
      super
      grant_listener_s3_bucket_access
    end

    def gcp_grant_listener_s3_bucket_access
      update_listener_gcs_bindings(grant: true)
    end

    def gcp_revoke_listener_s3_bucket_access
      update_listener_gcs_bindings(grant: false)
    end

    # Keys follow the listener's layout (wal-listener uploader.rs). objectCreator
    # can't replace an object, so existing wal_005/ segments can't be overwritten.
    def listener_gcs_bindings
      objects = "projects/_/buckets/#{ubid}/objects"
      {
        "roles/storage.objectCreator" => {title: "wal-listener-archive", expression: %(resource.name.startsWith("#{objects}/wal_005/"))},
        "roles/storage.objectUser" => {title: "wal-listener-tail-and-stamp", expression: %(resource.name.startsWith("#{objects}/dr-tail/") || resource.name == "#{objects}/listener-state.json")},
      }
    end

    # Read-modify-write of the listener's bindings on the bucket. Both ways also
    # drop the member from the old whole-bucket objectUser binding, so a
    # re-grant moves an existing bucket onto the scoped ones.
    def update_listener_gcs_bindings(grant:)
      member = location.wal_listener_cluster&.gcp&.gcs_principal
      return if member.to_s.empty?
      # Not created yet: gcp_create_bucket grants once it is.
      return unless (bucket = blob_storage_client.bucket(ubid))

      policy = bucket.policy requested_policy_version: 3
      changed = false
      listener_gcs_bindings.each do |role, condition|
        role_binding = policy.bindings.find { it.role == role && it.condition&.expression == condition[:expression] }
        if grant
          next if role_binding&.members&.include?(member)
          role_binding ? role_binding.members << member : policy.bindings.insert(role:, members: [member], condition:)
          changed = true
        elsif role_binding&.members&.delete(member)
          policy.bindings.remove(role_binding) if role_binding.members.empty?
          changed = true
        end
      end

      if (legacy = policy.bindings.find { it.role == "roles/storage.objectUser" && it.condition.nil? })&.members&.delete(member)
        policy.bindings.remove(legacy) if legacy.members.empty?
        changed = true
      end
      return unless changed

      # GCS reports version 1 until the bucket has a conditional binding.
      policy.version = 3
      bucket.policy = policy
    end

    # Metal timelines are backed by MinIO, whose credentials are already
    # per-timeline; there is no separate cluster principal to grant.
    def metal_grant_listener_s3_bucket_access
    end

    def metal_revoke_listener_s3_bucket_access
    end
  end
end
