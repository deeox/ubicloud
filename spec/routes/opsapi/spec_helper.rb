# frozen_string_literal: true

require_relative "../spec_helper"
require "tempfile"

OPSAPI_SIGNING_KEY = OpenSSL::PKey::RSA.generate(2048)
OPSAPI_OTHER_KEY = OpenSSL::PKey::RSA.generate(2048)

RSpec.configure do |config|
  config.include(Module.new do
    # A provider entry for the OIDC config file, with string keys as in YAML.
    def opsapi_provider(**overrides)
      {
        "issuer_url" => "https://idp.example.com",
        "audiences" => ["opsapi-client"],
        "jwks_uri" => "https://idp.example.com/jwks",
        "group_mapping" => {"support" => ["dataplanectl-support"]},
      }.merge(overrides.transform_keys(&:to_s)).compact
    end

    # Points Config.opsapi_oidc_config_path at a file with the given content.
    def opsapi_oidc_config(content)
      file = Tempfile.new(["opsapi-oidc", ".yaml"])
      file.write(content.is_a?(String) ? content : YAML.dump(content))
      file.close
      (@opsapi_oidc_config_files ||= []) << file
      allow(Config).to receive(:opsapi_oidc_config_path).and_return(file.path)
    end

    def opsapi_providers(*providers)
      opsapi_oidc_config("providers" => providers)
    end

    def opsapi_jwks(*keys)
      JSON.generate(JWT::JWK::Set.new(keys.map { JWT::JWK.new(it) }).export)
    end

    def opsapi_token(key: OPSAPI_SIGNING_KEY, kid_of: OPSAPI_SIGNING_KEY, algorithm: "RS256", **claims)
      payload = {iss: "https://idp.example.com", aud: "opsapi-client", sub: "operator", exp: Time.now.to_i + 300, groups: ["dataplanectl-support"]}.merge(claims).compact
      JWT.encode(payload, key, algorithm, {kid: JWT::JWK.new(kid_of).kid})
    end

    def opsapi_login(...)
      header "Authorization", "Bearer #{opsapi_token(...)}"
    end

    def opsapi_body
      expect(last_response.status).to eq(200)
      JSON.parse(last_response.body)
    end

    def opsapi_error
      JSON.parse(last_response.body).fetch("error")
    end
  end)

  config.define_derived_metadata(file_path: %r{\A\./spec/routes/opsapi/}) do |metadata|
    metadata[:clover_opsapi] = true
  end

  config.before do |example|
    next unless example.metadata[:clover_opsapi]

    header "Host", "opsapi.ubicloud.com"
    allow(Config).to receive(:opsapi_enabled).and_return(true)
    opsapi_providers(opsapi_provider)
    stub_request(:get, "https://idp.example.com/jwks").to_return(body: opsapi_jwks(OPSAPI_SIGNING_KEY))
  end
end
