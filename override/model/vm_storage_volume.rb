# frozen_string_literal: true

class VmStorageVolume
  many_to_one :network_volume

  # Vm destroys attachments through Sequel on every provider. The volume's
  # strand handles deletion because it can race asynchronous detach.
  def before_destroy
    Semaphore.incr(network_volume_id, "destroy") if network_volume_id
    super
  end

  module PrependMethods
    private

    # EBS by-id names omit the volume ID's dash and survive NVMe reordering.
    def aws_device_path
      return super unless (provider_id = network_volume&.provider_id)

      "/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_#{provider_id.sub("-", "")}"
    end

    # Explicit device names expose non-boot disks as persistent-disk-<index>.
    def gcp_device_path
      return super unless network_volume_id

      "/dev/disk/by-id/google-persistent-disk-#{disk_index}"
    end
  end
end
