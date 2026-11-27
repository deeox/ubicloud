# frozen_string_literal: true

require "json_schema"
require "yaml"

# The OIDC providers whose tokens opsapi accepts, read from the YAML file
# named by Config.opsapi_oidc_config_path and described by
# opsapi/oidc_config.schema.json.
module Opsapi::OidcConfig
  schema = JSON.parse(File.read("opsapi/oidc_config.schema.json"))
  GROUPS = schema.dig("properties", "providers", "items", "properties", "group_mapping", "properties").keys.map(&:to_sym).freeze
  SCHEMA = JsonSchema.parse!(schema).tap(&:expand_references!)

  Provider = Struct.new(:issuer_url, :audiences, :jwks_uri, :username_claim, :groups_claim, :group_mapping)

  class Invalid < StandardError; end

  # path => providers. The file is read once per process.
  CACHE = {}
  MUTEX = Mutex.new

  # Called while the app loads, so a process that serves opsapi does not
  # start with a config file it cannot use.
  def self.preload
    path = Config.opsapi_oidc_config_path
    providers(path) if Config.opsapi_enabled && path
  end

  def self.providers(path)
    MUTEX.synchronize { CACHE[path] ||= load(path) }
  end

  def self.load(path)
    config = YAML.safe_load_file(path)
    valid, errors = SCHEMA.validate(config)
    fail Invalid, "#{path}: #{errors.map { "#{it.pointer}: #{it.message}" }.join("; ")}" unless valid

    config["providers"].map do
      Provider.new(
        it["issuer_url"], it["audiences"], it["jwks_uri"],
        it.fetch("username_claim", "sub"), it.fetch("groups_claim", "groups"),
        it.fetch("group_mapping", {}).transform_keys(&:to_sym),
      ).freeze
    end.freeze
  end
end
