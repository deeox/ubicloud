# frozen_string_literal: true

require "base64"
require "google/apis/container_v1"
require "googleauth"

class PostgresWalListenerCluster < Sequel::Model
  module Gcp
    # userinfo.email scope required, as the email is used as rbac subject.
    SCOPES = [LocationCredentialGcp::CLOUD_PLATFORM_SCOPE, "https://www.googleapis.com/auth/userinfo.email"].freeze

    # Process-lifetime impersonated credentials, keyed by service account
    CREDENTIALS_CACHE = {}
    CREDENTIALS_CACHE_MUTEX = Mutex.new

    private

    def gcp_cluster_client_token
      credentials = _gcp_credentials
      credentials.apply!({})
      credentials.access_token
    end

    def gcp_describe_cluster
      container = Google::Apis::ContainerV1::ContainerService.new
      container.authorization = _gcp_credentials
      project = gcp&.cluster_project_id || location.location_credential_gcp.project_id
      region = location.name.delete_prefix("gcp-")
      cluster = container.get_project_location_cluster("projects/#{project}/locations/#{region}/clusters/#{cluster_name}")
      # endpoint is a bare IP; cluster_ca_certificate is base64-encoded PEM.
      {endpoint: "https://#{cluster.endpoint}", ca: Base64.decode64(cluster.master_auth.cluster_ca_certificate)}
    end

    def _gcp_credentials
      service_account_email = location.location_credential_gcp.service_account_email

      if (cached = CREDENTIALS_CACHE_MUTEX.synchronize { CREDENTIALS_CACHE[service_account_email] })
        return cached
      end

      built = Google::Auth::ImpersonatedServiceAccountCredentials.make_creds(
        source_credentials: Google::Auth.get_application_default(LocationCredentialGcp::CLOUD_PLATFORM_SCOPE),
        impersonation_url: "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/#{service_account_email}:generateAccessToken",
        scope: SCOPES,
      )
      CREDENTIALS_CACHE_MUTEX.synchronize { CREDENTIALS_CACHE[service_account_email] ||= built }
    end
  end
end
