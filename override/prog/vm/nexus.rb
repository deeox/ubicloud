# frozen_string_literal: true

class Prog::Vm::Nexus
  module PrependClassMethods
    # super creates the attachment with a fixed attribute list, so link the
    # volume after it returns.
    def create_storage_volume(vm, volume, disk_index)
      return super unless (volume_type = volume[:network_volume_type])

      location = vm.location
      # Only AWS and GCP offer network volume types, which settles the side
      # table below.
      unless NetworkStorage.volume_types(location).include?(volume_type)
        fail Validation::ValidationFailed.new({storage_volumes: "Network volume type #{volume_type} is not available in #{location.display_name}"})
      end

      DB.ignore_duplicate_queries do
        network_volume = NetworkVolume.create(
          location_id: location.id, size_gib: volume[:size_gib],
          storage_configuration_id: volume[:storage_configuration_id], storage_configuration_volume: volume[:storage_configuration_volume],
        )
        (location.aws? ? AwsVolume : GcpVolume).create_with_id(
          network_volume,
          volume_type:,
          provisioned_iops: volume[:provisioned_iops],
          provisioned_throughput_mibps: volume[:provisioned_throughput_mibps],
        )
        # The volume strand needs the attachment to find its VM.
        super.tap do
          it.update(network_volume_id: network_volume.id)
          Prog::Storage::NetworkVolumeNexus.assemble(network_volume.id)
        end
      end
    end
  end
end
