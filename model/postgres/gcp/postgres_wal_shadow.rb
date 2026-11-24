# frozen_string_literal: true

class PostgresWalShadow < Sequel::Model
  module Gcp
    X64_FAMILY = "n2-standard-2xlssd"
    BUCKET_ROLE = "roles/storage.objectViewer"

    def self.default_vm_size(location, source)
      return source.name if source.arch == "arm64"

      family = BillingRate.from_resource_properties("VmVCpu", X64_FAMILY, location.name) ? X64_FAMILY : source.family
      PostgresWalShadow.quarter_of(family, source)
    end

    def self.instance_store?(_location, vm_size)
      Option::GCP_FAMILY_VM_CONFIG.key?(vm_size.family)
    end

    private

    def gcp_boot_image(pg_version, arch)
      location.walshadow_gce_image(pg_version, arch, image_family)
    end

    def gcp_attach_backup_policy_if_needed
      return unless Config.gcp_postgres_iam_access
      return unless (tl = timeline)
      return unless (email = vm.vm_gcp_resource.service_account_email)

      member = "serviceAccount:#{email}"
      bucket = tl.location.location_credential_gcp.storage_client.bucket(tl.ubid, skip_lookup: true)
      policy = bucket.policy(requested_policy_version: 3)
      if (role_binding = policy.bindings.find { it.role == BUCKET_ROLE && it.condition.nil? })
        return if role_binding.members.include?(member)
        role_binding.members << member
      else
        policy.bindings.insert(role: BUCKET_ROLE, members: [member])
      end
      bucket.policy = policy
    end

    # VM destroy deletes the service account, after which GCP keeps a deleted:
    # member on the bucket policy for 60 days.
    def gcp_detach_backup_policy_if_needed
      return unless (tl = timeline)
      return unless (email = vm&.vm_gcp_resource&.service_account_email)
      return unless (bucket = tl.location.location_credential_gcp.storage_client.bucket(tl.ubid))

      member = "serviceAccount:#{email}"
      policy = bucket.policy(requested_policy_version: 3)
      granted = policy.bindings.select { it.role == BUCKET_ROLE && it.members.include?(member) }
      return if granted.empty?

      granted.each { it.members.delete(member) }
      policy.bindings.remove(*granted.select { it.members.empty? })
      bucket.policy = policy
    end

    def gcp_backup_config_hash
      return {} unless (tl = timeline)

      {"backup" => {"archive" => "gs://#{tl.ubid}"}}
    end
  end
end
