# frozen_string_literal: true

RSpec.describe Validation::VpcEndpoint do
  describe "#validate_aws_vpc_endpoint_service_name" do
    it "returns the producer region of a valid name" do
      expect(described_class.validate_aws_vpc_endpoint_service_name("com.amazonaws.vpce.eu-west-1.vpce-svc-0123456789abcdef0")).to eq "eu-west-1"
      expect(described_class.validate_aws_vpc_endpoint_service_name("com.amazonaws.vpce.us-gov-west-1.vpce-svc-0123456789abcdef0")).to eq "us-gov-west-1"
    end

    it "rejects anything else" do
      [
        "",
        "vpce-svc-0123456789abcdef0",
        "com.amazonaws.vpce.eu-west-1.vpce-svc-0123",
        "com.amazonaws.eu-west-1.s3",
        "COM.amazonaws.vpce.eu-west-1.vpce-svc-0123456789abcdef0",
      ].each do |name|
        expect { described_class.validate_aws_vpc_endpoint_service_name(name) }.to raise_error(Validation::ValidationFailed) { expect(it.details.keys).to eq [:service_name] }
      end
    end
  end

  describe "#validate_gcp_service_attachment" do
    it "returns the region of a valid service attachment, with or without the API prefix" do
      expect(described_class.validate_gcp_service_attachment("projects/chc-cell/regions/us-east1/serviceAttachments/chc-cell1")).to eq "us-east1"
      expect(described_class.validate_gcp_service_attachment("https://www.googleapis.com/compute/v1/projects/chc-cell/regions/europe-west3/serviceAttachments/a")).to eq "europe-west3"
    end

    it "rejects anything else" do
      [
        "",
        "com.amazonaws.vpce.eu-west-1.vpce-svc-0123456789abcdef0",
        "projects/chc-cell/serviceAttachments/chc-cell1",
        "projects/chc-cell/regions/us-east1/serviceAttachments/Bad_Name",
        "projects/x/regions/us-east1/serviceAttachments/a",
      ].each do |name|
        expect { described_class.validate_gcp_service_attachment(name) }.to raise_error(Validation::ValidationFailed) { expect(it.details.keys).to eq [:service_name] }
      end
    end
  end

  describe "#validate_postgres_private_dns_zone" do
    let(:allowed) { ["clickhouse.cloud", "clickhouse-dev.com"] }

    it "normalizes a valid zone" do
      expect(described_class.validate_postgres_private_dns_zone(" VPCE.ClickHouse.cloud. ", allowed, ["db.example.net"])).to eq "vpce.clickhouse.cloud"
    end

    it "rejects malformed zones" do
      ["example", "-bad.clickhouse.cloud", "a..b", "#{"a" * 63}.#{"b" * 63}.#{"c" * 63}.#{"d" * 63}.com", "a_b.clickhouse.cloud"].each do |zone|
        expect { described_class.validate_postgres_private_dns_zone(zone, allowed, []) }.to raise_error(Validation::ValidationFailed) { expect(it.details).to eq({private_dns_zone: "Must be a domain name with at least two labels"}) }
      end
    end

    it "accepts only strict subdomains of an allowed domain" do
      ["clickhouse.cloud", "vpce.example.com", "notclickhouse.cloud", "clickhouse.cloud.example.com"].each do |zone|
        expect { described_class.validate_postgres_private_dns_zone(zone, allowed, []) }.to raise_error(Validation::ValidationFailed) { expect(it.details).to eq({private_dns_zone: "Must be a subdomain of one of: clickhouse.cloud, clickhouse-dev.com"}) }
      end
      expect(described_class.validate_postgres_private_dns_zone("us-east1.p.gcp.clickhouse-dev.com", allowed, [])).to eq "us-east1.p.gcp.clickhouse-dev.com"
    end

    it "rejects a zone that contains or falls under a protected domain" do
      ["clickhouse.cloud", "db.clickhouse.cloud", "private.db.clickhouse.cloud"].each do |zone|
        expect { described_class.validate_postgres_private_dns_zone(zone, ["cloud"], ["db.clickhouse.cloud"]) }.to raise_error(Validation::ValidationFailed) { expect(it.details).to eq({private_dns_zone: "Would shadow the database hostname domain db.clickhouse.cloud inside the VPC"}) }
      end
      expect(described_class.validate_postgres_private_dns_zone("vpce.clickhouse.cloud", allowed, ["db.clickhouse.cloud"])).to eq "vpce.clickhouse.cloud"
    end
  end

  describe "#validate_postgres_private_dns_records" do
    let(:zone) { "vpce.example.com" }

    def error_for(records)
      described_class.validate_postgres_private_dns_records(records, zone)
      fail "expected a validation failure"
    rescue Validation::ValidationFailed => e
      e.details[:dns_records]
    end

    it "normalizes valid records at any depth under the zone" do
      expect(described_class.validate_postgres_private_dns_records(["A.vpce.example.com.", "01.b.vpce.example.com"], zone)).to eq ["a.vpce.example.com", "01.b.vpce.example.com"]
    end

    it "requires at least one and at most the cap" do
      expect(error_for(nil)).to eq "At least one DNS record is required when a private DNS zone is set"
      expect(error_for([])).to eq "At least one DNS record is required when a private DNS zone is set"
      expect(error_for((1..101).map { "r#{it}.vpce.example.com" })).to eq "At most 100 DNS records per endpoint"
    end

    it "rejects malformed names, names outside the zone, the apex and repeats" do
      expect(error_for(["bad_.vpce.example.com"])).to eq "Not a valid DNS name: bad_.vpce.example.com"
      expect(error_for(["a.other.example.com", "vpce.example.com"])).to eq "Each record must be a fully qualified name under vpce.example.com: a.other.example.com, vpce.example.com"
      expect(error_for(["a.vpce.example.com", "A.vpce.example.com"])).to eq "Each record can be listed once: a.vpce.example.com"
    end
  end
end
