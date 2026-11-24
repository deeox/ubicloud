# frozen_string_literal: true

class PostgresWalShadow < Sequel::Model
  module Aws
    def self.default_vm_size(location, source)
      family = source.family
      local = "#{family}d"
      if Option::VmSizes.any? { it.family == local && it.arch == source.arch } &&
          BillingRate.from_resource_properties("VmVCpu", local, location.name)
        family = local
      end
      PostgresWalShadow.quarter_of(family, source)
    end

    def self.instance_store?(_location, vm_size)
      !Option::AWS_INSTANCE_TYPES.dig(vm_size.name, "local_disks").nil?
    end

    private

    def aws_boot_image(pg_version, arch)
      location.walshadow_aws_ami(pg_version, arch, image_family)
    end

    def aws_attach_backup_policy_if_needed
      return unless Config.aws_postgres_iam_access
      return unless (tl = timeline)
      return unless (role_name = vm.aws_instance&.iam_role)

      tl.location.location_credential_aws.iam_client.attach_role_policy(role_name:, policy_arn: tl.aws_s3_policy_arn)
    end

    # The role goes with the VM.
    def aws_detach_backup_policy_if_needed
    end

    def aws_backup_config_hash
      return {} unless (tl = timeline)

      {"backup" => {
        "archive" => "s3://#{tl.ubid}",
        "region" => tl.location.name,
        "endpoint" => tl.blob_storage_endpoint,
        "force_path_style" => true,
      }}
    end
  end
end
