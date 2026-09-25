# frozen_string_literal: true

class NetworkVolume
  plugin SemaphoreMethods, :destroy

  one_to_one :strand, key: :id

  module PrependMethods
    # The nexus reaches wait only after the provider confirms attachment.
    def attached?
      strand.label == "wait"
    end
  end
end
