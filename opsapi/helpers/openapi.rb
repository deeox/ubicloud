# frozen_string_literal: true

class Opsapi::App
  # A route that has no operation in openapi.yml cannot run.
  def validate_request
    @schema_validator = SCHEMA_ROUTER.build_schema_validator(request)
    unless @schema_validator.link_exist?
      fail "#{request.request_method} #{request.path_info} is not in opsapi/openapi.yml"
    end

    @schema_validator.request_validate(request)
  end

  # A mismatch in a response the error handler produced cannot fail a spec:
  # Roda swallows what an after hook raises for it.
  def validate_response(res)
    return unless res && @schema_validator

    @schema_validator.response_validate(*res, true)
  rescue Committee::InvalidResponse => e
    raise if Config.opsapi_strict_responses

    Clog.emit("opsapi response does not match openapi", Util.exception_to_hash(e, into: {method: request.request_method, path: request.path}))
  end
end
