# frozen_string_literal: true

class PostgresWalShadow < Sequel::Model
  module Metal
    private

    def metal_boot_image(pg_version, arch)
      fail "walshadow is not supported for metal-hosted PostgreSQL resources"
    end
  end
end
