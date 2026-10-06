# frozen_string_literal: true

require "json"
require "jwt"

module OtelTokenMethods
  def otel_token_path
    "/home/otelcol/otlp-export.token"
  end

  def write_otel_token(subject, timeout: nil)
    return unless Config.postgres_otel_otlp_export_jwt_oidc_provider_id

    oidc_provider = OidcProvider[Config.postgres_otel_otlp_export_jwt_oidc_provider_id]
    unless oidc_provider
      raise "Configured postgres_otel_otlp_export_jwt_oidc_provider_id=#{Config.postgres_otel_otlp_export_jwt_oidc_provider_id} does not correspond to an existing OidcProvider"
    end

    additional_body_params = {}
    if Config.postgres_otel_otlp_export_additional_metadata_field
      additional_body_params[Config.postgres_otel_otlp_export_additional_metadata_field.to_sym] = JSON.generate(subject.otel_token_metadata)
    end

    access_token = oidc_provider.client_credentials_token(
      audience: subject.otel_token_audience,
      additional_body_params:,
      timeout:,
    )

    vm.sshable.write_file(otel_token_path, access_token, user: "otelcol")
    vm.sshable.cmd("sudo chmod 600 :otel_token_path", otel_token_path:)
    vm.sshable.cmd("sudo systemctl reload otelcol-contrib || sudo systemctl restart otelcol-contrib")
  end

  def otel_token_needs_refresh?
    return false unless Config.postgres_otel_otlp_export_jwt_oidc_provider_id

    cached = otel_token_jwt
    if cached && (cached_iat = cached["iat"]) && (cached_exp = cached["exp"])
      two_thirds_point = cached_iat + (cached_exp - cached_iat) * 2 / 3
      return false if Time.now.to_i < two_thirds_point
    end

    token = vm.sshable.cmd("sudo test -f :otel_token_path && sudo cat :otel_token_path || true", otel_token_path:, log: false).strip
    return true if token.empty?

    begin
      payload, _header = JWT.decode(token, nil, false)
      iat = payload["iat"]
      exp = payload["exp"]

      return true unless iat && exp

      new_jwt = {"iat" => iat, "exp" => exp}
      self.otel_token_jwt = new_jwt unless cached == new_jwt

      Time.now.to_i >= iat + (exp - iat) * 2 / 3
    rescue JWT::DecodeError => e
      Clog.emit("OTel token JWT decode failed", {otel_token_jwt_decode_error: {error: e.message}})
      true
    end
  end
end
