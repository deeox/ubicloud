# frozen_string_literal: true

class Clover
  # arrays hold scalars or tables, e.g. order_by and tee; TOML has no null
  def validate_wal_shadow_scalars!(hash)
    hash.each_value { validate_wal_shadow_value!(it, array_ok: true) }
  end

  def validate_wal_shadow_value!(value, array_ok:)
    case value
    when Hash
      validate_wal_shadow_scalars!(value)
    when Array
      fail_wal_shadow_value unless array_ok
      value.each { validate_wal_shadow_value!(it, array_ok: false) }
    when String, Integer, Float, true, false
      nil
    else
      fail_wal_shadow_value
    end
  end

  def fail_wal_shadow_value
    fail CloverError.new(400, "InvalidRequest", "walshadow config values must be strings, numbers, booleans, or arrays of them or of tables")
  end

  def fail_ch_config(problem)
    fail CloverError.new(400, "InvalidRequest", "walshadow [ch] #{problem}")
  end

  # deep-merge into the API config, persist, and signal the strand to reconcile
  def apply_wal_shadow_config(ws, config)
    validate_wal_shadow_scalars!(config)
    fail_ch_config("must be a config section") if config.key?("ch") && !config["ch"].is_a?(Hash)
    DB.transaction do
      ws.merge_api_config!(config)
      ws.incr_update_config
      audit_log(ws, "update_config", @pg)
    end
  end
end
