# frozen_string_literal: true

require_relative "../spec_helper"
require_relative "../../../common/postgres_vpc_endpoint"

RSpec.describe Prog::Postgres::Aws::VpcEndpointNexus do
  subject(:nx) { described_class.new(st) }

  let(:project) { Project.create(name: "test-project") }
  let(:pg) { create_aws_postgres_resource(project:) }
  let(:service_name) { "com.amazonaws.vpce.us-west-2.vpce-svc-0123456789abcdef0" }
  let(:zone_name) { "vpce.clickhouse-dev.com" }
  let(:records) { ["a.vpce.clickhouse-dev.com", "01.b.vpce.clickhouse-dev.com"] }
  let(:st) { Prog::Postgres::PostgresVpcEndpointNexus.assemble(pg.id, service_name:, private_dns_zone: zone_name, dns_records: records) }
  let(:ve) { st.subject }
  let(:aws) { ve.aws_resource }
  let(:zone) { ve.private_dns_zone }
  let(:ec2) { Aws::EC2::Client.new(stub_responses: true) }
  let(:route53) { Aws::Route53::Client.new(stub_responses: true) }
  let(:vpc_endpoint_id) { "vpce-0123456789abcdef0" }
  let(:dns_name) { "vpce-0123456789abcdef0-abcd.vpce-svc-0123456789abcdef0.us-west-2.vpce.amazonaws.com" }

  before do
    credentials = Aws::Credentials.new("stubbed-akid", "stubbed-secret")
    allow(Aws::Credentials).to receive(:new).with("stubbed-akid", "stubbed-secret").and_return(credentials)
    allow(Aws::EC2::Client).to receive(:new).with(credentials:, region: "us-west-2").and_return(ec2)
    allow(Aws::Route53::Client).to receive(:new).with(credentials:, region: "us-west-2").and_return(route53)
    allow(Clog).to receive(:emit).and_call_original
  end

  def expect_log(message, **details)
    expect(Clog).to receive(:emit).with(message, [ve, {vpc_endpoint: hash_including(details)}]).and_call_original
  end

  def semaphore_count(name, strand_id: ve.id)
    Semaphore.where(strand_id:, name:).count
  end

  def bare_nexus
    described_class.new(Prog::Postgres::PostgresVpcEndpointNexus.assemble(pg.id, service_name: service_name.sub("0", "1")))
  end

  def stub_endpoint(state, dns_entries: [])
    ec2.stub_responses(:describe_vpc_endpoints, vpc_endpoints: [{vpc_endpoint_id:, state:, dns_entries:}])
  end

  def cname(name, ttl, value)
    {name: "#{name}.", type: "CNAME", ttl:, resource_records: [{value:}]}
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
      expect(ve.dns_record_names).to eq []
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
    it "registers a deadline and hops to the security group" do
      expect(nx).to receive(:register_deadline).with("wait", 15 * 60, message: "provision the VPC endpoint")
      expect { nx.start }.to hop("create_security_group")
    end
  end

  describe "#create_security_group" do
    let(:group_name) { "aws-us-west-2-#{ve.ubid}-vpce" }

    before { ec2.stub_responses(:create_security_group, group_id: "sg-vpce") }

    it "creates the group and records it" do
      expect(ec2).to receive(:create_security_group).with({
        group_name:,
        description: "VPC endpoint security group for #{ve.ubid}",
        vpc_id: "vpc-0123456789abcdefg",
        tag_specifications: Util.aws_tag_specifications("security-group", ve.ubid, postgres_resource: pg.ubid),
      }).and_call_original
      expect_log("Created endpoint security group", security_group_id: "sg-vpce")
      expect { nx.create_security_group }.to hop("authorize_security_group_ingress")
      expect(aws.reload.security_group_id).to eq "sg-vpce"
    end

    it "adopts a group a crashed run already created" do
      ec2.stub_responses(:create_security_group, "InvalidGroupDuplicate")
      ec2.stub_responses(:describe_security_groups, security_groups: [{group_id: "sg-earlier", group_name:}])
      expect(ec2).to receive(:describe_security_groups).with({filters: [{name: "group-name", values: [group_name]}, {name: "vpc-id", values: ["vpc-0123456789abcdefg"]}]}).and_call_original
      expect { nx.create_security_group }.to hop("authorize_security_group_ingress")
      expect(aws.reload.security_group_id).to eq "sg-earlier"
    end

    it "moves on when the group is already recorded" do
      aws.update(security_group_id: "sg-recorded")
      expect(ec2).not_to receive(:create_security_group)
      expect { nx.create_security_group }.to hop("authorize_security_group_ingress")
    end
  end

  describe "#authorize_security_group_ingress" do
    before do
      aws.update(security_group_id: "sg-vpce")
      ec2.stub_responses(:authorize_security_group_ingress)
    end

    it "admits the database VMs' groups" do
      expect(ec2).to receive(:authorize_security_group_ingress).with({
        group_id: "sg-vpce",
        ip_permissions: [{ip_protocol: "-1", user_id_group_pairs: [{group_id: "sg-user"}, {group_id: "sg-mgmt"}]}],
      }).and_call_original
      expect_log("Authorized endpoint security group ingress", security_group_id: "sg-vpce", source_security_group_ids: ["sg-user", "sg-mgmt"])
      expect { nx.authorize_security_group_ingress }.to hop("create_endpoint")
    end

    it "tolerates an existing rule, with one source on a legacy subnet" do
      pg.private_subnet.private_subnet_aws_resource.update(mgmt_security_group_id: "sg-user")
      ec2.stub_responses(:authorize_security_group_ingress, "InvalidPermissionDuplicate")
      expect(ec2).to receive(:authorize_security_group_ingress).with({
        group_id: "sg-vpce",
        ip_permissions: [{ip_protocol: "-1", user_id_group_pairs: [{group_id: "sg-user"}]}],
      }).and_call_original
      expect { nx.authorize_security_group_ingress }.to hop("create_endpoint")
    end
  end

  describe "#create_endpoint" do
    before do
      aws.update(security_group_id: "sg-vpce")
      ec2.stub_responses(:describe_vpc_endpoint_services, service_details: [{service_name:, availability_zones: ["us-west-2a"]}])
      ec2.stub_responses(:create_vpc_endpoint, vpc_endpoint: {vpc_endpoint_id:, state: "pendingAcceptance"})
    end

    it "creates the endpoint in the AZs the service serves and records it" do
      expect(ec2).to receive(:describe_vpc_endpoint_services).with({service_names: [service_name]}).and_call_original
      expect(ec2).to receive(:create_vpc_endpoint).with({
        vpc_endpoint_type: "Interface",
        vpc_id: "vpc-0123456789abcdefg",
        service_name:,
        subnet_ids: ["subnet-a"],
        security_group_ids: ["sg-vpce"],
        private_dns_enabled: false,
        tag_specifications: Util.aws_tag_specifications("vpc-endpoint", ve.ubid, postgres_resource: pg.ubid),
        client_token: ve.ubid,
      }).and_call_original
      expect_log("Created VPC endpoint", vpc_endpoint_id:, aws_state: "pendingAcceptance", subnet_ids: ["subnet-a"], service_region: "us-west-2", cross_region: false)
      expect { nx.create_endpoint }.to hop("wait_endpoint")

      aws.reload
      expect(aws.vpc_endpoint_id).to eq vpc_endpoint_id
      expect(aws.vpc_endpoint_state).to eq "pendingAcceptance"
      expect(aws.subnet_ids.to_a).to eq ["subnet-a"]
    end

    it "fails when no AZ of the VPC serves the service" do
      ec2.stub_responses(:describe_vpc_endpoint_services, service_details: [{service_name:, availability_zones: ["us-west-2c"]}])
      expect(ec2).not_to receive(:create_vpc_endpoint)
      expect_log("VPC endpoint failed", error: "The service is not available in any availability zone of the database's VPC", detail: nil, label: "start")
      expect { nx.create_endpoint }.to hop("failed")

      ve.reload
      expect(ve.state).to eq "failed"
      expect(ve.error).to eq "The service is not available in any availability zone of the database's VPC"
      expect(Page.active.for_resource(ve.id).count).to eq 1
    end

    it "fails on an AWS error, keeping the raw message out of the customer-visible error" do
      ec2.stub_responses(:create_vpc_endpoint, "InvalidServiceName")
      expect_log("VPC endpoint failed", error: "AWS refused the endpoint request (InvalidServiceName)", detail: "stubbed-response-error-message")
      expect { nx.create_endpoint }.to hop("failed")
      ve.reload
      expect(ve.state).to eq "failed"
      expect(ve.error).to eq "AWS refused the endpoint request (InvalidServiceName)"
      expect(aws.reload.vpc_endpoint_id).to be_nil
      expect(Page.active.for_resource(ve.id).first.details["detail"]).to eq "stubbed-response-error-message"
    end

    it "lets throttling propagate so the strand retries" do
      ec2.stub_responses(:create_vpc_endpoint, "RequestLimitExceeded")
      expect { nx.create_endpoint }.to raise_error(Aws::EC2::Errors::RequestLimitExceeded)
      expect(ve.reload.state).to eq "creating"
    end

    it "uses a fresh client token for a replacement endpoint" do
      refresh_frame(nx, new_values: {"create_attempt" => 2})
      expect(ec2).to receive(:create_vpc_endpoint).with(hash_including(client_token: "#{ve.ubid}-2")).and_call_original
      expect { nx.create_endpoint }.to hop("wait_endpoint")
    end

    it "skips creation when the endpoint is already recorded" do
      aws.update(vpc_endpoint_id: "vpce-existing")
      expect(ec2).not_to receive(:create_vpc_endpoint)
      expect { nx.create_endpoint }.to hop("wait_endpoint")
    end

    context "with a cross-region service" do
      let(:service_name) { "com.amazonaws.vpce.eu-west-1.vpce-svc-0123456789abcdef0" }

      it "uses every subnet of the VPC without asking about zones, since cross-region access needs no zone alignment" do
        expect(ec2).not_to receive(:describe_vpc_endpoint_services)
        params = nil
        expect(ec2).to receive(:create_vpc_endpoint).and_wrap_original do |m, p|
          params = p
          m.call(p)
        end
        expect { nx.create_endpoint }.to hop("wait_endpoint")
        expect(params[:service_region]).to eq "eu-west-1"
        expect(params[:subnet_ids]).to contain_exactly("subnet-a", "subnet-b")
        expect(aws.reload.subnet_ids.to_a).to contain_exactly("subnet-a", "subnet-b")
      end
    end
  end

  describe "#wait_endpoint" do
    before { aws.update(vpc_endpoint_id:) }

    it "waits for acceptance without a deadline, logging the transition once" do
      stub_endpoint("pendingAcceptance")
      expect(nx).to receive(:unregister_deadline).with("wait").once
      expect_log("VPC endpoint waits for the producer to accept the connection", vpc_endpoint_id:)
      expect { nx.wait_endpoint }.to nap(60)
      expect(ve.reload.state).to eq "pending_acceptance"
      expect(aws.reload.vpc_endpoint_state).to eq "pendingAcceptance"

      expect { nx.wait_endpoint }.to nap(60)
    end

    it "polls while pending" do
      stub_endpoint("pending")
      expect { nx.wait_endpoint }.to nap(10)
    end

    it "records the regional DNS name and moves on to private DNS when available" do
      stub_endpoint("available", dns_entries: [{dns_name:, hosted_zone_id: "Z2"}, {dns_name: "zonal.#{dns_name}", hosted_zone_id: "Z2"}])
      Prog::PageNexus.assemble("earlier failure", [described_class::PAGE_TAG, ve.ubid], ve.ubid, resource_id: ve.id)
      expect_log("VPC endpoint is available", vpc_endpoint_id:, dns_name:)
      expect { nx.wait_endpoint }.to hop("ensure_private_dns")

      expect(aws.reload.dns_name).to eq dns_name
      expect(ve.reload.state).to eq "available"
      expect(ve.error).to be_nil
      expect(Semaphore.where(name: "resolve").count).to eq 1
    end

    it "fails when the producer rejected it" do
      stub_endpoint("rejected")
      expect { nx.wait_endpoint }.to hop("failed")
      expect(ve.reload.error).to eq "The endpoint is rejected"
    end

    it "fails when the endpoint is gone" do
      ec2.stub_responses(:describe_vpc_endpoints, "InvalidVpcEndpointId.NotFound")
      expect { nx.wait_endpoint }.to hop("failed")
      expect(ve.reload.error).to eq "The endpoint no longer exists in AWS"
    end
  end

  describe "#ensure_private_dns" do
    before { aws.update(dns_name:) }

    it "hops to wait without a zone" do
      expect(route53).not_to receive(:list_hosted_zones_by_vpc)
      expect { bare_nexus.ensure_private_dns }.to hop("wait")
    end

    it "adopts a same-name zone on the VPC, upserts the records and drops stale ones" do
      route53.stub_responses(:list_hosted_zones_by_vpc, max_items: 100, hosted_zone_summaries: [
        {hosted_zone_id: "ZOTHER", name: "other.clickhouse-dev.com.", owner: {}},
        {hosted_zone_id: "ZADOPT", name: "vpce.clickhouse-dev.com.", owner: {}},
      ])
      route53.stub_responses(:list_resource_record_sets, is_truncated: false, max_items: 100, resource_record_sets: [
        cname("a.vpce.clickhouse-dev.com", 300, dns_name),
        cname("stale.vpce.clickhouse-dev.com", 60, dns_name),
        cname("foreign.vpce.clickhouse-dev.com", 300, "elsewhere.example.net"),
        {name: "vpce.clickhouse-dev.com.", type: "NS", ttl: 172800, resource_records: [{value: "ns-1.awsdns.example."}]},
      ])
      expect(route53).not_to receive(:create_hosted_zone)
      expect_log("Adopted private hosted zone already on the VPC", zone: zone_name, hosted_zone_id: "ZADOPT", vpc_id: "vpc-0123456789abcdefg")
      expect_log("Applied private DNS records", hosted_zone_id: "ZADOPT", upserted: records, deleted: ["stale.vpce.clickhouse-dev.com"], target: dns_name)
      expect(route53).to receive(:change_resource_record_sets).with({hosted_zone_id: "ZADOPT", change_batch: {changes: [
        {action: "UPSERT", resource_record_set: cname("a.vpce.clickhouse-dev.com", 300, dns_name)},
        {action: "UPSERT", resource_record_set: cname("01.b.vpce.clickhouse-dev.com", 300, dns_name)},
        {action: "DELETE", resource_record_set: cname("stale.vpce.clickhouse-dev.com", 60, dns_name)},
      ]}}).and_call_original
      expect { nx.ensure_private_dns }.to hop("wait")
      expect(zone.aws_resource.reload.hosted_zone_id).to eq "ZADOPT"
    end

    it "refuses a zone whose record at a desired name is not a CNAME" do
      zone.aws_resource.update(hosted_zone_id: "ZADOPT")
      route53.stub_responses(:list_resource_record_sets, is_truncated: false, max_items: 100, resource_record_sets: [
        {name: "a.vpce.clickhouse-dev.com.", type: "A", ttl: 300, resource_records: [{value: "10.0.0.1"}]},
        cname("01.b.vpce.clickhouse-dev.com", 300, "elsewhere.example.net"),
      ])
      expect(route53).not_to receive(:change_resource_record_sets)
      error = "Private DNS zone #{zone_name} already holds records this endpoint cannot take over: a.vpce.clickhouse-dev.com (A)"
      expect_log("VPC endpoint failed", error:)
      expect { nx.ensure_private_dns }.to hop("failed")
      expect(ve.reload.error).to eq error
    end

    it "creates the zone when the VPC has none of that name" do
      route53.stub_responses(:list_hosted_zones_by_vpc, hosted_zone_summaries: [], max_items: 100)
      route53.stub_responses(:create_hosted_zone,
        hosted_zone: {id: "/hostedzone/ZNEW", name: "vpce.clickhouse-dev.com.", caller_reference: zone.ubid},
        change_info: {id: "/change/C1", status: "PENDING", submitted_at: Time.now},
        delegation_set: {name_servers: ["ns-1.awsdns.example."]},
        location: "https://route53.amazonaws.com/2013-04-01/hostedzone/ZNEW")
      route53.stub_responses(:list_resource_record_sets, resource_record_sets: [], is_truncated: false, max_items: 100)
      expect(route53).to receive(:create_hosted_zone).with({
        name: zone_name,
        caller_reference: zone.ubid,
        vpc: {vpc_region: "us-west-2", vpc_id: "vpc-0123456789abcdefg"},
        hosted_zone_config: {private_zone: true, comment: "PostgreSQL #{pg.ubid} private endpoints"},
      }).and_call_original
      expect(route53).to receive(:change_resource_record_sets).with(hash_including(hosted_zone_id: "ZNEW")).and_call_original
      expect_log("Created private hosted zone", zone: zone_name, hosted_zone_id: "ZNEW")
      expect { nx.ensure_private_dns }.to hop("wait")
      expect(zone.aws_resource.reload.hosted_zone_id).to eq "ZNEW"
    end

    it "reuses a recorded hosted zone" do
      zone.aws_resource.update(hosted_zone_id: "ZREC")
      route53.stub_responses(:list_resource_record_sets, resource_record_sets: [], is_truncated: false, max_items: 100)
      expect(route53).not_to receive(:list_hosted_zones_by_vpc)
      expect(route53).to receive(:change_resource_record_sets).with(hash_including(hosted_zone_id: "ZREC")).and_call_original
      expect { nx.ensure_private_dns }.to hop("wait")
    end
  end

  describe "#wait" do
    before { aws.update(vpc_endpoint_id:) }

    it "applies record changes when asked" do
      ve.incr_update_dns_records
      expect { nx.wait }.to hop("ensure_private_dns")
      expect(semaphore_count("update_dns_records")).to eq 0
    end

    it "re-checks the endpoint when asked" do
      ve.incr_refresh_state
      expect { nx.wait }.to hop("wait_endpoint")
      expect(semaphore_count("refresh_state")).to eq 0
    end

    it "refreshes the raw state, logging only a change, and sleeps" do
      stub_endpoint("available")
      expect_log("VPC endpoint state changed", from: nil, to: "available")
      expect { nx.wait }.to nap(60 * 60)
      expect(aws.reload.vpc_endpoint_state).to eq "available"

      expect(Clog).not_to receive(:emit).with("VPC endpoint state changed", anything)
      expect { nx.wait }.to nap(60 * 60)
    end

    it "fails when the endpoint stops being available" do
      stub_endpoint("deleted")
      expect { nx.wait }.to hop("failed")
      expect(ve.reload.error).to eq "The endpoint is deleted"
    end

    it "fails when the endpoint is gone" do
      ec2.stub_responses(:describe_vpc_endpoints, vpc_endpoints: [])
      expect { nx.wait }.to hop("failed")
      expect(ve.reload.error).to eq "The endpoint no longer exists in AWS"
    end
  end

  describe "#failed" do
    it "sleeps" do
      expect { nx.failed }.to nap(60 * 60)
    end

    it "retries from creation when asked" do
      ve.update(state: "failed", error: "not authorized")
      ve.incr_refresh_state
      expect(nx).to receive(:register_deadline).with("wait", 15 * 60, message: "recreate the failed VPC endpoint")
      expect(ec2).not_to receive(:delete_vpc_endpoints)
      expect_log("Retrying VPC endpoint creation", previous_error: "not authorized", vpc_endpoint_id: nil)
      expect { nx.failed }.to hop("create_endpoint")
      ve.reload
      expect(ve.state).to eq "creating"
      expect(ve.error).to be_nil
      expect(semaphore_count("refresh_state")).to eq 0
    end

    it "deletes an endpoint AWS left in a terminal state and waits for it before retrying with a new client token" do
      aws.update(vpc_endpoint_id:, vpc_endpoint_state: "rejected", dns_name:, subnet_ids: Sequel.pg_array(["subnet-a"], :text))
      ve.update(state: "failed", error: "The endpoint is rejected")
      ve.incr_refresh_state
      expect(nx).to receive(:register_deadline).with("wait", 15 * 60, message: "recreate the failed VPC endpoint")
      expect(ec2).to receive(:delete_vpc_endpoints).with({vpc_endpoint_ids: [vpc_endpoint_id]}).and_call_original
      expect { nx.failed }.to hop("wait_dead_endpoint")
      expect(ve.reload.state).to eq "creating"
      expect(aws.reload.vpc_endpoint_id).to eq vpc_endpoint_id
      expect(st.stack.first["create_attempt"]).to eq 1

      ve.update(state: "failed")
      ve.incr_refresh_state
      aws.update(vpc_endpoint_state: "failed")
      expect(ec2).to receive(:delete_vpc_endpoints).and_call_original
      expect { described_class.new(st).failed }.to hop("wait_dead_endpoint")
      expect(st.stack.first["create_attempt"]).to eq 2
    end

    it "keeps an endpoint that is still live when retrying" do
      aws.update(vpc_endpoint_id:, vpc_endpoint_state: "pendingAcceptance")
      ve.update(state: "failed", error: "The endpoint no longer exists in AWS")
      ve.incr_refresh_state
      expect(ec2).not_to receive(:delete_vpc_endpoints)
      expect { nx.failed }.to hop("create_endpoint")
      expect(aws.reload.vpc_endpoint_id).to eq vpc_endpoint_id
    end
  end

  describe "#wait_dead_endpoint" do
    before { aws.update(vpc_endpoint_id:, vpc_endpoint_state: "rejected", dns_name:, subnet_ids: Sequel.pg_array(["subnet-a"], :text)) }

    it "waits while AWS still shows the endpoint" do
      stub_endpoint("deleting")
      expect { nx.wait_dead_endpoint }.to nap(30)
      expect(aws.reload.vpc_endpoint_id).to eq vpc_endpoint_id
    end

    it "forgets the endpoint once AWS reports it deleted" do
      stub_endpoint("deleted")
      expect { nx.wait_dead_endpoint }.to hop("create_endpoint")
      aws.reload
      expect(aws.vpc_endpoint_id).to be_nil
      expect(aws.vpc_endpoint_state).to be_nil
      expect(aws.dns_name).to be_nil
      expect(aws.subnet_ids.to_a).to eq []
    end

    it "forgets the endpoint once AWS no longer knows it" do
      ec2.stub_responses(:describe_vpc_endpoints, "InvalidVpcEndpointIdNotFound")
      expect { nx.wait_dead_endpoint }.to hop("create_endpoint")
      expect(aws.reload.vpc_endpoint_id).to be_nil
    end
  end

  describe "#destroy" do
    it "marks the endpoint deleting and starts with the records" do
      ve.incr_destroy
      expect(nx).to receive(:register_deadline).with(nil, 10 * 60, message: "finish destroying")
      expect_log("Destroying VPC endpoint", vpc_endpoint_id: nil)
      expect { nx.destroy }.to hop("delete_dns_records")
      expect(ve.reload.state).to eq "deleting"
      expect(semaphore_count("destroy")).to eq 0
    end
  end

  describe "#delete_dns_records" do
    it "releases the zone and moves on" do
      expect { nx.delete_dns_records }.to hop("delete_endpoint")
      expect(ve.reload.private_dns_zone_id).to be_nil
      expect(PostgresIntegrationPrivateDnsZone.count).to eq 0
    end

    it "moves on without a zone" do
      expect(route53).not_to receive(:list_resource_record_sets)
      expect { bare_nexus.delete_dns_records }.to hop("delete_endpoint")
    end
  end

  describe "#delete_endpoint" do
    it "deletes the recorded endpoint" do
      aws.update(vpc_endpoint_id:)
      expect(ec2).to receive(:delete_vpc_endpoints).with({vpc_endpoint_ids: [vpc_endpoint_id]}).and_call_original
      expect { nx.delete_endpoint }.to hop("wait_endpoint_gone")
    end

    it "has nothing to delete when none was created" do
      expect(ec2).not_to receive(:delete_vpc_endpoints)
      expect { nx.delete_endpoint }.to hop("wait_endpoint_gone")
    end
  end

  describe "#wait_endpoint_gone" do
    it "waits while the endpoint still exists" do
      aws.update(vpc_endpoint_id:)
      stub_endpoint("deleting")
      expect { nx.wait_endpoint_gone }.to nap(10)
    end

    it "moves on to the security group once the endpoint is deleted" do
      aws.update(vpc_endpoint_id:)
      stub_endpoint("deleted")
      expect { nx.wait_endpoint_gone }.to hop("delete_security_group")
    end

    it "moves on when AWS no longer knows the endpoint" do
      aws.update(vpc_endpoint_id:)
      ec2.stub_responses(:describe_vpc_endpoints, "InvalidVpcEndpointId.NotFound")
      expect { nx.wait_endpoint_gone }.to hop("delete_security_group")
    end

    it "moves on when no endpoint was created" do
      expect(ec2).not_to receive(:describe_vpc_endpoints)
      expect { nx.wait_endpoint_gone }.to hop("delete_security_group")
    end
  end

  describe "#delete_security_group" do
    it "deletes the group, resolves pages and removes the row" do
      aws.update(security_group_id: "sg-vpce")
      Prog::PageNexus.assemble("earlier failure", [described_class::PAGE_TAG, ve.ubid], ve.ubid, resource_id: ve.id)
      expect(ec2).to receive(:delete_security_group).with({group_id: "sg-vpce"}).and_call_original
      expect_log("Deleted endpoint security group", security_group_id: "sg-vpce")
      expect { nx.delete_security_group }.to exit({"msg" => "vpc endpoint destroyed"})
      expect(PostgresVpcEndpoint[ve.id]).to be_nil
      expect(PostgresVpcEndpointAwsResource[ve.id]).to be_nil
      expect(Semaphore.where(name: "resolve").count).to eq 1
    end

    it "waits while an interface still uses the group" do
      aws.update(security_group_id: "sg-vpce")
      ec2.stub_responses(:delete_security_group, "DependencyViolation")
      expect { nx.delete_security_group }.to nap(10)
      expect(PostgresVpcEndpoint[ve.id]).not_to be_nil
    end

    it "removes the row when AWS no longer knows the group" do
      aws.update(security_group_id: "sg-vpce")
      ec2.stub_responses(:delete_security_group, "InvalidGroup.NotFound")
      expect { nx.delete_security_group }.to exit({"msg" => "vpc endpoint destroyed"})
      expect(PostgresVpcEndpoint[ve.id]).to be_nil
    end

    it "removes the row when no group was created" do
      id = ve.id
      expect(ec2).not_to receive(:delete_security_group)
      expect { nx.delete_security_group }.to exit({"msg" => "vpc endpoint destroyed"})
      expect(PostgresVpcEndpoint[id]).to be_nil
    end
  end

  describe "#release_private_dns_zone" do
    before { aws.update(dns_name:) }

    it "removes the endpoint's records and the zone when it was the last user" do
      zone.aws_resource.update(hosted_zone_id: "Z1")
      route53.stub_responses(:list_resource_record_sets, is_truncated: false, max_items: 100, resource_record_sets: [
        cname("a.vpce.clickhouse-dev.com", 300, dns_name),
        cname("foreign.vpce.clickhouse-dev.com", 300, "elsewhere.example.net"),
      ])
      expect(route53).to receive(:change_resource_record_sets).with({hosted_zone_id: "Z1", change_batch: {changes: [
        {action: "DELETE", resource_record_set: cname("a.vpce.clickhouse-dev.com", 300, dns_name)},
      ]}}).and_call_original
      expect(route53).to receive(:delete_hosted_zone).with({id: "Z1"}).and_call_original
      expect_log("Removed private DNS records", zone: zone_name, hosted_zone_id: "Z1", deleted: ["a.vpce.clickhouse-dev.com"])
      expect_log("Deleted private hosted zone", hosted_zone_id: "Z1")
      expect_log("Released private DNS zone", zone: zone_name, hosted_zone_id: "Z1", zone_deleted: true)
      nx.release_private_dns_zone

      ve.reload
      expect(ve.private_dns_zone_id).to be_nil
      expect(ve.dns_record_names).to eq []
      expect(PostgresIntegrationPrivateDnsZone.count).to eq 0
    end

    it "keeps the zone while another endpoint uses it" do
      other = Prog::Postgres::PostgresVpcEndpointNexus.assemble(pg.id, service_name: service_name.sub("0", "1"), private_dns_zone: zone_name, dns_records: ["c.vpce.clickhouse-dev.com"]).subject
      zone.aws_resource.update(hosted_zone_id: "Z1")
      route53.stub_responses(:list_resource_record_sets, resource_record_sets: [], is_truncated: false, max_items: 100)
      expect(route53).not_to receive(:change_resource_record_sets)
      expect(route53).not_to receive(:delete_hosted_zone)
      nx.release_private_dns_zone

      expect(ve.reload.private_dns_zone_id).to be_nil
      expect(other.reload.private_dns_zone_id).to eq zone.id
      expect(zone.aws_resource.reload.hosted_zone_id).to eq "Z1"
    end

    it "leaves a hosted zone that still holds records of another owner" do
      zone.aws_resource.update(hosted_zone_id: "Z1")
      route53.stub_responses(:list_resource_record_sets, resource_record_sets: [], is_truncated: false, max_items: 100)
      route53.stub_responses(:delete_hosted_zone, "HostedZoneNotEmpty")
      expect_log("Leaving private hosted zone with records of another owner", hosted_zone_id: "Z1")
      nx.release_private_dns_zone
      expect(PostgresIntegrationPrivateDnsZone.count).to eq 0
    end

    it "tolerates a hosted zone AWS already deleted" do
      zone.aws_resource.update(hosted_zone_id: "Z1")
      route53.stub_responses(:list_resource_record_sets, resource_record_sets: [], is_truncated: false, max_items: 100)
      route53.stub_responses(:delete_hosted_zone, "NoSuchHostedZone")
      nx.release_private_dns_zone
      expect(PostgresIntegrationPrivateDnsZone.count).to eq 0
    end

    it "needs no AWS calls when the hosted zone was never created" do
      expect(route53).not_to receive(:list_resource_record_sets)
      expect(route53).not_to receive(:delete_hosted_zone)
      nx.release_private_dns_zone
      expect(PostgresIntegrationPrivateDnsZone.count).to eq 0
    end
  end
end
