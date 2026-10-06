# frozen_string_literal: true

require_relative "../../../model/spec_helper"

RSpec.describe Prog::DnsZone::DnsServerNexus::PrependMethods do # rubocop:disable RSpec/SpecFilePathFormat
  let(:server) { DnsServer.create(name: "ns.example.com") }
  let(:st) { Prog::DnsZone::DnsServerNexus.assemble(server) }
  let(:vm) { create_vm(name: "dns-vm") }

  def add_otlp_destination(location)
    OtelOtlpDestination.create_with_id(location, otlp_data_endpoint: "https://otel.test", otlp_arrow_endpoint: "https://otel.test", logs_endpoint: "https://otel.test", metrics_endpoint: "https://otel.test", auth_audience: "https://otel.test")
  end

  it "starts one metrics worker per DNS VM without preventing configuration" do
    expect(Config).to receive(:dns_otel_otlp_export_enabled).exactly(3).times.and_return(true)
    add_otlp_destination(vm.location)
    other_vm = create_vm(name: "dns-vm-2")
    server.add_vm(vm)
    server.add_vm(other_vm)
    create_vm(name: "unattached")

    2.times { expect { Prog::DnsZone::DnsServerNexus.new(st.reload).wait }.to nap(60 * 60) }
    expect(st.children_dataset.all).to contain_exactly(
      have_attributes(prog: "DnsZone::DnsServerVmMetricsNexus", label: "wait_metrics", stack: [{"subject_id" => vm.id, "dns_server_id" => server.id}]),
      have_attributes(prog: "DnsZone::DnsServerVmMetricsNexus", label: "wait_metrics", stack: [{"subject_id" => other_vm.id, "dns_server_id" => server.id}]),
    )

    server.incr_configure
    expect { Prog::DnsZone::DnsServerNexus.new(st.reload).wait }.to hop("configure")
    expect(st.children_dataset.count).to eq 2
  end

  it "does not start a metrics worker for a VM without an OTLP destination" do
    expect(Config).to receive(:dns_otel_otlp_export_enabled).and_return(true)
    server.add_vm(vm)
    expect { Prog::DnsZone::DnsServerNexus.new(st).wait }.to nap(60 * 60)
    expect(st.children_dataset).to be_empty
  end

  it "does not start metrics workers when metrics is disabled" do
    expect(Config).to receive(:dns_otel_otlp_export_enabled).and_return(false)
    add_otlp_destination(vm.location)
    server.add_vm(vm)
    expect { Prog::DnsZone::DnsServerNexus.new(st).wait }.to nap(60 * 60)
    expect(st.children_dataset).to be_empty
  end

  it "reaps exited metrics workers" do
    child = st.add_child(prog: "DnsZone::DnsServerVmMetricsNexus", label: "wait_metrics", stack: [{"subject_id" => vm.id, "dns_server_id" => server.id}])
    child.unsynchronized_run
    expect(child.reload.exitval).to eq("msg" => "DNS metrics no longer needed")

    expect { Prog::DnsZone::DnsServerNexus.new(st).wait }.to nap(60 * 60)
    expect(Strand[child.id]).to be_nil
  end

  it "waits for metrics workers to exit before deleting the server strand" do
    child = st.add_child(prog: "DnsZone::DnsServerVmMetricsNexus", label: "wait_metrics", stack: [{"subject_id" => vm.id, "dns_server_id" => server.id}])
    expect(Config).to receive(:dns_otel_otlp_export_enabled).and_return(true)
    server.destroy

    st.unsynchronized_run
    expect(child.reload.exitval).to eq("msg" => "DNS metrics no longer needed")
    expect(Strand[st.id]).not_to be_nil

    st.unsynchronized_run
    expect(Strand.where(id: [st.id, child.id])).to be_empty
  end
end
