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

    def aws_grant_listener_s3_bucket_access
      principal = location.wal_listener_cluster&.aws&.s3_principal_arn
      return if principal.to_s.empty?

      policy = {
        Version: "2012-10-17",
        Statement: [{
          Sid: "WalListenerDRTail",
          Effect: "Allow",
          Principal: {AWS: principal},
          Action: ["s3:GetObject", "s3:PutObject", "s3:ListBucket", "s3:GetBucketLocation"],
          Resource: ["arn:aws:s3:::#{ubid}", "arn:aws:s3:::#{ubid}/*"],
        }],
      }
      blob_storage_client.put_bucket_policy(bucket: ubid, policy: policy.to_json)
    end

    # GCS has no bucket-policy equivalent to grant a cross-account principal the
    # way S3 does, and no wal-listener cluster runs on GCP yet. A no-op rather
    # than a raise: the listener provisioning path calls this unconditionally.
    def gcp_grant_listener_s3_bucket_access
    end

    # Metal timelines are backed by MinIO, whose credentials are already
    # per-timeline; there is no separate cluster principal to grant.
    def metal_grant_listener_s3_bucket_access
    end
  end
end
