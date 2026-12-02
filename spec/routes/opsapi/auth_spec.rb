# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Opsapi::App do
  let(:path) { "/postgres/#{PostgresResource.generate_ubid}" }

  def expect_unauthenticated
    expect(last_response.status).to eq(401)
    expect(opsapi_error).to eq("code" => 401, "type" => "InvalidCredentials", "message" => "must include a valid bearer token in Authorization header")
  end

  it "is not served by a process without OPSAPI_ENABLED" do
    expect(Config).to receive(:opsapi_enabled).and_return(false)
    opsapi_login
    get path
    expect(last_response.status).to eq(404)
    expect(last_response.content_type).to eq("application/json")
    expect(opsapi_error).to eq("code" => 404, "type" => "ResourceNotFound", "message" => "Sorry, we couldn't find the resource you're looking for.")
    expect(a_request(:get, "https://idp.example.com/jwks")).not_to have_been_made
  end

  describe "authentication" do
    it "rejects requests without a token" do
      get path
      expect_unauthenticated
      expect(a_request(:get, "https://idp.example.com/jwks")).not_to have_been_made
    end

    it "rejects a header that is not a bearer token" do
      header "Authorization", "Basic #{opsapi_token}"
      get path
      expect_unauthenticated
    end

    it "rejects every token when no OIDC config file is named" do
      expect(Config).to receive(:opsapi_oidc_config_path).and_return(nil)
      opsapi_login
      get path
      expect_unauthenticated
    end

    it "rejects every token when the config file lists no providers" do
      opsapi_providers
      opsapi_login
      get path
      expect_unauthenticated
    end

    it "rejects a token whose payload is not an object" do
      header "Authorization", "Bearer #{JWT.encode(["operator"], OPSAPI_SIGNING_KEY, "RS256")}"
      get path
      expect_unauthenticated
    end

    it "rejects a token signed by another key" do
      opsapi_login(key: OPSAPI_OTHER_KEY)
      get path
      expect_unauthenticated
    end

    it "rejects a token signed with a symmetric algorithm" do
      opsapi_login(key: OPSAPI_SIGNING_KEY.public_key.to_pem, algorithm: "HS256")
      get path
      expect_unauthenticated
    end

    it "rejects an unsigned token" do
      opsapi_login(key: nil, algorithm: "none")
      get path
      expect_unauthenticated
    end

    it "rejects a token whose payload was changed after signing" do
      header_part, _, signature = opsapi_token(groups: ["engineering"]).split(".")
      forged = JWT.encode({iss: "https://idp.example.com", aud: "opsapi-client", sub: "operator", exp: Time.now.to_i + 300, groups: ["dataplanectl-support"]}, nil, "none").split(".")[1]
      header "Authorization", "Bearer #{header_part}.#{forged}.#{signature}"
      get path
      expect_unauthenticated
    end

    it "rejects an expired token" do
      opsapi_login(exp: Time.now.to_i - 60)
      get path
      expect_unauthenticated
    end

    it "rejects a token without an expiry" do
      opsapi_login(exp: nil)
      get path
      expect_unauthenticated
    end

    it "rejects a token from another issuer" do
      opsapi_login(iss: "https://other.example.com")
      get path
      expect_unauthenticated
    end

    it "rejects a token for another audience" do
      opsapi_login(aud: "another-client")
      get path
      expect_unauthenticated
    end

    it "rejects a token without an audience" do
      opsapi_login(aud: nil)
      get path
      expect_unauthenticated
    end
  end

  describe "providers" do
    def expect_authorized_as(**caller)
      expect(Clog).to receive(:emit).with("opsapi request authorized", {opsapi_request_authorized: hash_including(caller)}).and_call_original
      get path
      expect(last_response.status).to eq(404)
    end

    it "accepts any of a provider's audiences" do
      opsapi_providers(opsapi_provider(audiences: ["opsapi-client", "clickgresctl"]))

      opsapi_login(aud: "clickgresctl")
      expect_authorized_as(groups: [:support])

      opsapi_login(aud: ["unrelated", "opsapi-client"])
      expect_authorized_as(groups: [:support])

      opsapi_login(aud: "unrelated")
      get path
      expect_unauthenticated
    end

    it "accepts several issuers, each with its own keys and group mapping" do
      opsapi_providers(
        opsapi_provider,
        opsapi_provider(issuer_url: "https://other.example.com", jwks_uri: "https://other.example.com/keys", group_mapping: {"admin" => ["dataplanectl-support"]}),
      )
      stub_request(:get, "https://other.example.com/keys").to_return(body: opsapi_jwks(OPSAPI_OTHER_KEY))
      other = {iss: "https://other.example.com", key: OPSAPI_OTHER_KEY, kid_of: OPSAPI_OTHER_KEY}

      opsapi_login
      expect_authorized_as(issuer: "https://idp.example.com", groups: [:support])

      opsapi_login(**other)
      expect_authorized_as(issuer: "https://other.example.com", groups: [:admin])

      opsapi_login(**other, key: OPSAPI_SIGNING_KEY)
      get path
      expect_unauthenticated
    end

    it "tells providers that share an issuer apart by audience" do
      opsapi_providers(
        opsapi_provider(group_mapping: {"support" => ["operators"]}),
        opsapi_provider(audiences: ["admin-tools"], group_mapping: {"admin" => ["operators"]}),
      )

      opsapi_login(groups: ["operators"])
      expect_authorized_as(groups: [:support])

      opsapi_login(groups: ["operators"], aud: "admin-tools")
      expect_authorized_as(groups: [:admin])
    end

    it "finds the keys through the issuer's discovery document when no jwks_uri is given" do
      opsapi_providers(opsapi_provider(issuer_url: "https://idp.example.com/", jwks_uri: nil))
      stub_request(:get, "https://idp.example.com/.well-known/openid-configuration").to_return(body: {jwks_uri: "https://idp.example.com/discovered"}.to_json)
      stub_request(:get, "https://idp.example.com/discovered").to_return(body: opsapi_jwks(OPSAPI_SIGNING_KEY))

      opsapi_login(iss: "https://idp.example.com/")
      2.times { get path }
      expect(last_response.status).to eq(404)
      expect(a_request(:get, "https://idp.example.com/.well-known/openid-configuration")).to have_been_made.once
      expect(a_request(:get, "https://idp.example.com/discovered")).to have_been_made.once
    end

    it "reads the username and groups from the claims the provider names" do
      opsapi_providers(opsapi_provider(username_claim: "email", groups_claim: "roles"))

      opsapi_login(email: "operator@example.com", roles: ["dataplanectl-support"], groups: nil)
      expect_authorized_as(username: "operator@example.com", groups: [:support])

      expect(Clog).to receive(:emit).with("opsapi request denied", {opsapi_request_denied: hash_including(username: "operator@example.com", groups: [])}).and_call_original
      opsapi_login(email: "operator@example.com")
      get path
      expect(last_response.status).to eq(403)
    end

    it "puts a token in every opsapi group its groups map to" do
      opsapi_providers(opsapi_provider(group_mapping: {"support" => ["a", "b"], "admin" => ["b", "c"]}))

      opsapi_login(groups: ["b"])
      expect_authorized_as(groups: [:support, :admin])

      opsapi_login(groups: ["c"])
      expect_authorized_as(groups: [:admin])
    end

    it "reads the config file once" do
      opsapi_login
      get path
      File.write(Config.opsapi_oidc_config_path, "providers: []")
      get path
      expect(last_response.status).to eq(404)
    end

    it "refuses to serve with a config file it does not understand" do
      {
        "- not a mapping" => /#: /,
        {"providers" => [opsapi_provider, opsapi_provider(client_id: "x")]} => %r{#/providers/1: .*client_id},
        {"providers" => [opsapi_provider(issuer_url: nil)]} => %r{#/providers/0: .*issuer_url},
        {"providers" => [opsapi_provider(issuer_url: "idp.example.com")]} => %r{#/providers/0/issuer_url: },
        {"providers" => [opsapi_provider(jwks_uri: "http://idp.example.com/jwks")]} => %r{#/providers/0/jwks_uri: },
        {"providers" => [opsapi_provider(audiences: [])]} => %r{#/providers/0/audiences: },
        {"providers" => [opsapi_provider(group_mapping: {"owner" => ["a"]})]} => %r{#/providers/0/group_mapping: .*owner},
        {"providers" => [opsapi_provider(group_mapping: {"support" => "a"}), opsapi_provider(audiences: "x")]} => %r{#/providers/0/group_mapping/support: .*; #/providers/1/audiences: },
      }.each do |content, message|
        opsapi_oidc_config(content)
        opsapi_login
        expect { get path }.to raise_error(Opsapi::OidcConfig::Invalid, message)
      end
    end
  end

  describe "signing keys" do
    it "fetches the provider's keys once and reuses them" do
      opsapi_login
      2.times { get path }
      expect(last_response.status).to eq(404)
      expect(a_request(:get, "https://idp.example.com/jwks")).to have_been_made.once
    end

    it "refetches for an unknown key id only after the minimum interval" do
      stub_request(:get, "https://idp.example.com/jwks").to_return(
        {body: opsapi_jwks(OPSAPI_OTHER_KEY)},
        {body: opsapi_jwks(OPSAPI_SIGNING_KEY)},
      )
      now = Time.now
      allow(Time).to receive(:now) { now }
      opsapi_login

      2.times { get path }
      expect_unauthenticated
      expect(a_request(:get, "https://idp.example.com/jwks")).to have_been_made.once

      now += 61
      get path
      expect(last_response.status).to eq(404)
      expect(a_request(:get, "https://idp.example.com/jwks")).to have_been_made.twice
    end

    it "refetches once the cached keys are an hour old" do
      now = Time.now
      allow(Time).to receive(:now) { now }
      opsapi_login(exp: now.to_i + 7200)
      get path

      now += 3600
      get path
      expect(last_response.status).to eq(404)
      expect(a_request(:get, "https://idp.example.com/jwks")).to have_been_made.twice
    end

    it "rejects tokens while the keys cannot be fetched, retrying after the minimum interval" do
      stub_request(:get, "https://idp.example.com/jwks").to_return({status: 503}, {body: "not json"}, {body: opsapi_jwks(OPSAPI_SIGNING_KEY)})
      now = Time.now
      allow(Time).to receive(:now) { now }
      expect(Clog).to receive(:emit).with("opsapi signing keys fetch failed", hash_including(issuer: "https://idp.example.com", exception: hash_including(class: "Excon::Error::ServiceUnavailable"))).and_call_original
      expect(Clog).to receive(:emit).with("opsapi signing keys fetch failed", hash_including(exception: hash_including(class: "JSON::ParserError"))).and_call_original
      expect(Clog).to receive(:emit).with("opsapi request authorized", anything).and_call_original
      opsapi_login

      2.times { get path }
      expect_unauthenticated
      expect(a_request(:get, "https://idp.example.com/jwks")).to have_been_made.once

      now += 61
      get path
      expect_unauthenticated

      now += 61
      get path
      expect(last_response.status).to eq(404)
      expect(a_request(:get, "https://idp.example.com/jwks")).to have_been_made.times(3)
    end

    it "keeps using the keys it has when a refresh fails" do
      stub_request(:get, "https://idp.example.com/jwks").to_return({body: opsapi_jwks(OPSAPI_SIGNING_KEY)}, {status: 503})
      now = Time.now
      allow(Time).to receive(:now) { now }
      opsapi_login(exp: now.to_i + 7200)
      get path

      now += 3600
      2.times { get path }
      expect(last_response.status).to eq(404)
      expect(a_request(:get, "https://idp.example.com/jwks")).to have_been_made.twice
    end

    it "rejects tokens when the provider publishes a key that cannot be used" do
      good = JWT::JWK.new(OPSAPI_SIGNING_KEY).export
      {
        "non-string modulus" => good.merge(n: 12345),
        "modulus that is not base64" => good.merge(n: "!!"),
        "symmetric key" => {kty: "oct", kid: good[:kid], k: "c2VjcmV0"},
        "point not on the curve" => {kty: "EC", kid: good[:kid], crv: "P-256", x: "AA", y: "AA"},
        "key type it does not support" => {kty: "OKP", kid: good[:kid], crv: "Ed25519", x: "AA"},
      }.each do |name, key|
        opsapi_providers(opsapi_provider)
        stub_request(:get, "https://idp.example.com/jwks").to_return(body: {keys: [key]}.to_json)
        expect(Clog).to receive(:emit).with("opsapi signing keys skipped", {opsapi_signing_keys_skipped: {issuer: "https://idp.example.com", skipped: 1, usable: 0}}).and_call_original
        opsapi_login
        get path
        expect(last_response.status).to eq(401), name
      end
    end

    it "uses the keys it can when the provider also publishes ones it cannot" do
      keys = [{kty: "OKP", kid: "other", crv: "Ed25519", x: "AA"}, JWT::JWK.new(OPSAPI_SIGNING_KEY).export]
      stub_request(:get, "https://idp.example.com/jwks").to_return(body: {keys:}.to_json)
      expect(Clog).to receive(:emit).with("opsapi signing keys skipped", {opsapi_signing_keys_skipped: {issuer: "https://idp.example.com", skipped: 1, usable: 1}}).and_call_original
      expect(Clog).to receive(:emit).with("opsapi request authorized", anything).and_call_original
      opsapi_login
      get path
      expect(last_response.status).to eq(404)
    end

    it "rejects tokens when the provider's documents are not what they should be" do
      discovery = "https://idp.example.com/.well-known/openid-configuration"
      {
        {discovery => "{}"} => /nil is not an https URL/,
        {discovery => {jwks_uri: "http://idp.example.com/jwks"}.to_json} => /"http:\/\/idp.example.com\/jwks" is not an https URL/,
        {discovery => {jwks_uri: "https://idp example.com/jwks"}.to_json} => /idp example.com/,
        {discovery => "[]"} => /did not return a JSON object/,
        {discovery => {jwks_uri: "keys"}.to_json} => /"keys" is not an https URL/,
        {discovery => {jwks_uri: "https://idp.example.com/jwks"}.to_json, "https://idp.example.com/jwks" => '"keys"'} => /did not return a JSON object/,
        {discovery => {jwks_uri: "https://idp.example.com/jwks"}.to_json, "https://idp.example.com/jwks" => {keys: "none"}.to_json} => /has no list of keys/,
      }.each do |bodies, message|
        opsapi_providers(opsapi_provider(jwks_uri: nil))
        bodies.each { |url, body| stub_request(:get, url).to_return(body:) }
        expect(Clog).to receive(:emit).with("opsapi signing keys fetch failed", hash_including(exception: hash_including(message:))).and_call_original
        opsapi_login
        get path
        expect_unauthenticated
      end
    end
  end

  describe "config file at boot" do
    it "is loaded when the process serves opsapi" do
      opsapi_oidc_config("providers: nope")
      expect { Opsapi::OidcConfig.preload }.to raise_error(Opsapi::OidcConfig::Invalid)

      opsapi_providers(opsapi_provider)
      expect(Opsapi::OidcConfig.preload.map(&:issuer_url)).to eq(["https://idp.example.com"])
    end

    it "is not loaded when the process does not serve opsapi" do
      opsapi_oidc_config("providers: nope")
      expect(Config).to receive(:opsapi_enabled).and_return(false)
      expect(Opsapi::OidcConfig.preload).to be_nil
    end

    it "is not loaded when no file is named" do
      expect(Config).to receive(:opsapi_oidc_config_path).and_return(nil)
      expect(Opsapi::OidcConfig.preload).to be_nil
    end
  end

  describe "authorization" do
    def expect_forbidden
      expect(last_response.status).to eq(403)
      expect(opsapi_error).to eq("code" => 403, "type" => "Forbidden", "message" => "token is not in a group allowed to call this route")
    end

    it "admits a token that carries the support group" do
      expect(Clog).to receive(:emit).with("opsapi request authorized", {opsapi_request_authorized: {issuer: "https://idp.example.com", username: "operator", groups: [:support], allowed: [:admin, :support, :readonly], method: "GET", path:}}).and_call_original
      opsapi_login(groups: ["other", "dataplanectl-support"])
      get path
      expect(last_response.status).to eq(404)
    end

    it "denies a token that carries none of the route's groups" do
      expect(Clog).to receive(:emit).with("opsapi request denied", {opsapi_request_denied: {issuer: "https://idp.example.com", username: "operator", groups: [], allowed: [:admin, :support, :readonly], method: "GET", path:}}).and_call_original
      opsapi_login(groups: ["engineering"])
      get path
      expect_forbidden
    end

    describe "with a group mapped to admin" do
      before { opsapi_providers(opsapi_provider(group_mapping: {"support" => ["dataplanectl-support"], "admin" => ["pg-admins"]})) }

      it "admits the admin group on routes that list it" do
        expect(Clog).to receive(:emit).with("opsapi request authorized", {opsapi_request_authorized: {issuer: "https://idp.example.com", username: "operator", groups: [:admin], allowed: [:admin, :support, :readonly], method: "GET", path:}}).and_call_original
        opsapi_login(groups: ["pg-admins"])
        get path
        expect(last_response.status).to eq(404)
      end

      it "admits the admin group on admin-only routes" do
        opsapi_login(groups: ["pg-admins"])
        get "/test/admin-only"
        expect(last_response.status).to eq(200)
      end

      it "does not admit the admin group on routes that do not list it" do
        opsapi_login(groups: ["pg-admins"])
        get "/test/open"
        expect_forbidden
      end

      it "does not admit the support group on admin-only routes" do
        opsapi_login
        get "/test/admin-only"
        expect_forbidden
      end
    end

    describe "with a group mapped to readonly" do
      before do
        opsapi_providers(opsapi_provider(group_mapping: {"support" => ["dataplanectl-support"], "readonly" => ["engineering"]}))
        opsapi_login(groups: ["engineering"])
      end

      it "admits the readonly group on the Postgres lookup and search" do
        expect(Clog).to receive(:emit).with("opsapi request authorized", {opsapi_request_authorized: hash_including(groups: [:readonly])}).twice.and_call_original

        get path
        expect(last_response.status).to eq(404)

        get "/postgres", tag_key: "chc_org_id", tag_value_prefix: "org"
        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)).to eq("items" => [], "total" => 0)
      end

      it "does not admit the readonly group on routes that do not list it" do
        get "/test/open"
        expect_forbidden

        get "/test/admin-only"
        expect_forbidden
      end
    end

    it "admits nobody as admin while no group is mapped to it" do
      opsapi_login(groups: ["pg-admins", "admin", ""])
      get "/test/admin-only"
      expect_forbidden
    end

    it "fails loudly for a route that names an unknown group" do
      opsapi_login
      expect { get "/test/unknown-group" }.to raise_error(Opsapi::App::UnknownGroup, "route lists unknown opsapi groups: nobody")
    end

    it "denies a token without a groups claim" do
      opsapi_login(groups: nil)
      get path
      expect_forbidden
    end

    it "denies every token when the provider maps no groups" do
      opsapi_providers(opsapi_provider(group_mapping: nil))
      opsapi_login
      get path
      expect_forbidden
    end

    it "accepts a single group given as a string" do
      opsapi_login(groups: "dataplanectl-support")
      get path
      expect(last_response.status).to eq(404)
    end

    it "returns 404 for unknown paths without leaking whether the caller is authorized" do
      opsapi_login(groups: [])
      get "/unknown"
      expect(last_response.status).to eq(404)
      expect(opsapi_error).to eq("code" => 404, "type" => "ResourceNotFound", "message" => "Sorry, we couldn't find the resource you're looking for.")
    end

    it "does not serve other methods on a route" do
      opsapi_login
      post path
      expect(last_response.status).to eq(404)
    end
  end

  describe "deny by default" do
    # The routes under /test exist only in the test environment. The ones
    # that must not run raise, which fails the example instead of a 403.
    before { opsapi_login }

    it "serves a route whose groups admit the caller" do
      get "/test/open"
      expect(last_response.status).to eq(200)
      expect(last_response.headers["content-type"]).to eq("application/json")
      expect(JSON.parse(last_response.body)).to eq("ok" => true)
    end

    it "does not run a route that declares no groups" do
      get "/test/no-groups"
      expect(last_response.status).to eq(403)
    end

    it "does not run a route that declares an empty group list" do
      post "/test/empty-groups"
      expect(last_response.status).to eq(403)
    end

    it "fails loudly for a route whose groups key is misspelled" do
      expect { get "/test/misspelled-groups" }.to raise_error(KeyError, "key not found: :groups")
    end

    it "does not send an error raised from a block that is not a verb block" do
      get "/test/not-found-before-groups"
      expect(last_response.status).to eq(403)
      expect(opsapi_error["type"]).to eq("Forbidden")
    end

    it "does not send a response halted from a block that is not a verb block" do
      get "/test/halts"
      expect(last_response.status).to eq(403)
      expect(last_response.content_type).to eq("application/json")
      expect(opsapi_error).to eq("code" => 403, "type" => "Forbidden", "message" => "token is not in a group allowed to call this route")
    end

    it "does not return a body from a block that is not a verb block" do
      get "/test/not-a-verb-block"
      expect(last_response.status).to eq(403)
      expect(last_response.body).not_to include("leak")
    end

    it "raises unexpected errors in the test environment" do
      expect { get "/test/bug" }.to raise_error(RuntimeError, "bug in a route")
    end

    it "logs unexpected errors and returns a generic 500" do
      expect(Clog).to receive(:emit).with("opsapi request authorized", anything).and_call_original
      expect(Clog).to receive(:emit).with("opsapi route exception", hash_including(exception: hash_including(message: "test error"))).and_call_original
      get "/test/error"
      expect(last_response.status).to eq(500)
      expect(opsapi_error).to eq("code" => 500, "type" => "UnexpectedError", "message" => "Sorry, we couldn't process your request because of an unexpected error.")
    end
  end
end
