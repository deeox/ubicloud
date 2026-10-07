# frozen_string_literal: true

# Provider volume deletion must outlive the VM attachment, so each volume has a
# state machine of its own, chosen by provider.
class Prog::Storage::NetworkVolumeNexus
  def self.assemble(network_volume_id)
    unless (network_volume = NetworkVolume[network_volume_id])
      fail "No existing network volume"
    end

    prog = case (provider = network_volume.location.provider_dispatcher_group_name)
    when "aws" then "Storage::AwsNetworkVolumeNexus"
    when "gcp" then "Storage::GcpNetworkVolumeNexus"
    else fail "No network volumes on #{provider}"
    end

    Strand.create_with_id(network_volume, prog:, label: "start")
  end
end
