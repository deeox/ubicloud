# frozen_string_literal: true

class PostgresWalShadow < Sequel::Model
  module Aws
    private

    def aws_boot_image(pg_version, arch)
      location.walshadow_aws_ami(pg_version, arch, image_family)
    end
  end
end
