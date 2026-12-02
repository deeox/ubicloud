# frozen_string_literal: true

require "committee"
require "roda"

# Internal API for ClickHouse operator tooling, served on the opsapi. host.
# A route is denied unless it lists the opsapi groups that may call it.
class Opsapi::App < Roda
  Opsapi::OidcConfig.preload

  OPENAPI_YAML = File.read("opsapi/openapi.yml").freeze
  OPENAPI = OpenAPIParser.load("opsapi/openapi.yml", strict_reference_validation: true)
  SCHEMA = Committee::Drivers::OpenAPI3::Driver.new.parse(OPENAPI)
  SCHEMA_ROUTER = SCHEMA.build_router(schema: SCHEMA, strict: true)

  Unreloader.require("opsapi/helpers") {}
  Unreloader.record_split_class(__FILE__, "opsapi/helpers")

  plugin :all_verbs
  plugin :json
  plugin :hooks
  plugin :hash_branches
  plugin :typecast_params

  plugin :symbol_matchers
  # An id in a path is a UBID or a UUID; a route always receives the UBID.
  symbol_matcher(:ubid, /([a-tv-z0-9]{26}|\h{8}-\h{4}-\h{4}-\h{4}-\h{12})/, segment: true) do |id|
    (id.bytesize == 26) ? id : UBID.to_ubid(id)
  end

  plugin :not_found do
    @respond_unauthorized = true
    error_body(404, "ResourceNotFound", "Sorry, we couldn't find the resource you're looking for.")
  end

  plugin :error_handler do |e|
    case e
    when CloverError
      response.status = e.code
      error_body(e.code, e.type, e.message)
    when Committee::BadRequest, Committee::InvalidRequest
      response.status = 400
      error_body(400, "InvalidRequest", e.message)
    else
      raise e if Config.test? && e.message != "test error"

      Clog.emit("opsapi route exception", Util.exception_to_hash(e, into: {request: request.inspect}))
      @respond_unauthorized = true
      response.status = 500
      error_body(500, "UnexpectedError", "Sorry, we couldn't process your request because of an unexpected error.")
    end
  end

  class RodaRequest
    private

    # A verb block runs only after the route's groups: list admits the
    # caller and the request matches the route's operation in openapi.yml.
    # A route without a groups: list admits nobody.
    def _verb(args)
      allowed = args.pop.fetch(:groups) if args.last.is_a?(Hash)
      super do |*captures|
        scope.authorize_groups(allowed)
        scope.validate_request
        yield(*captures)
      end
    end
  end

  before do
    authenticate
  end

  after do |res|
    check_response_allowed(res)
    validate_response(res)
  end

  route(&:hash_branches)

  if Config.production? || ENV["FORCE_AUTOLOAD"] == "1"
    Unreloader.require("opsapi/routes")
  # simplecov:disable
  else
    plugin :autoload_hash_branches
    autoload_hash_branch_dir("opsapi/routes")
    Unreloader.autoload("opsapi/routes", delete_hook: proc { |f| hash_branch(File.basename(f, ".rb")) }) {}
  end
  # simplecov:enable
end
