# frozen_string_literal: true

# A VM and what is needed to open a cloud-native session on it: the instance
# id for SSM on AWS, and the instance name, project and zone for gcloud on GCP.
# Takes the VM's location in options[:location].
class Opsapi::Serializers::Vm < Serializers::Base
  def self.serialize_internal(vm, options = {})
    location = options.fetch(:location)
    base = {
      ubid: vm.ubid,
      name: vm.name,
      size: vm.display_size,
      arch: vm.arch,
      family: vm.family,
      vcpus: vm.vcpus,
      memory_gib: vm.memory_gib,
      storage_size_gib: vm.vm_storage_volumes.reject(&:boot).sum(&:size_gib),
    }

    if location.aws?
      base[:instance_id] = vm.aws_instance&.instance_id
    elsif location.gcp?
      az = vm.vm_gcp_resource&.location_az
      base[:instance_name] = vm.name
      base[:project] = location.location_credential_gcp.project_id
      base[:zone] = az && "#{location.name.delete_prefix("gcp-")}-#{az.az}"
    end

    base
  end
end
