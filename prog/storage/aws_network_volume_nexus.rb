# frozen_string_literal: true

class Prog::Storage::AwsNetworkVolumeNexus < Prog::Base
  subject_is :network_volume
  semaphore :destroy

  # A volume must share its instance's zone, and capacity retries move the
  # instance between zones until it launches, so creation waits for it.
  label def start
    nap 2 unless vm.aws_instance
    hop_create
  end

  label def create
    unless network_volume.provider_id
      limits = network_volume.limits
      config = network_volume.config
      params = {
        availability_zone: vm.location.name + vm.user_nic.nic_aws_resource.subnet_az,
        size: network_volume.size_gib,
        encrypted: true,
        # The volume ubid is EC2's creation idempotency token: a retried label
        # reuses the volume created by the first attempt.
        client_token: network_volume.ubid.to_s,
        tag_specifications: Util.aws_tag_specifications("volume", vm.name),
        volume_type: network_volume.volume_type,
        iops: config.provisioned_iops || limits.default_iops,
      }
      params[:throughput] = config.provisioned_throughput_mibps || limits.default_throughput_mibps if limits.throughput_mibps
      network_volume.update(provider_id: client.create_volume(params).volume_id)
    end

    hop_attach
  end

  label def attach
    volume = client.describe_volumes(volume_ids: [network_volume.provider_id]).volumes.first
    if volume.state == "in-use"
      network_volume.holds_every_acknowledged_write? ? hop_wait_consistent : hop_wait_inconsistent
    end

    if volume.state == "available"
      begin
        client.attach_volume(device: device_name, instance_id: vm.aws_instance.instance_id, volume_id: network_volume.provider_id)
      rescue Aws::EC2::Errors::VolumeInUse, Aws::EC2::Errors::IncorrectState
        # A retried attach can race an in-flight attach.
      end
    end

    nap 2
  end

  # The volume alone holds every write the guest was told is durable, so the volume
  # can be reattached to another VM without losing data.
  label def wait_consistent
    nap 30
  end

  # The volume may lack writes the guest was told are durable, so the volume must not
  # be reattached elsewhere.
  label def wait_inconsistent
    nap 30
  end

  label def destroy
    # The attachment references this volume without a cascade, so destruction
    # must wait for Vm to remove the attachment.
    nap 5 if attachment

    decr_destroy
    if network_volume.provider_id
      begin
        client.delete_volume(volume_id: network_volume.provider_id)
      rescue Aws::EC2::Errors::VolumeInUse
        # Nap while instance termination detaches the volume asynchronously.
        nap 5
      rescue Aws::EC2::Errors::InvalidVolumeNotFound
        # Already gone.
      end
    end

    network_volume.destroy
    pop "network volume destroyed"
  end

  private

  def attachment
    @attachment ||= VmStorageVolume.first(network_volume_id: network_volume.id)
  end

  def vm = attachment.vm

  def client = network_volume.location.location_credential_aws.client

  # Data disks on Linux HVM EC2 instances use /dev/sdf to /dev/sdz, then the
  # two-letter names starting at /dev/xvdbb (the first name EC2 recommends
  # for EBS data volumes).
  TWO_LETTER_DEVICE_NAMES = [*("bb".."bz"), *("ca".."cz")].map { "/dev/xvd#{it}" }.freeze

  def device_name
    index = attachment.disk_index
    (index <= 20) ? "/dev/sd#{("f".ord + index).chr}" : TWO_LETTER_DEVICE_NAMES.fetch(index - 21)
  end
end
