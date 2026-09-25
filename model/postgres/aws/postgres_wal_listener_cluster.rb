# frozen_string_literal: true

require "base64"
require "aws-sdk-eks"
require "kubeclient"
require "http/cookie"

class PostgresWalListenerCluster < Sequel::Model
  module Aws
    # Process-lifetime AssumeRoleCredentials, keyed by role ARN.
    CREDENTIALS_CACHE = {}
    CREDENTIALS_CACHE_MUTEX = Mutex.new

    private

    # A SigV4-presigned STS GetCallerIdentity URL, which the cluster's IAM
    # authenticator resolves back to our principal. Bound to this one cluster by
    # the signed X-K8s-Aws-Id header, and presigned with X-Amz-Expires=60.
    def aws_cluster_client_token
      Kubeclient::AmazonEksCredentials.token(
        _aws_eks_credentials,
        cluster_name,
        region: location.name,
      )
    end

    def aws_describe_cluster
      cluster = ::Aws::EKS::Client
        .new(region: location.name, credentials: _aws_eks_credentials)
        .describe_cluster(name: cluster_name).cluster
      # certificate_authority.data is base64-encoded PEM.
      {endpoint: cluster.endpoint, ca: Base64.decode64(cluster.certificate_authority.data)}
    end

    # Credentials for talking to the EKS control plane.
    def _aws_eks_credentials
      # Checked before the location credential is touched: a cluster with its own
      # role is reachable whether or not the location has one.
      cluster_role_arn = aws&.cluster_role_arn
      return _aws_assumed_credentials(cluster_role_arn) if cluster_role_arn

      credential = location.location_credential_aws ||
        raise("wal_listener_cluster for location #{location.name} has no AWS credential")

      return _aws_assumed_credentials(credential.assume_role) if credential.assume_role

      credential.credentials
    end

    def _aws_assumed_credentials(role_arn)
      if (cached = CREDENTIALS_CACHE_MUTEX.synchronize { CREDENTIALS_CACHE[role_arn] })
        return cached
      end

      built = ::Aws::AssumeRoleCredentials.new(role_arn:, role_session_name: Config.aws_role_session_name)
      CREDENTIALS_CACHE_MUTEX.synchronize { CREDENTIALS_CACHE[role_arn] ||= built }
    end
  end
end
