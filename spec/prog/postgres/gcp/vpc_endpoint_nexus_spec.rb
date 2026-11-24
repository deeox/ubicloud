# frozen_string_literal: true

require_relative "../spec_helper"
require_relative "../../../common/postgres_vpc_endpoint"

RSpec.describe Prog::Postgres::Gcp::VpcEndpointNexus do
  subject(:nx) { described_class.new(st) }

  v1 = Google::Cloud::Compute::V1
  dns_v1 = Google::Apis::DnsV1

  let(:project) { Project.create(name: "test-project") }
  let(:pg) { create_gcp_postgres_resource(project:) }
  let(:gcp_vpc) { pg.private_subnet.gcp_vpc }
  let(:service_name) { "projects/chc-cell/regions/us-east1/serviceAttachments/chc-cell1" }
  let(:zone_name) { "us-east1.p.gcp.clickhouse-dev.com" }
  let(:records) { ["a.us-east1.p.gcp.clickhouse-dev.com", "01.b.us-east1.p.gcp.clickhouse-dev.com"] }
  let(:st) { Prog::Postgres::PostgresVpcEndpointNexus.assemble(pg.id, service_name:, private_dns_zone: zone_name, dns_records: records) }
  let(:ve) { st.subject }
  let(:gcp) { ve.gcp_resource }
  let(:zone) { ve.private_dns_zone }
  let(:subnet) { gcp.gcp_subnet }
  let(:name) { "ubicloud-#{ve.ubid}" }
  let(:network_path) { "projects/test-gcp-project/global/networks/#{gcp_vpc.name}" }

  let(:subnetworks_client) { instance_double(v1::Subnetworks::Rest::Client) }
  let(:addresses_client) { instance_double(v1::Addresses::Rest::Client) }
  let(:forwarding_rules_client) { instance_double(v1::ForwardingRules::Rest::Client) }
  let(:region_ops_client) { instance_double(v1::RegionOperations::Rest::Client) }
  let(:nfp_client) { instance_double(v1::NetworkFirewallPolicies::Rest::Client) }
  let(:dns_client) { instance_double(dns_v1::DnsService) }
  let(:done_op) { v1::Operation.new(status: :DONE) }
  let(:error_op) { v1::Operation.new(status: :DONE, error: v1::Error.new(errors: [v1::Errors.new(code: "BOOM", message: "boom")])) }

  before do
    allow(Google::Auth::ServiceAccountCredentials).to receive(:make_creds).and_return(nil)
    allow(v1::Subnetworks::Rest::Client).to receive(:new).and_return(subnetworks_client)
    allow(v1::Addresses::Rest::Client).to receive(:new).and_return(addresses_client)
    allow(v1::ForwardingRules::Rest::Client).to receive(:new).and_return(forwarding_rules_client)
    allow(v1::RegionOperations::Rest::Client).to receive(:new).and_return(region_ops_client)
    allow(v1::NetworkFirewallPolicies::Rest::Client).to receive(:new).and_return(nfp_client)
    allow(dns_v1::DnsService).to receive(:new).and_return(dns_client)
    allow(dns_client).to receive(:authorization=)
    allow(Clog).to receive(:emit).and_call_original
  end

  def expect_log(message, **details)
    expect(Clog).to receive(:emit).with(message, [ve, {vpc_endpoint: hash_including(details)}]).and_call_original
  end

  def lro(op_name)
    instance_double(Gapic::GenericLRO::Operation, name: op_name)
  end

  def seed_op(key, op_name)
    refresh_frame(nx, new_values: {key => {"name" => op_name, "scope" => "region", "scope_value" => "us-east1"}})
  end

  def semaphore_count(sem)
    Semaphore.where(strand_id: ve.id, name: sem).count
  end

  def forwarding_rule(status, connection_id: 1234)
    Google::Cloud::Compute::V1::ForwardingRule.new(name:, psc_connection_status: status, psc_connection_id: connection_id)
  end

  describe "class methods" do
    it "validates the service attachment and reads its region" do
      expect(described_class.validate_service_name(service_name)).to eq "us-east1"
      expect { described_class.validate_service_name("vpce-svc-0123456789abcdef0") }.to raise_error(Validation::ValidationFailed)
    end

    it "requires the VPC and subnet to exist" do
      pg.private_subnet.strand.update(label: "create_subnet")
      expect { described_class.check_network_ready(pg) }.to raise_error(Validation::ValidationFailed) { expect(it.details[:service_name]).to include("still being provisioned") }
      pg.private_subnet.strand.update(label: "wait")
      expect(described_class.check_network_ready(pg)).to be_nil

      DB[:private_subnet_gcp_vpc].where(private_subnet_id: pg.private_subnet.id).delete
      expect { described_class.check_network_ready(pg.reload) }.to raise_error(Validation::ValidationFailed)
    end

    it "creates the gcp row, with a shared subnet row only for another region" do
      expect(gcp.region).to eq "us-east1"
      expect(subnet.postgres_resource_id).to eq pg.id
      expect(subnet.region).to eq "us-east1"
      expect(subnet.ready).to be false

      sibling = Prog::Postgres::PostgresVpcEndpointNexus.assemble(pg.id, service_name: service_name.sub("cell1", "cell2")).subject
      expect(sibling.gcp_resource.gcp_subnet_id).to eq subnet.id
      expect(PostgresVpcEndpointGcpSubnet.count).to eq 1

      local = Prog::Postgres::PostgresVpcEndpointNexus.assemble(pg.id, service_name: "projects/chc-cell/regions/us-central1/serviceAttachments/chc-cell0").subject
      expect(local.gcp_resource.gcp_subnet_id).to be_nil
    end
  end

  describe "#before_run" do
    it "hops to destroy when asked" do
      ve.incr_destroy
      expect { nx.before_run }.to hop("destroy")
    end

    it "releases the zone inline when a detach is requested" do
      ve.incr_detach_private_dns_zone
      nx.before_run
      expect(ve.reload.private_dns_zone_id).to be_nil
      expect(PostgresIntegrationPrivateDnsZone.count).to eq 0
      expect(semaphore_count("detach_private_dns_zone")).to eq 0
    end

    it "leaves a requested detach alone while destroying" do
      ve.incr_detach_private_dns_zone
      ve.incr_destroying
      st.update(label: "destroy")
      nx.before_run
      expect(ve.reload.private_dns_zone_id).not_to be_nil
      expect(semaphore_count("detach_private_dns_zone")).to eq 1
    end
  end

  describe "#start" do
    it "registers a deadline and hops to the subnet" do
      expect(nx).to receive(:register_deadline).with("wait", 20 * 60, message: "provision the PSC endpoint")
      expect { nx.start }.to hop("ensure_subnet")
    end
  end

  describe "#ensure_subnet" do
    it "skips to the address for an endpoint in the database's own region" do
      local = Prog::Postgres::PostgresVpcEndpointNexus.assemble(pg.id, service_name: "projects/chc-cell/regions/us-central1/serviceAttachments/chc-cell0")
      expect { described_class.new(local).ensure_subnet }.to hop("reserve_address")
    end

    it "moves on once the shared subnet is ready" do
      subnet.update(cidr: "100.65.0.0/28", ready: true)
      expect { nx.ensure_subnet }.to hop("reserve_address")
    end

    it "resumes polling its own creation" do
      subnet.update(cidr: "100.65.0.0/28")
      seed_op("create_subnet", "op-subnet")
      expect { nx.ensure_subnet }.to hop("wait_subnet")
    end

    it "waits while a sibling endpoint is creating the subnet" do
      subnet.update(cidr: "100.65.0.0/28")
      expect { nx.ensure_subnet }.to nap(5)
    end

    it "picks a free /28, creates the subnet and polls it" do
      allow(subnetworks_client).to receive(:aggregated_list).with(project: "test-gcp-project").and_return([
        ["regions/us-central1", v1::SubnetworksScopedList.new(subnetworks: [
          v1::Subnetwork.new(network: "https://www.googleapis.com/compute/v1/#{network_path}", ip_cidr_range: "10.0.0.0/26", secondary_ip_ranges: [v1::SubnetworkSecondaryRange.new(ip_cidr_range: "100.65.0.0/28")]),
          v1::Subnetwork.new(network: "https://www.googleapis.com/compute/v1/projects/test-gcp-project/global/networks/other", ip_cidr_range: "100.65.0.16/28"),
        ])],
        ["regions/us-east1", v1::SubnetworksScopedList.new(subnetworks: [])],
      ])
      expect(subnetworks_client).to receive(:insert) do |project:, region:, subnetwork_resource:|
        expect(project).to eq "test-gcp-project"
        expect(region).to eq "us-east1"
        expect(subnetwork_resource.name).to eq subnet.name
        expect(subnetwork_resource.ip_cidr_range).to eq "100.65.0.16/28"
        expect(subnetwork_resource.network).to eq network_path
        expect(subnetwork_resource.private_ip_google_access).to be false
        lro("op-subnet")
      end
      expect_log("Creating PSC endpoint subnet", subnet: subnet.name, region: "us-east1", cidr: "100.65.0.16/28")
      expect { nx.ensure_subnet }.to hop("wait_subnet")
      expect(subnet.reload.cidr.to_s).to eq "100.65.0.16/28"
      expect(st.stack.first.dig("create_subnet", "name")).to eq "op-subnet"
    end

    it "fails when the endpoint range is exhausted" do
      used = (0...4096).map { |i| v1::Subnetwork.new(network: "x/networks/#{gcp_vpc.name}", ip_cidr_range: described_class::ENDPOINT_SUBNET_RANGE.nth_subnet(28, i).to_s) }
      allow(subnetworks_client).to receive(:aggregated_list).and_return([["regions/us-east1", v1::SubnetworksScopedList.new(subnetworks: used)]])
      expect { nx.ensure_subnet }.to raise_error(RuntimeError, /No free PSC endpoint subnet range/)
    end

    it "treats an existing subnet as ready" do
      allow(subnetworks_client).to receive(:aggregated_list).and_return([])
      expect(subnetworks_client).to receive(:insert).and_raise(Google::Cloud::AlreadyExistsError.new("exists"))
      expect { nx.ensure_subnet }.to hop("reserve_address")
      expect(subnet.reload.ready).to be true
    end
  end

  describe "#wait_subnet" do
    before { seed_op("create_subnet", "op-subnet") }

    it "marks the subnet ready when the operation is done" do
      expect(region_ops_client).to receive(:get).with(project: "test-gcp-project", region: "us-east1", operation: "op-subnet").and_return(done_op)
      expect { nx.wait_subnet }.to hop("reserve_address")
      expect(subnet.reload.ready).to be true
      expect(st.stack.first).not_to have_key("create_subnet")
    end

    it "keeps polling while running" do
      expect(region_ops_client).to receive(:get).and_return(v1::Operation.new(status: :RUNNING))
      expect { nx.wait_subnet }.to nap(5)
    end

    it "raises when the operation failed and the subnet is missing" do
      expect(region_ops_client).to receive(:get).and_return(error_op)
      expect(subnetworks_client).to receive(:get).and_raise(Google::Cloud::NotFoundError.new("gone"))
      expect { nx.wait_subnet }.to raise_error(RuntimeError, /creation failed/)
    end
  end

  describe "#reserve_address" do
    it "skips an address already recorded" do
      gcp.update(address: "100.65.0.18")
      expect { nx.reserve_address }.to hop("create_forwarding_rule")
    end

    it "reserves an internal endpoint address in the endpoint subnet and polls it" do
      expect(addresses_client).to receive(:insert) do |project:, region:, address_resource:|
        expect(region).to eq "us-east1"
        expect(address_resource.name).to eq name
        expect(address_resource.address_type).to eq "INTERNAL"
        expect(address_resource.purpose).to eq "GCE_ENDPOINT"
        expect(address_resource.subnetwork).to eq "projects/test-gcp-project/regions/us-east1/subnetworks/#{subnet.name}"
        lro("op-address")
      end
      expect { nx.reserve_address }.to hop("wait_address")
      expect(st.stack.first.dig("reserve_address", "name")).to eq "op-address"
    end

    it "uses the database's own subnet in its region" do
      local_st = Prog::Postgres::PostgresVpcEndpointNexus.assemble(pg.id, service_name: "projects/chc-cell/regions/us-central1/serviceAttachments/chc-cell0")
      expect(addresses_client).to receive(:insert) do |region:, address_resource:, **|
        expect(region).to eq "us-central1"
        expect(address_resource.subnetwork).to eq "projects/test-gcp-project/regions/us-central1/subnetworks/ubicloud-#{pg.private_subnet.ubid}"
        lro("op-address")
      end
      expect { described_class.new(local_st).reserve_address }.to hop("wait_address")
    end

    it "records an address a crashed run already reserved" do
      expect(addresses_client).to receive(:insert).and_raise(Google::Cloud::AlreadyExistsError.new("exists"))
      expect(addresses_client).to receive(:get).with(project: "test-gcp-project", region: "us-east1", address: name).and_return(v1::Address.new(address: "100.65.0.18"))
      expect_log("Reserved PSC endpoint address", address: "100.65.0.18")
      expect { nx.reserve_address }.to hop("create_forwarding_rule")
      expect(gcp.reload.address).to eq "100.65.0.18"
    end
  end

  describe "#wait_address" do
    before { seed_op("reserve_address", "op-address") }

    it "records the address once reserved" do
      expect(region_ops_client).to receive(:get).and_return(done_op)
      expect(addresses_client).to receive(:get).and_return(v1::Address.new(address: "100.65.0.18"))
      expect { nx.wait_address }.to hop("create_forwarding_rule")
      expect(gcp.reload.address).to eq "100.65.0.18"
    end

    it "raises when the operation failed and the address is missing" do
      expect(region_ops_client).to receive(:get).and_return(error_op)
      expect(addresses_client).to receive(:get).and_raise(Google::Cloud::NotFoundError.new("gone"))
      expect { nx.wait_address }.to raise_error(RuntimeError, /creation failed/)
    end
  end

  describe "#create_forwarding_rule" do
    before { gcp.update(address: "100.65.0.18") }

    it "creates the PSC forwarding rule with global access and polls it" do
      expect(forwarding_rules_client).to receive(:insert) do |project:, region:, forwarding_rule_resource:|
        expect(region).to eq "us-east1"
        expect(forwarding_rule_resource.name).to eq name
        expect(forwarding_rule_resource.network).to eq network_path
        expect(forwarding_rule_resource.I_p_address).to eq "projects/test-gcp-project/regions/us-east1/addresses/#{name}"
        expect(forwarding_rule_resource.target).to eq service_name
        expect(forwarding_rule_resource.allow_psc_global_access).to be true
        lro("op-rule")
      end
      expect { nx.create_forwarding_rule }.to hop("wait_forwarding_rule")
    end

    it "moves on when the rule already exists" do
      expect(forwarding_rules_client).to receive(:insert).and_raise(Google::Cloud::AlreadyExistsError.new("exists"))
      expect { nx.create_forwarding_rule }.to hop("ensure_egress_rule")
    end

    it "fails on a refused request, keeping the raw message out of the customer-visible error" do
      expect(forwarding_rules_client).to receive(:insert).and_raise(Google::Cloud::PermissionDeniedError.new("project chc-cell denies the consumer"))
      expect_log("PSC endpoint failed", error: "GCP refused the endpoint request (PermissionDeniedError)", detail: "project chc-cell denies the consumer")
      expect { nx.create_forwarding_rule }.to hop("failed")
      expect(ve.reload.error).to eq "GCP refused the endpoint request (PermissionDeniedError)"
      expect(Page.active.for_resource(ve.id).count).to eq 1
    end
  end

  describe "#wait_forwarding_rule" do
    before do
      gcp.update(address: "100.65.0.18")
      seed_op("create_forwarding_rule", "op-rule")
    end

    it "moves on to the egress rule once created" do
      expect(region_ops_client).to receive(:get).and_return(done_op)
      expect_log("Created PSC endpoint", forwarding_rule: name, region: "us-east1", address: "100.65.0.18", cross_region: true)
      expect { nx.wait_forwarding_rule }.to hop("ensure_egress_rule")
    end

    it "fails when the operation failed and the rule is missing" do
      expect(region_ops_client).to receive(:get).and_return(error_op)
      expect(forwarding_rules_client).to receive(:get).and_raise(Google::Cloud::NotFoundError.new("gone"))
      expect { nx.wait_forwarding_rule }.to hop("failed")
      expect(ve.reload.error).to eq "GCP refused the endpoint request"
    end
  end

  describe "#ensure_egress_rule" do
    before { gcp.update(address: "100.65.0.18") }

    it "needs no rule for an endpoint in the database's own subnet" do
      local_st = Prog::Postgres::PostgresVpcEndpointNexus.assemble(pg.id, service_name: "projects/chc-cell/regions/us-central1/serviceAttachments/chc-cell0")
      expect(nfp_client).not_to receive(:add_rule)
      expect { described_class.new(local_st).ensure_egress_rule }.to hop("wait_connection")
    end

    it "allocates a free priority and allows tcp egress to the address" do
      expect(nfp_client).to receive(:get).with(project: "test-gcp-project", firewall_policy: gcp_vpc.name).and_return(v1::FirewallPolicy.new(rules: [v1::FirewallPolicyRule.new(priority: 9000), v1::FirewallPolicyRule.new(priority: 9001)]))
      expect(nfp_client).to receive(:get_rule).with(project: "test-gcp-project", firewall_policy: gcp_vpc.name, priority: 9002).and_raise(Google::Cloud::NotFoundError.new("none"))
      expect(nfp_client).to receive(:add_rule) do |project:, firewall_policy:, firewall_policy_rule_resource:|
        rule = firewall_policy_rule_resource
        expect(rule.priority).to eq 9002
        expect(rule.direction).to eq "EGRESS"
        expect(rule.action).to eq "allow"
        expect(rule.match.dest_ip_ranges.to_a).to eq ["100.65.0.18/32"]
        expect(rule.match.layer4_configs.map(&:ip_protocol)).to eq ["tcp"]
      end
      expect_log("Allowed egress to the PSC endpoint", priority: 9002, destination: "100.65.0.18/32")
      expect { nx.ensure_egress_rule }.to hop("wait_connection")
      expect(gcp.reload.firewall_rule_priority).to eq 9002
    end

    it "reuses a recorded priority and leaves a matching rule alone" do
      gcp.update(firewall_rule_priority: 9005)
      existing = v1::FirewallPolicyRule.new(priority: 9005, direction: "EGRESS", action: "allow",
        match: v1::FirewallPolicyRuleMatcher.new(dest_ip_ranges: ["100.65.0.18/32"], layer4_configs: [v1::FirewallPolicyRuleMatcherLayer4Config.new(ip_protocol: "tcp")]))
      expect(nfp_client).not_to receive(:get)
      expect(nfp_client).to receive(:get_rule).and_return(existing)
      expect(nfp_client).not_to receive(:add_rule)
      expect { nx.ensure_egress_rule }.to hop("wait_connection")
    end

    it "raises when the priority band is exhausted" do
      expect(nfp_client).to receive(:get).and_return(v1::FirewallPolicy.new(rules: (9000..9999).map { v1::FirewallPolicyRule.new(priority: it) }))
      expect { nx.ensure_egress_rule }.to raise_error(RuntimeError, /No free firewall priority/)
    end
  end

  describe "#wait_connection" do
    before { gcp.update(address: "100.65.0.18") }

    it "waits for acceptance without a deadline, logging the transition once" do
      allow(forwarding_rules_client).to receive(:get).and_return(forwarding_rule("PENDING"))
      expect(nx).to receive(:unregister_deadline).with("wait").once
      expect_log("PSC endpoint waits for the producer to accept the connection", psc_connection_id: "1234")
      expect { nx.wait_connection }.to nap(60)
      expect(ve.reload.state).to eq "pending_acceptance"
      expect(gcp.reload.psc_connection_id).to eq "1234"
      expect(gcp.psc_connection_status).to eq "PENDING"

      expect { nx.wait_connection }.to nap(60)
    end

    it "becomes available once accepted" do
      allow(forwarding_rules_client).to receive(:get).and_return(forwarding_rule("ACCEPTED"))
      Prog::PageNexus.assemble("earlier failure", [described_class::PAGE_TAG, ve.ubid], ve.ubid, resource_id: ve.id)
      expect_log("PSC endpoint is available", psc_connection_id: "1234", address: "100.65.0.18")
      expect { nx.wait_connection }.to hop("ensure_private_dns")
      expect(ve.reload.state).to eq "available"
      expect(Semaphore.where(name: "resolve").count).to eq 1
    end

    it "fails when rejected" do
      allow(forwarding_rules_client).to receive(:get).and_return(forwarding_rule("REJECTED"))
      expect { nx.wait_connection }.to hop("failed")
      expect(ve.reload.error).to eq "The connection is REJECTED"
    end

    it "fails when the rule is gone" do
      allow(forwarding_rules_client).to receive(:get).and_raise(Google::Cloud::NotFoundError.new("gone"))
      expect { nx.wait_connection }.to hop("failed")
      expect(ve.reload.error).to eq "The endpoint no longer exists in GCP"
    end
  end

  describe "#ensure_private_dns" do
    let(:network_url) { "https://www.googleapis.com/compute/v1/#{network_path}" }

    before { gcp.update(address: "100.65.0.18") }

    def rrset(name, rrdatas, type: "A", ttl: 300)
      Google::Apis::DnsV1::ResourceRecordSet.new(name: "#{name}.", type:, ttl:, rrdatas:)
    end

    def bound_zone(zone_resource_name, url = network_url)
      Google::Apis::DnsV1::ManagedZone.new(name: zone_resource_name, dns_name: "#{zone_name}.", visibility: "private",
        private_visibility_config: Google::Apis::DnsV1::ManagedZonePrivateVisibilityConfig.new(networks: [Google::Apis::DnsV1::ManagedZonePrivateVisibilityConfigNetwork.new(network_url: url)]))
    end

    it "hops to wait without a zone" do
      bare = Prog::Postgres::PostgresVpcEndpointNexus.assemble(pg.id, service_name: service_name.sub("cell1", "cell2"))
      expect(dns_client).not_to receive(:list_managed_zones)
      expect { described_class.new(bare).ensure_private_dns }.to hop("wait")
    end

    it "adopts a same-name zone bound to the VPC and reconciles the records" do
      expect(dns_client).to receive(:list_managed_zones).with("test-gcp-project", dns_name: "#{zone_name}.").and_return(dns_v1::ListManagedZonesResponse.new(managed_zones: [
        dns_v1::ManagedZone.new(name: "public", dns_name: "#{zone_name}.", visibility: "public"),
        bound_zone("other", "https://www.googleapis.com/compute/v1/projects/test-gcp-project/global/networks/other"),
        bound_zone("datagres-chc-psc-adopted"),
      ]))
      expect(dns_client).not_to receive(:create_managed_zone)
      expect(dns_client).to receive(:fetch_all).and_return([
        rrset("a.us-east1.p.gcp.clickhouse-dev.com", ["100.65.0.18"]),
        rrset("stale.us-east1.p.gcp.clickhouse-dev.com", ["100.65.0.18"]),
        rrset("01.b.us-east1.p.gcp.clickhouse-dev.com", ["10.9.9.9"], ttl: 60),
        rrset("foreign.us-east1.p.gcp.clickhouse-dev.com", ["10.1.1.1"]),
        rrset(zone_name, ["ns-cloud.example."], type: "NS"),
      ])
      expect(dns_client).to receive(:create_change) do |project, managed_zone, change|
        expect(project).to eq "test-gcp-project"
        expect(managed_zone).to eq "datagres-chc-psc-adopted"
        expect(change.additions.map { [it.name, it.rrdatas] }).to eq [["01.b.us-east1.p.gcp.clickhouse-dev.com.", ["100.65.0.18"]]]
        expect(change.deletions.map { [it.name, it.rrdatas, it.ttl] }).to eq [["stale.us-east1.p.gcp.clickhouse-dev.com.", ["100.65.0.18"], 300], ["01.b.us-east1.p.gcp.clickhouse-dev.com.", ["10.9.9.9"], 60]]
      end
      expect_log("Adopted private managed zone already on the VPC", zone: zone_name, managed_zone: "datagres-chc-psc-adopted")
      expect_log("Applied private DNS records", managed_zone: "datagres-chc-psc-adopted", upserted: ["01.b.us-east1.p.gcp.clickhouse-dev.com."], deleted: ["stale.us-east1.p.gcp.clickhouse-dev.com.", "01.b.us-east1.p.gcp.clickhouse-dev.com."])
      expect { nx.ensure_private_dns }.to hop("wait")
      expect(zone.gcp_resource.reload.managed_zone).to eq "datagres-chc-psc-adopted"
    end

    it "creates the zone when the VPC has none of that name and skips a no-op change" do
      expect(dns_client).to receive(:list_managed_zones).and_return(dns_v1::ListManagedZonesResponse.new(managed_zones: nil))
      expect(dns_client).to receive(:create_managed_zone) do |project, managed_zone|
        expect(project).to eq "test-gcp-project"
        expect(managed_zone.name).to eq "ubicloud-#{zone.ubid}"
        expect(managed_zone.dns_name).to eq "#{zone_name}."
        expect(managed_zone.visibility).to eq "private"
        expect(managed_zone.private_visibility_config.networks.map(&:network_url)).to eq [network_url]
        expect(managed_zone.labels).to eq({"ubicloud" => Config.provider_resource_tag_value})
        managed_zone
      end
      expect(dns_client).to receive(:fetch_all).and_return(records.map { rrset(it, ["100.65.0.18"]) })
      expect(dns_client).not_to receive(:create_change)
      expect_log("Created private managed zone", zone: zone_name, managed_zone: "ubicloud-#{zone.ubid}")
      expect { nx.ensure_private_dns }.to hop("wait")
      expect(zone.gcp_resource.reload.managed_zone).to eq "ubicloud-#{zone.ubid}"
    end

    it "reuses a recorded managed zone" do
      zone.gcp_resource.update(managed_zone: "recorded")
      expect(dns_client).not_to receive(:list_managed_zones)
      expect(dns_client).to receive(:fetch_all).and_return([])
      expect(dns_client).to receive(:create_change).with("test-gcp-project", "recorded", anything)
      expect { nx.ensure_private_dns }.to hop("wait")
    end

    it "refuses a zone whose records at a desired name it cannot take over" do
      zone.gcp_resource.update(managed_zone: "adopted")
      expect(dns_client).to receive(:fetch_all).and_return([
        rrset("a.us-east1.p.gcp.clickhouse-dev.com", ["elsewhere.example."], type: "CNAME"),
        rrset("01.b.us-east1.p.gcp.clickhouse-dev.com", ["10.1.1.1", "10.2.2.2"]),
        rrset("foreign.us-east1.p.gcp.clickhouse-dev.com", ["10.3.3.3", "10.4.4.4"]),
      ])
      expect(dns_client).not_to receive(:create_change)
      error = "Private DNS zone #{zone_name} already holds records this endpoint cannot take over: a.us-east1.p.gcp.clickhouse-dev.com (CNAME), 01.b.us-east1.p.gcp.clickhouse-dev.com (A with 2 values)"
      expect_log("PSC endpoint failed", error:)
      expect { nx.ensure_private_dns }.to hop("failed")
      expect(ve.reload.error).to eq error
    end

    it "trims its address out of a shared record it no longer wants instead of deleting it" do
      zone.gcp_resource.update(managed_zone: "recorded")
      shared = rrset("shared.us-east1.p.gcp.clickhouse-dev.com", ["100.65.0.18", "10.1.1.1"], ttl: 60)
      expect(dns_client).to receive(:fetch_all).and_return(records.map { rrset(it, ["100.65.0.18"]) } + [shared])
      expect(dns_client).to receive(:create_change) do |_, _, change|
        expect(change.deletions).to eq [shared]
        expect(change.additions.map { [it.name, it.rrdatas, it.ttl] }).to eq [["shared.us-east1.p.gcp.clickhouse-dev.com.", ["10.1.1.1"], 60]]
      end
      expect { nx.ensure_private_dns }.to hop("wait")
    end
  end

  describe "#wait" do
    before { gcp.update(address: "100.65.0.18", psc_connection_status: "ACCEPTED") }

    it "applies record changes when asked" do
      ve.incr_update_dns_records
      expect { nx.wait }.to hop("ensure_private_dns")
      expect(semaphore_count("update_dns_records")).to eq 0
    end

    it "re-checks the connection when asked" do
      ve.incr_refresh_state
      expect { nx.wait }.to hop("wait_connection")
    end

    it "refreshes the status, logging only a change, and sleeps" do
      gcp.update(psc_connection_status: nil)
      allow(forwarding_rules_client).to receive(:get).and_return(forwarding_rule("ACCEPTED"))
      expect_log("PSC connection status changed", from: nil, to: "ACCEPTED")
      expect { nx.wait }.to nap(60 * 60)
      expect(gcp.reload.psc_connection_status).to eq "ACCEPTED"

      expect(Clog).not_to receive(:emit).with("PSC connection status changed", anything)
      expect { nx.wait }.to nap(60 * 60)
    end

    it "fails when the connection is no longer accepted or the rule is gone" do
      allow(forwarding_rules_client).to receive(:get).and_return(forwarding_rule("CLOSED"))
      expect { nx.wait }.to hop("failed")
      expect(ve.reload.error).to eq "The connection is CLOSED"

      ve.update(state: "available")
      allow(forwarding_rules_client).to receive(:get).and_raise(Google::Cloud::NotFoundError.new("gone"))
      expect { nx.wait }.to hop("failed")
      expect(ve.reload.error).to eq "The endpoint no longer exists in GCP"
    end
  end

  describe "#failed" do
    it "sleeps" do
      expect { nx.failed }.to nap(60 * 60)
    end

    it "retries without touching a live connection" do
      gcp.update(psc_connection_id: "1234", psc_connection_status: "PENDING")
      ve.update(state: "failed", error: "The endpoint no longer exists in GCP")
      ve.incr_refresh_state
      expect(forwarding_rules_client).not_to receive(:delete)
      expect(nx).to receive(:register_deadline).with("wait", 20 * 60, message: "recreate the failed PSC endpoint")
      expect { nx.failed }.to hop("wait_forwarding_rule_deleted")
      expect(ve.reload.state).to eq "creating"
    end

    it "deletes a rejected connection before retrying" do
      gcp.update(psc_connection_id: "1234", psc_connection_status: "REJECTED")
      ve.update(state: "failed", error: "The connection is REJECTED")
      ve.incr_refresh_state
      expect(forwarding_rules_client).to receive(:delete).with(project: "test-gcp-project", region: "us-east1", forwarding_rule: name).and_return(lro("op-del"))
      expect { nx.failed }.to hop("wait_forwarding_rule_deleted")
      gcp.reload
      expect(gcp.psc_connection_id).to be_nil
      expect(gcp.psc_connection_status).to be_nil
      expect(st.stack.first.dig("delete_forwarding_rule", "name")).to eq "op-del"
    end
  end

  describe "#destroy" do
    it "marks the endpoint deleting and starts with the records" do
      ve.incr_destroy
      expect(nx).to receive(:register_deadline).with(nil, 15 * 60, message: "finish destroying")
      expect { nx.destroy }.to hop("delete_dns_records")
      expect(ve.reload.state).to eq "deleting"
    end
  end

  describe "#delete_dns_records" do
    it "releases the zone and moves on" do
      expect { nx.delete_dns_records }.to hop("delete_forwarding_rule")
      expect(ve.reload.private_dns_zone_id).to be_nil
      expect(PostgresIntegrationPrivateDnsZone.count).to eq 0
    end

    it "moves on without a zone" do
      bare = Prog::Postgres::PostgresVpcEndpointNexus.assemble(pg.id, service_name: service_name.sub("cell1", "cell2"))
      expect(dns_client).not_to receive(:fetch_all)
      expect { described_class.new(bare).delete_dns_records }.to hop("delete_forwarding_rule")
    end
  end

  describe "#delete_forwarding_rule" do
    it "deletes the rule and polls" do
      expect(forwarding_rules_client).to receive(:delete).and_return(lro("op-del"))
      expect { nx.delete_forwarding_rule }.to hop("wait_forwarding_rule_deleted")
      expect(st.stack.first.dig("delete_forwarding_rule", "name")).to eq "op-del"
    end

    it "moves on when GCP no longer knows the rule" do
      expect(forwarding_rules_client).to receive(:delete).and_raise(Google::Cloud::NotFoundError.new("gone"))
      expect { nx.delete_forwarding_rule }.to hop("wait_forwarding_rule_deleted")
      expect(st.stack.first).not_to have_key("delete_forwarding_rule")
    end
  end

  describe "#wait_forwarding_rule_deleted" do
    it "releases the address once deleted while destroying" do
      ve.incr_destroying
      seed_op("delete_forwarding_rule", "op-del")
      expect(region_ops_client).to receive(:get).and_return(done_op)
      expect { nx.wait_forwarding_rule_deleted }.to hop("release_address")
    end

    it "recreates the rule when retrying" do
      seed_op("delete_forwarding_rule", "op-del")
      expect(region_ops_client).to receive(:get).and_return(done_op)
      expect { nx.wait_forwarding_rule_deleted }.to hop("create_forwarding_rule")
    end

    it "needs no poll when nothing was deleted" do
      expect(region_ops_client).not_to receive(:get)
      expect { nx.wait_forwarding_rule_deleted }.to hop("create_forwarding_rule")
    end

    it "resubmits the deletion when it failed and the rule still exists" do
      seed_op("delete_forwarding_rule", "op-del")
      expect(region_ops_client).to receive(:get).and_return(error_op)
      expect(forwarding_rules_client).to receive(:get).and_return(forwarding_rule("ACCEPTED"))
      expect(forwarding_rules_client).to receive(:delete).and_return(lro("op-del-2"))
      expect_log("GCP forwarding rule deletion failed, resubmitting", error: /boom/)
      expect { nx.wait_forwarding_rule_deleted }.to nap(30)
      expect(st.stack.first["delete_forwarding_rule"]["name"]).to eq "op-del-2"
    end

    it "proceeds when the deletion failed but the rule is gone anyway" do
      ve.incr_destroying
      seed_op("delete_forwarding_rule", "op-del")
      expect(region_ops_client).to receive(:get).and_return(error_op)
      expect(forwarding_rules_client).to receive(:get).and_raise(Google::Cloud::NotFoundError.new("gone"))
      expect { nx.wait_forwarding_rule_deleted }.to hop("release_address")
    end
  end

  describe "#release_address" do
    it "has nothing to release without an address" do
      expect(addresses_client).not_to receive(:delete)
      expect { nx.release_address }.to hop("delete_egress_rule")
    end

    it "releases the address and polls" do
      gcp.update(address: "100.65.0.18")
      expect(addresses_client).to receive(:delete).with(project: "test-gcp-project", region: "us-east1", address: name).and_return(lro("op-rel"))
      expect { nx.release_address }.to hop("wait_address_released")
    end

    it "moves on when the address is gone and waits while it is in use" do
      gcp.update(address: "100.65.0.18")
      expect(addresses_client).to receive(:delete).and_raise(Google::Cloud::NotFoundError.new("gone"))
      expect { nx.release_address }.to hop("delete_egress_rule")

      expect(addresses_client).to receive(:delete).and_raise(Google::Cloud::InvalidArgumentError.new("resource is in use by another resource"))
      expect { nx.release_address }.to nap(10)

      expect(addresses_client).to receive(:delete).and_raise(Google::Cloud::InvalidArgumentError.new("bad"))
      expect { nx.release_address }.to raise_error(Google::Cloud::InvalidArgumentError)
    end
  end

  describe "#wait_address_released" do
    before { seed_op("release_address", "op-rel") }

    it "moves on once released" do
      expect(region_ops_client).to receive(:get).and_return(done_op)
      expect { nx.wait_address_released }.to hop("delete_egress_rule")
    end

    it "forgets a failed release and goes back to resubmit it" do
      expect(region_ops_client).to receive(:get).and_return(error_op)
      expect_log("GCP address deletion failed, resubmitting", error: /boom/)
      expect { nx.wait_address_released }.to nap(30)
      expect(st.stack.first).not_to have_key("release_address")
      expect { nx.wait_address_released }.to hop("release_address")
    end
  end

  describe "#delete_egress_rule" do
    it "has nothing to delete without a priority" do
      expect(nfp_client).not_to receive(:get_rule)
      expect { nx.delete_egress_rule }.to hop("release_subnet")
    end

    it "removes only a rule that targets this endpoint" do
      gcp.update(address: "100.65.0.18", firewall_rule_priority: 9002)
      expect(nfp_client).to receive(:get_rule).and_return(v1::FirewallPolicyRule.new(match: v1::FirewallPolicyRuleMatcher.new(dest_ip_ranges: ["100.65.0.18/32"])))
      expect(nfp_client).to receive(:remove_rule).with(project: "test-gcp-project", firewall_policy: gcp_vpc.name, priority: 9002)
      expect { nx.delete_egress_rule }.to hop("release_subnet")

      expect(nfp_client).to receive(:get_rule).and_return(v1::FirewallPolicyRule.new(match: v1::FirewallPolicyRuleMatcher.new(dest_ip_ranges: ["10.9.9.9/32"])))
      expect(nfp_client).not_to receive(:remove_rule)
      expect { nx.delete_egress_rule }.to hop("release_subnet")

      expect(nfp_client).to receive(:get_rule).and_raise(Google::Cloud::NotFoundError.new("none"))
      expect { nx.delete_egress_rule }.to hop("release_subnet")
    end
  end

  describe "#release_subnet" do
    it "keeps the database's own subnet" do
      local_st = Prog::Postgres::PostgresVpcEndpointNexus.assemble(pg.id, service_name: "projects/chc-cell/regions/us-central1/serviceAttachments/chc-cell0")
      expect(subnetworks_client).not_to receive(:delete)
      expect { described_class.new(local_st).release_subnet }.to hop("finish_destroy")
    end

    it "keeps the subnet while a sibling endpoint uses it, dropping its own reference so the sibling releases last" do
      sibling = Prog::Postgres::PostgresVpcEndpointNexus.assemble(pg.id, service_name: service_name.sub("cell1", "cell2"))
      subnet.update(cidr: "100.65.0.16/28", ready: true)
      expect(subnetworks_client).to receive(:delete).once.with(project: "test-gcp-project", region: "us-east1", subnetwork: subnet.name).and_return(lro("op-sub-del"))
      expect_log("Left PSC endpoint subnet to its other endpoints", subnet: subnet.name, region: "us-east1")
      expect { nx.release_subnet }.to hop("finish_destroy")
      expect(PostgresVpcEndpointGcpSubnet[subnet.id]).not_to be_nil
      expect(gcp.reload.gcp_subnet_id).to be_nil

      expect { described_class.new(sibling).release_subnet }.to hop("wait_subnet_deleted")
    end

    it "drops a subnet row that never reached GCP" do
      subnet_id = subnet.id
      expect(subnetworks_client).not_to receive(:delete)
      expect { nx.release_subnet }.to hop("finish_destroy")
      expect(PostgresVpcEndpointGcpSubnet[subnet_id]).to be_nil
      expect(gcp.reload.gcp_subnet_id).to be_nil
    end

    it "deletes the subnet and polls when it was the last user" do
      subnet.update(cidr: "100.65.0.16/28", ready: true)
      expect(subnetworks_client).to receive(:delete).with(project: "test-gcp-project", region: "us-east1", subnetwork: subnet.name).and_return(lro("op-sub-del"))
      expect { nx.release_subnet }.to hop("wait_subnet_deleted")
      expect(PostgresVpcEndpointGcpSubnet[subnet.id]).not_to be_nil
    end

    it "drops the row when GCP no longer has the subnet and waits while it is in use" do
      subnet.update(cidr: "100.65.0.16/28", ready: true)
      expect(subnetworks_client).to receive(:delete).and_raise(Google::Cloud::InvalidArgumentError.new("The subnetwork resource is being used by another"))
      expect { nx.release_subnet }.to nap(10)

      expect(subnetworks_client).to receive(:delete).and_raise(Google::Cloud::InvalidArgumentError.new("bad"))
      expect { nx.release_subnet }.to raise_error(Google::Cloud::InvalidArgumentError)

      expect(subnetworks_client).to receive(:delete).and_raise(Google::Cloud::NotFoundError.new("gone"))
      expect_log("Deleted PSC endpoint subnet", subnet: subnet.name, region: "us-east1")
      expect { nx.release_subnet }.to hop("finish_destroy")
      expect(PostgresVpcEndpointGcpSubnet[subnet.id]).to be_nil
    end
  end

  describe "#wait_subnet_deleted" do
    before do
      subnet.update(cidr: "100.65.0.16/28", ready: true)
      seed_op("delete_subnet", "op-sub-del")
    end

    it "drops the row once deleted" do
      expect(region_ops_client).to receive(:get).and_return(done_op)
      expect { nx.wait_subnet_deleted }.to hop("finish_destroy")
      expect(PostgresVpcEndpointGcpSubnet[subnet.id]).to be_nil
    end

    it "forgets a failed deletion and goes back to resubmit it" do
      expect(region_ops_client).to receive(:get).and_return(error_op)
      expect_log("GCP subnet deletion failed, resubmitting", error: /boom/)
      expect { nx.wait_subnet_deleted }.to nap(30)
      expect(st.stack.first).not_to have_key("delete_subnet")
      expect { nx.wait_subnet_deleted }.to hop("release_subnet")
      expect(PostgresVpcEndpointGcpSubnet[subnet.id]).not_to be_nil
    end
  end

  describe "#finish_destroy" do
    it "resolves pages and removes the row" do
      id = ve.id
      Prog::PageNexus.assemble("earlier failure", [described_class::PAGE_TAG, ve.ubid], ve.ubid, resource_id: ve.id)
      expect { nx.finish_destroy }.to exit({"msg" => "vpc endpoint destroyed"})
      expect(PostgresVpcEndpoint[id]).to be_nil
      expect(PostgresVpcEndpointGcpResource[id]).to be_nil
      expect(Semaphore.where(name: "resolve").count).to eq 1
    end

    it "removes the row when no page was ever opened" do
      id = ve.id
      expect { nx.finish_destroy }.to exit({"msg" => "vpc endpoint destroyed"})
      expect(PostgresVpcEndpoint[id]).to be_nil
      expect(Semaphore.where(name: "resolve").count).to eq 0
    end
  end

  describe "#release_private_dns_zone" do
    before { gcp.update(address: "100.65.0.18") }

    def rrset(name, rrdatas)
      Google::Apis::DnsV1::ResourceRecordSet.new(name: "#{name}.", type: "A", ttl: 300, rrdatas:)
    end

    it "removes the endpoint's records, trims shared ones, and deletes the zone when it was the last user" do
      zone.gcp_resource.update(managed_zone: "mz")
      shared = rrset("shared.us-east1.p.gcp.clickhouse-dev.com", ["100.65.0.18", "10.2.2.2"])
      expect(dns_client).to receive(:fetch_all).and_return([rrset("a.us-east1.p.gcp.clickhouse-dev.com", ["100.65.0.18"]), shared, rrset("foreign.us-east1.p.gcp.clickhouse-dev.com", ["10.1.1.1"])])
      expect(dns_client).to receive(:create_change) do |_, managed_zone, change|
        expect(managed_zone).to eq "mz"
        expect(change.additions.map { [it.name, it.rrdatas] }).to eq [["shared.us-east1.p.gcp.clickhouse-dev.com.", ["10.2.2.2"]]]
        expect(change.deletions.map(&:name)).to eq ["a.us-east1.p.gcp.clickhouse-dev.com.", "shared.us-east1.p.gcp.clickhouse-dev.com."]
      end
      expect_log("Removed private DNS records", managed_zone: "mz", deleted: ["a.us-east1.p.gcp.clickhouse-dev.com", "shared.us-east1.p.gcp.clickhouse-dev.com"], trimmed: ["shared.us-east1.p.gcp.clickhouse-dev.com."])
      expect(dns_client).to receive(:delete_managed_zone).with("test-gcp-project", "mz")
      expect_log("Deleted private managed zone", managed_zone: "mz")
      expect_log("Released private DNS zone", zone: zone_name, managed_zone: "mz", zone_deleted: true)
      nx.release_private_dns_zone
      expect(ve.reload.private_dns_zone_id).to be_nil
      expect(ve.dns_record_names).to eq []
      expect(PostgresIntegrationPrivateDnsZone.count).to eq 0
    end

    it "keeps the zone while another endpoint uses it" do
      other = Prog::Postgres::PostgresVpcEndpointNexus.assemble(pg.id, service_name: service_name.sub("cell1", "cell2"), private_dns_zone: zone_name, dns_records: ["c.us-east1.p.gcp.clickhouse-dev.com"]).subject
      zone.gcp_resource.update(managed_zone: "mz")
      expect(dns_client).to receive(:fetch_all).and_return([])
      expect(dns_client).not_to receive(:create_change)
      expect(dns_client).not_to receive(:delete_managed_zone)
      nx.release_private_dns_zone
      expect(other.reload.private_dns_zone_id).to eq zone.id
    end

    it "leaves a managed zone that still holds records of another owner and tolerates one already gone" do
      zone.gcp_resource.update(managed_zone: "mz")
      allow(dns_client).to receive(:fetch_all).and_return([])
      expect(dns_client).to receive(:delete_managed_zone).and_raise(Google::Apis::ClientError.new("not empty", status_code: 400))
      expect_log("Leaving private managed zone with records of another owner", managed_zone: "mz")
      nx.release_private_dns_zone
      expect(PostgresIntegrationPrivateDnsZone.count).to eq 0

      ve2 = Prog::Postgres::PostgresVpcEndpointNexus.assemble(pg.id, service_name: service_name.sub("cell1", "cell3"), private_dns_zone: zone_name, dns_records: ["d.us-east1.p.gcp.clickhouse-dev.com"]).subject
      ve2.private_dns_zone.gcp_resource.update(managed_zone: "mz2")
      ve2.gcp_resource.update(address: "100.65.0.19")
      expect(dns_client).to receive(:delete_managed_zone).and_raise(Google::Apis::ClientError.new("gone", status_code: 404))
      described_class.new(ve2.strand).release_private_dns_zone
      expect(PostgresIntegrationPrivateDnsZone.count).to eq 0

      ve3 = Prog::Postgres::PostgresVpcEndpointNexus.assemble(pg.id, service_name: service_name.sub("cell1", "cell4"), private_dns_zone: zone_name, dns_records: ["e.us-east1.p.gcp.clickhouse-dev.com"]).subject
      ve3.private_dns_zone.gcp_resource.update(managed_zone: "mz3")
      expect(dns_client).to receive(:delete_managed_zone).and_raise(Google::Apis::ClientError.new("forbidden", status_code: 403))
      expect { described_class.new(ve3.strand).release_private_dns_zone }.to raise_error(Google::Apis::ClientError)
    end

    it "needs no DNS calls when the managed zone was never created" do
      expect(dns_client).not_to receive(:fetch_all)
      nx.release_private_dns_zone
      expect(PostgresIntegrationPrivateDnsZone.count).to eq 0
    end
  end
end
