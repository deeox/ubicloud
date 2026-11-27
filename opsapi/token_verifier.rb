# frozen_string_literal: true

require "excon"
require "jwt"

# Verifies bearer tokens against the published signing keys of the providers
# in Opsapi::OidcConfig.
module Opsapi::TokenVerifier
  ALGORITHMS = %w[RS256 ES256].freeze
  JWKS_TTL = 3600
  # Floor between fetches, so tokens with unknown key ids cannot make the
  # control plane hammer the provider.
  JWKS_MIN_REFRESH_INTERVAL = 60

  # One per provider. Its mutex is held across the fetch.
  Jwks = Struct.new(:mutex, :fetched_at, :attempted_at, :keys)
  JWKS_CACHE = {}.compare_by_identity
  JWKS_MUTEX = Mutex.new
  NO_KEYS = JWT::JWK::Set.new.freeze

  class FetchError < StandardError; end
  JWKS_FETCH_ERRORS = [Excon::Error, JSON::ParserError, URI::InvalidURIError, FetchError].freeze
  KEY_MEMBERS = {"RSA" => %w[n e].freeze, "EC" => %w[crv x y].freeze}.freeze

  # Returns the provider that issued the token and the token's claims, or
  # nil if the token is not acceptable to any provider.
  def self.verify(providers, token)
    unverified = JWT.decode(token, nil, false)[0]
    return unless unverified.is_a?(Hash)

    audiences = Array(unverified["aud"])
    provider = providers.find { it.issuer_url == unverified["iss"] && it.audiences.intersect?(audiences) }
    return unless provider

    claims = JWT.decode(
      token, nil, true,
      algorithms: ALGORITHMS,
      jwks: ->(options) { jwks(provider, kid_not_found: options[:kid_not_found]) },
      iss: provider.issuer_url, verify_iss: true,
      aud: provider.audiences, verify_aud: true,
      required_claims: ["exp"],
    )[0]
    [provider, claims]
  rescue JWT::DecodeError
    nil
  end

  # When a fetch fails, the keys already held stay in use.
  def self.jwks(provider, kid_not_found:)
    jwks = JWKS_MUTEX.synchronize { JWKS_CACHE[provider] ||= Jwks.new(Mutex.new, nil, nil, NO_KEYS) }
    jwks.mutex.synchronize do
      now = Time.now
      due = !jwks.fetched_at || now - jwks.fetched_at >= JWKS_TTL || kid_not_found
      if due && (!jwks.attempted_at || now - jwks.attempted_at >= JWKS_MIN_REFRESH_INTERVAL)
        jwks.attempted_at = now
        begin
          jwks.keys = fetch_keys(provider)
          jwks.fetched_at = now
        rescue *JWKS_FETCH_ERRORS => e
          Clog.emit("opsapi signing keys fetch failed", Util.exception_to_hash(e, into: {issuer: provider.issuer_url}))
        end
      end
      jwks.keys
    end
  end

  def self.fetch_keys(provider)
    jwks_uri = provider.jwks_uri || get_json("#{provider.issuer_url.chomp("/")}/.well-known/openid-configuration")["jwks_uri"]
    keys = get_json(jwks_uri)["keys"]
    fail FetchError, "#{jwks_uri} has no list of keys" unless keys.is_a?(Array) && keys.all?(Hash)

    usable = keys.filter_map { usable_key(it) }
    if usable.size < keys.size
      Clog.emit("opsapi signing keys skipped", {opsapi_signing_keys_skipped: {issuer: provider.issuer_url, skipped: keys.size - usable.size, usable: usable.size}})
    end

    JWT::JWK::Set.new(usable)
  end

  # A key that does not load would fail the verification of a token naming it.
  def self.usable_key(key)
    members = KEY_MEMBERS[key["kty"]]
    return unless members&.all? { key[it].is_a?(String) }

    jwk = JWT::JWK.new(key)
    jwk.verify_key
    jwk
  rescue JWT::DecodeError, OpenSSL::OpenSSLError
    nil
  end

  def self.get_json(url)
    fail FetchError, "#{url.inspect} is not an https URL" unless url.is_a?(String) && url.start_with?("https://")

    document = JSON.parse(Excon.get(url, headers: {"Accept" => "application/json"}, expects: 200, connect_timeout: 5, read_timeout: 5).body)
    fail FetchError, "#{url} did not return a JSON object" unless document.is_a?(Hash)

    document
  end
end
