# frozen_string_literal: true

require "yaml"

module NetworkMetering
  module GcpTierMap
    def self.load
      path = Config.pg_network_metering_gcp_tier_map_path
      return {} if path.nil? || path.empty?
      @cache ||= {}
      @cache[path] ||= parse(path)
    end

    def self.reset!
      @cache = {}
    end

    def self.parse(path)
      loaded = YAML.safe_load_file(path)
      return {} if loaded.nil?
      unless loaded.is_a?(Hash) && loaded["regions_to_continents"].is_a?(Hash) && loaded["continents_to_continents_to_tiers"].is_a?(Hash)
        Clog.emit("gcp tier map schema invalid, falling back to flat pricing", {path:})
        return {}
      end
      loaded
    rescue SystemCallError, Psych::Exception => e
      Clog.emit("gcp tier map load failed, falling back to flat pricing", Util.exception_to_hash(e, into: {path:}))
      {}
    end
  end
end
