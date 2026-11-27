# frozen_string_literal: true

class Opsapi::Serializers::PostgresWalShadow < Serializers::Base
  def self.serialize_internal(wal_shadow, options = {})
    {
      ubid: wal_shadow.ubid,
      strand_label: wal_shadow.strand.label,
      image_family: wal_shadow.image_family,
      vm: Opsapi::Serializers::Vm.serialize(wal_shadow.vm, options),
    }
  end
end
