# frozen_string_literal: true

class Opsapi::App
  FORBIDDEN_MESSAGE = "token is not in a group allowed to call this route"

  class UnknownGroup < StandardError; end

  def authenticate
    path = Config.opsapi_oidc_config_path
    token = env["HTTP_AUTHORIZATION"]&.[](/\ABearer (\S+)\z/, 1)
    provider, claims = Opsapi::TokenVerifier.verify(Opsapi::OidcConfig.providers(path), token) if path && token

    unless provider
      @respond_unauthorized = true
      fail CloverError.new(401, "InvalidCredentials", "must include a valid bearer token in Authorization header")
    end

    token_groups = Array(claims[provider.groups_claim]).map(&:to_s)
    @groups = provider.group_mapping.filter_map { |group, members| group if members.intersect?(token_groups) }
    @caller = {issuer: provider.issuer_url, username: claims[provider.username_claim]}
  end

  def authorize_groups(allowed)
    unknown = allowed.to_a - Opsapi::OidcConfig::GROUPS
    fail UnknownGroup, "route lists unknown opsapi groups: #{unknown.join(", ")}" unless unknown.empty?

    log = {**@caller, groups: @groups, allowed:, method: request.request_method, path: request.path}

    unless allowed&.intersect?(@groups)
      Clog.emit("opsapi request denied", {opsapi_request_denied: log})
      forbidden
    end

    Clog.emit("opsapi request authorized", {opsapi_request_authorized: log})
    @authorized = true
  end

  # Anything a block that is not a verb block returns, halts with or raises
  # is replaced with a 403. Only a 401, a 403, the router's 404 and an
  # unexpected 500 reach a caller no route has admitted.
  def check_response_allowed(res)
    return if !res || @authorized || @respond_unauthorized

    body = error_body(403, "Forbidden", FORBIDDEN_MESSAGE).to_json
    res.replace([403, {"content-type" => "application/json", "content-length" => body.bytesize.to_s}, [body]])
  end

  def check_found_object(obj)
    fail CloverError.new(404, "ResourceNotFound", "Sorry, we couldn't find the resource you're looking for.") unless obj
  end

  def error_body(code, type, message)
    {error: {code:, type:, message:}}
  end

  def forbidden
    @respond_unauthorized = true
    fail CloverError.new(403, "Forbidden", FORBIDDEN_MESSAGE)
  end
end
