# frozen_string_literal: true

class Opsapi::Serializers::PostgresServer < Serializers::Base
  def self.serialize_internal(server, options = {})
    role = if server.primary?
      "primary"
    elsif options[:representative_is_primary]
      "standby"
    else
      "pitr"
    end

    vm = Opsapi::Serializers::Vm.serialize(server.vm, options)
    strand_changed_at = server.strand.stack.first["last_label_changed_at"]

    {
      ubid: server.ubid,
      role:,
      is_representative: server.is_representative,
      strand_label: server.strand.label,
      strand_changed_at: strand_changed_at && Time.parse(strand_changed_at).getutc.iso8601,
      semaphores: server.semaphores.map(&:name),
      timeline_access: server.timeline_access,
      sync_status: server.synchronization_status,
      version: server.version,
      image_family: server.image_family,
      # needs_recycling? compares the VM's size, so it is unknown without a VM.
      needs_recycling: vm && server.needs_recycling?,
      created_at: server.created_at.getutc.iso8601,
      timeline: {ubid: server.timeline.ubid, latest_backup_started_at: server.timeline.latest_backup_started_at&.getutc&.iso8601},
      vm:,
    }
  end
end
