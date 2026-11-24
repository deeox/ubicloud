# frozen_string_literal: true

class PostgresWalShadow < Sequel::Model
  module Metal
    def self.default_vm_size(_location, source)
      PostgresWalShadow.quarter_of(source.family, source)
    end

    def self.instance_store?(_location, vm_size)
      Option::VmFamilies.any? { it.name == vm_size.family }
    end

    private

    def metal_boot_image(pg_version, arch)
      fail "walshadow is not supported for metal-hosted PostgreSQL resources"
    end

    def metal_attach_backup_policy_if_needed
    end

    def metal_detach_backup_policy_if_needed
    end

    def metal_backup_config_hash
      {}
    end
  end
end
