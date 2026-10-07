# frozen_string_literal: true

class PostgresTimeline
  module PrependMethods
    # Grant the wal-listener's EKS principal cross-account access so it can
    # deliver the failover tail to S3.
    def aws_create_bucket
      super
      grant_listener_s3_bucket_access
    end

    # Give the listener's cluster principal read/write on this timeline's bucket.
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

    def aws_grant_listener_s3_bucket_access
      put_listener_bucket_policy("Allow")
    end

    # The listener statement is the bucket's only policy. Overwrite it with a
    # Deny: the location role may put bucket policies but not delete them.
    def aws_revoke_listener_s3_bucket_access
      put_listener_bucket_policy("Deny")
    end

    def put_listener_bucket_policy(effect)
      principal = location.wal_listener_cluster&.aws&.s3_principal_arn
      return if principal.to_s.empty?

      policy = {
        Version: "2012-10-17",
        Statement: [{
          Sid: "WalListenerDRTail",
          Effect: effect,
          Principal: {AWS: principal},
          Action: ["s3:GetObject", "s3:PutObject", "s3:ListBucket", "s3:GetBucketLocation"],
          Resource: ["arn:aws:s3:::#{ubid}", "arn:aws:s3:::#{ubid}/*"],
        }],
      }
      blob_storage_client.put_bucket_policy(bucket: ubid, policy: policy.to_json)
    end

    def gcp_create_bucket
      super
      grant_listener_s3_bucket_access
    end

    LISTENER_GCS_ROLE = "roles/storage.objectUser"

    def gcp_grant_listener_s3_bucket_access
      member = location.wal_listener_cluster&.gcp&.gcs_principal
      return if member.to_s.empty?
      # Not created yet: gcp_create_bucket grants once it is.
      return unless (bucket = blob_storage_client.bucket(ubid))

      policy = bucket.policy requested_policy_version: 3

      if (role_binding = policy.bindings.find { it.role == LISTENER_GCS_ROLE && it.condition.nil? })
        return if role_binding.members.include?(member)
        role_binding.members << member
      else
        policy.bindings.insert(role: LISTENER_GCS_ROLE, members: [member])
      end
      bucket.policy = policy
    end

    def gcp_revoke_listener_s3_bucket_access
      member = location.wal_listener_cluster&.gcp&.gcs_principal
      return if member.to_s.empty?
      return unless (bucket = blob_storage_client.bucket(ubid))

      policy = bucket.policy requested_policy_version: 3
      role_binding = policy.bindings.find { it.role == LISTENER_GCS_ROLE && it.condition.nil? }
      return unless role_binding&.members&.include?(member)

      role_binding.members.delete(member)
      policy.bindings.remove(role_binding) if role_binding.members.empty?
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
