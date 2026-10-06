# frozen_string_literal: true

class Prog::DnsZone::DnsServerNexus
  module PrependMethods
    def before_run
      reap { super } unless dns_server
      super
    end

    def wait
      reap(fallthrough: true)
      start_vm_metrics_workers if Config.dns_otel_otlp_export_enabled
      super
    end

    def start_vm_metrics_workers
      current_vm_ids = strand.children.map { it.stack.first.fetch("subject_id") }
      dns_server.vms.each do |vm|
        next if current_vm_ids.include?(vm.id) || !vm.location.otel_otlp_destination

        bud Prog::DnsZone::DnsServerVmMetricsNexus, {"subject_id" => vm.id, "dns_server_id" => dns_server.id}, :wait_metrics
      end
    end
  end
end
