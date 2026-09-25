# frozen_string_literal: true

class Vm
  def network_volumes
    NetworkVolume
      .join(:vm_storage_volume, network_volume_id: :id)
      .where(Sequel[:vm_storage_volume][:vm_id] => id)
      .order(Sequel[:vm_storage_volume][:disk_index])
      .select_all(:network_volume)
      .all
  end
end
