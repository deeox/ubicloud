# frozen_string_literal: true

require_relative "../model/spec_helper"

RSpec.describe DnsZoneNsRecords do
  let(:location) { Location[Location::HETZNER_FSN1_ID] }
  let(:zone_name) { "cell.pg.example.com" }
  let(:dns_zone) { DnsZone.create(name: zone_name, project_id: Project.create(name: "dns").id) }
  let(:dns_server) { DnsServer.create(name: zone_name) }
  let(:vms) { [create_vm(name: "dns-1"), create_vm(name: "dns-2")] }

  def live_records
    described_class.live_a_records(dns_zone, ["ns.#{zone_name}.", "#{zone_name}."]).map { [it.name, it.data] }.sort
  end

  def refresh_count
    Semaphore.where(strand_id: dns_zone.id, name: "refresh_dns_servers").count
  end

  before do
    allow(Config).to receive(:postgres_service_hostname).and_return("pg.example.com")
    location.update(dns_suffix: "cell")
    Strand.create_with_id(dns_zone.id, prog: "DnsZone::DnsZoneNexus", label: "wait")
    dns_zone.add_dns_server(dns_server)
    vms.zip(["44.0.0.2/32", "52.0.0.1/32"]).each do |vm, ip|
      dns_server.add_vm(vm)
      AssignedVmAddress.create(dst_vm_id: vm.id, ip:)
    end
  end

  it "adds A records for ns.<zone> and <zone> on migrate, once" do
    result = described_class.run(location.name, :migrate)

    expected = [
      ["ns.#{zone_name}.", "44.0.0.2"], ["ns.#{zone_name}.", "52.0.0.1"],
      ["#{zone_name}.", "44.0.0.2"], ["#{zone_name}.", "52.0.0.1"],
    ]
    expect(result).to eq(zone: zone_name, action: "migrate", changed: expected)
    expect(live_records).to eq expected.sort
    expect(dns_zone.records_dataset.where(type: "A").select_map(:ttl).uniq).to eq [3600]
    expect(refresh_count).to eq 1

    expect(described_class.run(location, "migrate")[:changed]).to eq []
    expect(refresh_count).to eq 1
  end

  it "adds only the missing records when a DNS server IP changed" do
    described_class.run(location.name, :migrate)
    AssignedVmAddress.where(dst_vm_id: vms.last.id).update(ip: "52.0.0.9/32")

    expect(described_class.run(location.name, :migrate)[:changed]).to eq [
      ["ns.#{zone_name}.", "52.0.0.9"], ["#{zone_name}.", "52.0.0.9"],
    ]
  end

  it "tombstones every live A record at both names on rollback, once" do
    described_class.run(location.name, :migrate)
    dns_zone.add_record(name: "pg1.#{zone_name}.", type: "A", ttl: 600, data: "10.0.0.1")
    Semaphore.where(strand_id: dns_zone.id).destroy

    result = described_class.run(location.ubid, :rollback)

    removed = [
      ["#{zone_name}.", "44.0.0.2"], ["#{zone_name}.", "52.0.0.1"],
      ["ns.#{zone_name}.", "44.0.0.2"], ["ns.#{zone_name}.", "52.0.0.1"],
    ]
    expect(result[:changed].sort).to eq removed
    expect(live_records).to eq []
    expect(dns_zone.records_dataset.where(tombstoned: true).select_map([:name, :data]).sort).to eq removed
    expect(dns_zone.records_dataset.where(name: "pg1.#{zone_name}.", tombstoned: false).count).to eq 1
    expect(refresh_count).to eq 1

    expect(described_class.run(location.ubid, :rollback)[:changed]).to eq []
    expect(refresh_count).to eq 1

    expect(described_class.run(location.ubid, :migrate)[:changed].count).to eq 4
    expect(live_records.count).to eq 4
  end

  it "rejects an unknown action" do
    expect { described_class.run(location.name, :apply) }.to raise_error(ArgumentError, "action must be :migrate or :rollback")
  end

  it "fails when no location matches" do
    expect { described_class.run("nowhere", :migrate) }.to raise_error(RuntimeError, "Expected one location with a dns_suffix matching nowhere, found []")
  end

  it "fails when the location has no dns_suffix" do
    location.update(dns_suffix: "")
    expect { described_class.run(location, :migrate) }.to raise_error(RuntimeError, "Location #{location.ubid} has no dns_suffix")
  end

  it "fails when the zone does not exist" do
    location.update(dns_suffix: "other")
    expect { described_class.run(location.name, :migrate) }.to raise_error(RuntimeError, "Expected one DnsZone named other.pg.example.com, found 0")
  end

  it "fails on migrate when no DNS server VM has a public IPv4 address" do
    AssignedVmAddress.where(dst_vm_id: vms.map(&:id)).destroy
    expect { described_class.run(location.name, :migrate) }.to raise_error(RuntimeError, "DnsZone #{zone_name} has no DNS server VMs with a public IPv4 address")
    expect(dns_zone.records_dataset.count).to eq 0
  end
end
