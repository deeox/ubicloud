# frozen_string_literal: true

class PostgresWalShadow < Sequel::Model
  module Gcp
    private

    def gcp_boot_image(pg_version, arch)
      location.walshadow_gce_image(pg_version, arch, image_family)
    end
  end
end
