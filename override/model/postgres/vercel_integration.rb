# frozen_string_literal: true

class PostgresResource
  # A resource tagged chc_integration=vercel gets a pam pg_hba.conf line for
  # the chpg_jwt group plus a pam_pgjwt validator config. Untagged resources
  # are unaffected.
  module VercelIntegration
    TAG_KEY = "chc_integration"
    TAG_VALUE = "vercel"

    def self.enabled?(tags)
      tags.any? { it["key"] == TAG_KEY && it["value"] == TAG_VALUE }
    end

    # nil unless both issuer and jwks url are configured, so a half-configured
    # env writes no file rather than an unverifiable validator.
    def self.jwt_validators
      issuer = Config.vercel_jwt_issuer or return
      jwks_url = Config.vercel_jwt_jwks_url or return
      [{"issuer" => issuer, "jwks_url" => jwks_url, "algs" => ["RS256"]}]
    end
  end
end
