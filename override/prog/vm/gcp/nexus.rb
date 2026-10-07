# frozen_string_literal: true

class Prog::Vm::Gcp::Nexus
  module PrependMethods
    # Guest setup must not mount disks before their volumes attach.
    def wait_sshable
      nap 2 unless vm.network_volumes.all?(&:attached?)
      super
    end
  end
end
