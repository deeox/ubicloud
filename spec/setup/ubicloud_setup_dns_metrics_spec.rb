# frozen_string_literal: true

require_relative "../model/spec_helper"
require_relative "../../setup"

RSpec.describe UbicloudSetup do
  let(:project) { Project.create(name: "dns-metrics-test") }
  let(:vm) { create_vm(project_id: project.id, name: "dns-vm") }
  let(:location) { vm.location }
  let(:dns_server) { DnsServer.create(name: "cell.pg.example.com") }
  let(:root) { Prog::DnsZone::DnsServerNexus.new(Prog::DnsZone::DnsServerNexus.assemble(dns_server)) }
  let(:location_config) {
    UbicloudSetup::LocationConfig.new(account_name: location.ui_name, name: location.display_name, region: location.name, dns_suffix: "cell")
  }

  before do
    allow(Config).to receive_messages(dns_service_project_id: project.id, dns_otel_otlp_export_enabled: true, postgres_service_hostname: "pg.example.com")
    dns_server.add_vm(vm)
    OtelOtlpDestination.create_with_id(location, otlp_data_endpoint: "https://otel.test", otlp_arrow_endpoint: "https://otel.test", logs_endpoint: "https://otel.test", metrics_endpoint: "https://otel.test", auth_audience: "https://otel.test")
  end

  it "provisions a missing VM despite the surviving VM's metrics worker" do
    expect { root.wait }.to nap(60 * 60)
    expect(root.strand.children_dataset.select_map(:prog)).to eq ["DnsZone::DnsServerVmMetricsNexus"]

    expect {
      described_class.setup_dns_for_location(project.id, location_config, vm_size: "standard-2", boot_image: "ubuntu-noble")
    }.to change { Vm.count }.by(1)

    provisioner = Strand.where(prog: "DnsZone::SetupDnsServerVm", label: "start").first
    expect(provisioner.stack.first.fetch("dns_server_id")).to eq dns_server.id
    expect(provisioner.stack.first.fetch("subject_id")).not_to eq vm.id
    expect(Vm[provisioner.stack.first.fetch("subject_id")].location_id).to eq location.id

    expect {
      described_class.setup_dns_for_location(project.id, location_config, vm_size: "standard-2", boot_image: "ubuntu-noble")
    }.not_to change { Vm.count }
  end
end
