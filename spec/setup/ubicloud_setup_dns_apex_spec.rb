# frozen_string_literal: true

require_relative "../model/spec_helper"
require_relative "../../setup"
require "json_schema"

RSpec.describe UbicloudSetup do
  let(:project) { Project.create(name: "dns-apex-setup") }
  let(:location) { Location[Location::HETZNER_FSN1_ID] }
  let(:dns_server) { DnsServer.create(name: "cell.pg.example.com") }

  def dns_zone
    DnsZone.first(name: "cell.pg.example.com")
  end

  def location_config(**)
    UbicloudSetup::LocationConfig.new(account_name: location.ui_name, name: location.display_name, region: location.name, dns_suffix: "cell", **)
  end

  def setup_dns(config)
    described_class.setup_dns_for_location(project.id, config, vm_size: "standard-2", boot_image: "ubuntu-noble")
  end

  def rectify_requests
    Semaphore.where(strand_id: dns_zone.id, name: "rectify_apex").count
  end

  before do
    allow(Config).to receive_messages(dns_service_project_id: project.id, postgres_service_hostname: "pg.example.com")
    Prog::DnsZone::DnsServerNexus.assemble(dns_server)
    2.times { dns_server.add_vm(create_vm(project_id: project.id, name: "dns-vm-#{it}")) }
  end

  it "does nothing to the zone apex when the keys are not configured" do
    setup_dns(location_config)
    expect(dns_zone).to have_attributes(apex_nameservers: nil, soa_email: nil)
    expect(rectify_requests).to eq 0

    expect { setup_dns(location_config) }.not_to change { [dns_zone.values, Strand[dns_zone.id].schedule] }
    expect(rectify_requests).to eq 0
  end

  it "stores the configured apex and requests a rectify only when it changes" do
    config = location_config(dns_nameservers: ["ns1-cell.example.com", "ns2-cell.example.com"], dns_soa_email: "hostmaster@example.com")
    setup_dns(config)
    expect(dns_zone).to have_attributes(apex_nameservers: ["ns1-cell.example.com", "ns2-cell.example.com"], soa_email: "hostmaster@example.com")
    expect(rectify_requests).to eq 1

    setup_dns(config)
    expect(rectify_requests).to eq 1

    setup_dns(location_config(dns_nameservers: ["ns1-cell.example.com"], dns_soa_email: "hostmaster@example.com"))
    expect(dns_zone).to have_attributes(apex_nameservers: ["ns1-cell.example.com"], soa_email: "hostmaster@example.com")
    expect(rectify_requests).to eq 2
  end

  it "reverts to the default apex when the keys are removed" do
    setup_dns(location_config(dns_nameservers: ["ns1-cell.example.com"], dns_soa_email: "hostmaster@example.com"))
    setup_dns(location_config)
    expect(dns_zone).to have_attributes(apex_nameservers: nil, soa_email: nil)
    expect(rectify_requests).to eq 2

    setup_dns(location_config)
    expect(rectify_requests).to eq 2
  end

  it "rejects invalid apex values" do
    expect { setup_dns(location_config(dns_nameservers: ["not a hostname"])) }.to raise_error Sequel::ValidationFailed
    expect(dns_zone).to be_nil
  end

  describe "setup_config.schema.json" do
    let(:schema) {
      schema = JsonSchema.parse!(JSON.parse(File.read(File.expand_path("../../setup_config.schema.json", __dir__))))
      schema.expand_references!
      schema
    }

    def setup_config(**location)
      {
        "enabled" => true,
        "cleanup_default_locations" => false,
        "email" => "admin@example.com",
        "password" => "secret-password",
        "project_name" => "pg",
        "project_uuid" => "8c1c1e9e-5b0e-4d6b-9a52-0d0f5a7b7c11",
        "locations" => [{"account_name" => "acct", "name" => "loc", "region" => "us-west-2", "role" => "arn:aws:iam::123456789012:role/ubicloud", "dns_suffix" => "c0", **location}],
      }
    end

    it "accepts the apex keys on a location" do
      valid, errors = schema.validate(setup_config("dns_nameservers" => ["ns1-c0.example.com.", "ns2-c0.example.com."], "dns_soa_email" => "hostmaster@example.com"))
      expect(errors).to be_empty
      expect(valid).to be true
    end

    it "accepts a location without the apex keys" do
      valid, errors = schema.validate(setup_config)
      expect(errors).to be_empty
      expect(valid).to be true
    end

    it "rejects nameserver lists the dns_zone check constraints would reject" do
      [[], ["localhost"], ["ns1 example.com"], ["-ns1.example.com"], ["ns1.example.com", "ns1.example.com"], [""]].each do
        valid, _ = schema.validate(setup_config("dns_nameservers" => it))
        expect(valid).to be(false), "expected #{it.inspect} to be rejected"
      end
    end

    it "rejects a SOA email the dns_zone check constraint would reject" do
      ["", "hostmaster", "hostmaster@localhost", "host master@example.com", "hostmaster@example.com."].each do
        valid, _ = schema.validate(setup_config("dns_soa_email" => it))
        expect(valid).to be(false), "expected #{it.inspect} to be rejected"
      end
    end
  end
end
