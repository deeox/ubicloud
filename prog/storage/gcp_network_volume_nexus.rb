# frozen_string_literal: true

class Prog::Storage::GcpNetworkVolumeNexus < Prog::Base
  include GcpLro

  subject_is :network_volume
  semaphore :destroy
  # GCE requires a zone to delete a disk after its attachment is gone.
  # Keep the zone in the strand frame, which outlives the attachment.
  frame_accessor :gcp_zone_name

  # A volume must share its instance's zone, and capacity retries move the
  # instance between zones until it runs, which allocated_at records.
  label def start
    nap 2 unless vm.allocated_at
    hop_create
  end

  label def create
    hop_attach if network_volume.provider_id

    limits = network_volume.limits
    config = network_volume.config
    zone = gcp_zone
    disk = Google::Cloud::Compute::V1::Disk.new(
      name: gcp_disk_name,
      size_gb: network_volume.size_gib,
      type: "zones/#{zone}/diskTypes/#{network_volume.volume_type}",
      provisioned_iops: config.provisioned_iops || limits.default_iops,
      provisioned_throughput: config.provisioned_throughput_mibps || limits.default_throughput_mibps,
    )
    self.gcp_zone_name = zone
    begin
      op = credential.disks_client.insert(project: gcp_project_id, zone:, disk_resource: disk)
    rescue Google::Cloud::AlreadyExistsError
      # A retried label reuses the disk created by the first attempt: its name
      # is derived from the VM name and disk index.
      network_volume.update(provider_id: gcp_disk_name)
      hop_attach
    end
    # Record the disk only once GCE has accepted it, so a failed insert retries
    # here rather than attaching a disk that does not exist.
    network_volume.update(provider_id: gcp_disk_name)
    save_gcp_op("create_disk", op_name: op.name, scope: "zone", scope_value: zone)
    hop_wait_create_op
  end

  label def wait_create_op
    poll_and_clear_gcp_op("create_disk") do |op|
      raise "GCE disk creation failed: #{op_error_message(op)}"
    end
    hop_attach
  end

  label def attach
    disk = credential.disks_client.get(project: gcp_project_id, zone: gcp_zone, disk: network_volume.provider_id)
    if disk.users.any?
      network_volume.holds_every_acknowledged_write? ? hop_wait_consistent : hop_wait_inconsistent
    end

    # The guest sees this as /dev/disk/by-id/google-<disk name>. jolt takes
    # the device name as the member's identity, so it names the disk itself,
    # not its slot, and a swapped disk is caught.
    attached = Google::Cloud::Compute::V1::AttachedDisk.new(
      auto_delete: false,
      device_name: network_volume.provider_id,
      source: disk.self_link,
    )
    credential.compute_client.attach_disk(project: gcp_project_id, zone: gcp_zone, instance: vm.name, attached_disk_resource: attached)
    nap 2
  end

  # The volume alone holds every write the guest was told is durable, so it
  # can be reattached to another VM without losing data.
  label def wait_consistent
    nap 30
  end

  # The volume may lack writes the guest was told are durable, so it must not
  # be reattached elsewhere.
  label def wait_inconsistent
    nap 30
  end

  label def destroy
    # The attachment references this volume without a cascade, so destruction
    # must wait for Vm to remove the attachment.
    nap 5 if attachment

    decr_destroy
    finish_destroy unless network_volume.provider_id

    begin
      disk = credential.disks_client.get(project: gcp_project_id, zone: gcp_zone, disk: network_volume.provider_id)
      # Nap while instance termination detaches the disk asynchronously.
      nap 5 if disk.users.any?

      op = credential.disks_client.delete(project: gcp_project_id, zone: gcp_zone, disk: network_volume.provider_id)
      save_gcp_op("delete_disk", op_name: op.name, scope: "zone", scope_value: gcp_zone)
      hop_wait_delete_op
    rescue Google::Cloud::NotFoundError
      # Already gone.
      finish_destroy
    end
  end

  label def wait_delete_op
    poll_and_clear_gcp_op("delete_disk") do |op|
      raise "GCE disk deletion failed: #{op_error_message(op)}"
    end
    finish_destroy
  end

  private

  def finish_destroy
    network_volume.destroy
    pop "network volume destroyed"
  end

  def attachment
    @attachment ||= VmStorageVolume.first(network_volume_id: network_volume.id)
  end

  def vm = attachment.vm

  def credential = network_volume.location.location_credential_gcp

  def gcp_project_id = credential.project_id

  def gcp_zone
    gcp_zone_name || "#{vm.location.name.delete_prefix("gcp-")}-#{vm.vm_gcp_resource.location_az.az}"
  end

  # The VM name and disk index give GCE create retries the same disk name.
  def gcp_disk_name = "#{vm.name}-#{attachment.disk_index}"
end
