# frozen_string_literal: true

require_relative "../model/spec_helper"

RSpec.describe PostgresCertificateMode do
  let(:project) { Project.create(name: "postgres-cert-mode") }
  let(:location) { Location[Location::HETZNER_FSN1_ID] }

  # All five conditions must hold, so each test flips exactly one away from the
  # satisfied baseline.
  before do
    allow(Config).to receive_messages(acme_email: "acme@example.com", postgres_service_project_id: project.id, postgres_service_hostname_v3: "pg.example.com")
    allow(location).to receive(:dns_suffix).and_return(nil)
    DnsZone.create(project_id: project.id, name: "pg.example.com")
  end

  def publicly_signed?(**)
    described_class.publicly_signed?(project:, location:, hostname_version: "v3", **)
  end

  it "is true when every condition holds" do
    expect(publicly_signed?).to be true
  end

  it "is false for a non-v3 hostname version" do
    expect(described_class.publicly_signed?(project:, location:, hostname_version: "v2")).to be false
  end

  it "is false without an acme email" do
    allow(Config).to receive(:acme_email).and_return(nil)
    expect(publicly_signed?).to be false
  end

  it "is false when the location has a dns suffix" do
    allow(location).to receive(:dns_suffix).and_return("dev")
    expect(publicly_signed?).to be false
  end

  it "is false when the project overrides the postgres hostname" do
    project.set_ff_postgres_hostname_override("example.com")
    expect(publicly_signed?).to be false
  end

  it "is false when there is no matching dns zone" do
    allow(Config).to receive(:postgres_service_hostname_v3).and_return("absent.example.com")
    expect(publicly_signed?).to be false
  end

  # An existing resource passes its memoized zone so the lookup is not repeated
  # per call; a caller with no resource yet leaves it nil and it is resolved here.
  it "uses a supplied dns_zone instead of looking one up" do
    allow(Config).to receive(:postgres_service_hostname_v3).and_return("absent.example.com")
    expect(DnsZone).not_to receive(:[])
    expect(publicly_signed?(dns_zone: DnsZone.first(name: "pg.example.com"))).to be true
  end
end
