# frozen_string_literal: true

class NetworkVolume
  plugin SemaphoreMethods, :destroy

  one_to_one :strand, key: :id
  many_to_one :storage_configuration, class: :PostgresStorageConfiguration

  module PrependMethods
    # The nexus reaches these only after the provider confirms attachment.
    ATTACHED_LABELS = %w[wait_consistent wait_inconsistent].freeze

    def attached?
      ATTACHED_LABELS.include?(strand.label)
    end

    # Only no cache or bcache write-through keeps every acknowledged write on
    # the volume; any other cache may hold writes the volume lacks.
    def holds_every_acknowledged_write?
      dat = PostgresStorageConfiguration.data_device_spec(storage_configuration&.configuration)
      dat.nil? || (dat[PostgresStorageConfiguration::JsonField::KIND] == PostgresStorageConfiguration::Kind::BCACHE &&
        dat[PostgresStorageConfiguration::JsonField::PROFILE] == PostgresStorageConfiguration::Profile::WRITETHROUGH)
    end
  end
end
