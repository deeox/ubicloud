# frozen_string_literal: true

require "json"

# pam_pgjwt wiring for the Vercel integration, mixed into PostgresSetup: the
# pg_hba pam line and the validator config files.
class PostgresSetup
  # pam_pgjwt provider config (TOML), read in-process by pam_pgjwt.so.
  PAMJWT_CONFIG_PATH = "/etc/security/pam_pgjwt.toml"

  # PostgreSQL's default PAM service, so hba pam lines need no pamservice=.
  PAM_SERVICE_PATH = "/etc/pam.d/postgresql"
  PAM_SERVICE_CONTENT = <<~PAM
    auth    requisite pam_pgjwt.so user=postgres #{PAMJWT_CONFIG_PATH}
    account required  pam_pgjwt.so
  PAM

  # The hba line matches a +group, so it is fixed regardless of which roles
  # are enrolled in chpg_jwt.
  JWT_HBA_GROUP = "+chpg_jwt"

  module VercelConfig
    # The hba pam line ships with the pam_pgjwt config, open to any address so
    # TLS and the JWT decide identity.
    def vercel_hba_entries(configure_hash)
      return "" unless configure_hash["pamjwt_config"]
      "hostssl all             #{JWT_HBA_GROUP.ljust(15)} all                     pam"
    end

    # 0644 so the user=postgres pam_pgjwt module can read. configure runs on
    # every server, so only remove on a box that was vercel: the toml is our
    # exclusive path, so its presence marks that and gates removing both files.
    # An untagged box that was never vercel has no toml and is left untouched.
    def write_vercel_config_files(configure_hash)
      if (pamjwt_config = configure_hash["pamjwt_config"])
        safe_write_to_file(PAMJWT_CONFIG_PATH, pamjwt_toml(pamjwt_config), perm: 0o644)
        safe_write_to_file(PAM_SERVICE_PATH, PAM_SERVICE_CONTENT, perm: 0o644)
      elsif File.exist?(PAMJWT_CONFIG_PATH)
        File.delete(PAMJWT_CONFIG_PATH)
        File.delete(PAM_SERVICE_PATH) if File.exist?(PAM_SERVICE_PATH)
      end
    end

    private

    # One [[providers]] table per validator, in the order pam_pgjwt expects.
    def pamjwt_toml(providers)
      providers.map { |p|
        ["[[providers]]", *p.map { |k, v| "#{k} = #{pamjwt_toml_value(v)}" }].join("\n")
      }.join("\n\n") + "\n"
    end

    # JSON string escaping matches TOML basic strings, and a JSON string array
    # is a valid TOML array.
    def pamjwt_toml_value(value)
      JSON.generate(value)
    end
  end

  include VercelConfig
end
