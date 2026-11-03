# frozen_string_literal: true

require_relative "../spec_helper"
require_relative "../../../common/postgres_vpc_endpoint"

RSpec.describe Clover, "postgres vpc-endpoint" do
  let(:user) { create_account }
  let(:project) { user.create_project_with_default_policy("project-1") }
  let(:pg) do
    pg = create_aws_postgres_resource(project:)
    create_postgres_server(resource: pg)
    pg
  end
  let(:service_name) { "com.amazonaws.vpce.us-west-2.vpce-svc-0123456789abcdef0" }
  let(:networking_path) { "#{project.path}#{pg.path}/networking" }

  def assemble(**kwargs)
    Prog::Postgres::PostgresVpcEndpointNexus.assemble(pg.id, service_name:, **kwargs).subject
  end

  def semaphore_count(ve, name)
    Semaphore.where(strand_id: ve.id, name:).count
  end

  before do
    login(user.email)
    project.set_ff_postgres_vpc_endpoint(true)
  end

  it "lists Private Service Connect endpoints of a GCP database" do
    gcp_pg = create_gcp_postgres_resource(project:)
    create_gcp_postgres_server(gcp_pg)
    ve = Prog::Postgres::PostgresVpcEndpointNexus.assemble(gcp_pg.id, service_name: "projects/chc-cell/regions/us-east1/serviceAttachments/chc-cell1").subject
    ve.gcp_resource.update(psc_connection_id: "123456789", address: "100.65.0.2")

    visit "#{project.path}#{gcp_pg.path}/networking"
    expect(page).to have_content "Private Service Connect endpoints"
    within("#vpc-endpoint-#{ve.ubid}") do
      expect(page).to have_content "us-east1"
      expect(page).to have_content "cross-region"
      expect(page).to have_content "123456789"
      expect(page).to have_content "Address"
      expect(page).to have_content "100.65.0.2"
    end
    expect(page).to have_field("service_name", placeholder: "projects/my-project/regions/us-east1/serviceAttachments/my-service")
  end

  it "hides the section when the feature flag is off" do
    project.set_ff_postgres_vpc_endpoint(false)
    visit networking_path
    expect(page.title).to eq "Ubicloud - #{pg.name}"
    expect(page).to have_no_content "Private Endpoints"
  end

  it "lists endpoints with their state, endpoint id and private DNS" do
    ve = assemble(private_dns_zone: "vpce.clickhouse-dev.com", dns_records: ["a.vpce.clickhouse-dev.com"])
    ve.aws_resource.update(vpc_endpoint_id: "vpce-0123456789abcdef0", dns_name: "vpce-0123456789abcdef0-abcd.vpce-svc-0123456789abcdef0.us-west-2.vpce.amazonaws.com")
    ve.update(state: "failed", error: "The endpoint is rejected")
    cross = assemble(service_name: "com.amazonaws.vpce.eu-west-1.vpce-svc-0123456789abcdef0")

    visit networking_path
    expect(page).to have_content "Private Endpoints"
    within("#vpc-endpoint-#{ve.ubid}") do
      expect(page).to have_content service_name
      expect(page).to have_content "failed"
      expect(page).to have_content "The endpoint is rejected"
      expect(page).to have_content "vpce-0123456789abcdef0"
      expect(page).to have_content "DNS name"
      expect(page).to have_content "vpce-0123456789abcdef0-abcd.vpce-svc-0123456789abcdef0.us-west-2.vpce.amazonaws.com"
      expect(page).to have_content "vpce.clickhouse-dev.com"
      expect(page).to have_content "a.vpce.clickhouse-dev.com"
      expect(page).to have_button "Remove private DNS"
    end
    within("#vpc-endpoint-#{ve.ubid}") do
      expect(page).to have_content "us-west-2"
      expect(page).to have_no_content "cross-region"
    end
    within("#vpc-endpoint-#{cross.ubid}") do
      expect(page).to have_content "eu-west-1"
      expect(page).to have_content "cross-region"
      expect(page).to have_content "pending"
      expect(page).to have_no_button "Remove private DNS"
    end
  end

  it "creates an endpoint from the form" do
    visit networking_path
    fill_in "service_name", with: service_name
    fill_in "private_dns_zone", with: "VPCE.clickhouse-dev.com"
    fill_in "dns_records", with: "a.vpce.clickhouse-dev.com\n01.b.vpce.clickhouse-dev.com\n"
    click_button "Create"

    expect(page).to have_flash_notice("VPC endpoint is being created")
    ve = pg.vpc_endpoints.first
    expect(ve.service_name).to eq service_name
    expect(ve.private_dns_zone.name).to eq "vpce.clickhouse-dev.com"
    expect(ve.dns_record_names).to eq ["a.vpce.clickhouse-dev.com", "01.b.vpce.clickhouse-dev.com"]
  end

  it "creates a plain endpoint when zone and records are left empty" do
    visit networking_path
    fill_in "service_name", with: service_name
    click_button "Create"

    expect(page).to have_flash_notice("VPC endpoint is being created")
    ve = pg.vpc_endpoints.first
    expect(ve.private_dns_zone_id).to be_nil
    expect(ve.dns_record_names).to eq []
  end

  it "shows validation errors on the networking tab" do
    visit networking_path
    fill_in "service_name", with: "vpce-svc-0123456789abcdef0"
    click_button "Create"

    expect(page).to have_flash_error("Validation failed for following fields: service_name")
    expect(page).to have_content "Must be an AWS endpoint service name"
    expect(pg.vpc_endpoints).to be_empty
  end

  it "offers a retry on a failed endpoint and a re-check while pending acceptance" do
    ve = assemble
    ve.update(state: "failed", error: "not authorized")
    visit networking_path
    click_button "Retry"

    expect(page).to have_flash_notice("The VPC endpoint is being checked again")
    expect(semaphore_count(ve, "refresh_state")).to eq 1

    ve.update(state: "pending_acceptance")
    visit networking_path
    expect(page).to have_button "Check again"

    ve.update(state: "available")
    visit networking_path
    expect(page).to have_no_button "Check again"
    expect(page).to have_no_button "Retry"
  end

  it "attaches private DNS to an endpoint after creation" do
    ve = assemble
    visit networking_path
    within("#vpc-endpoint-#{ve.ubid}") do
      fill_in "private-dns-zone-#{ve.ubid}", with: "VPCE.clickhouse-dev.com"
      fill_in "dns-records-#{ve.ubid}", with: "a.vpce.clickhouse-dev.com\n01.b.vpce.clickhouse-dev.com"
      click_button "Attach private DNS"
    end

    expect(page).to have_flash_notice("Private DNS is being applied to the VPC endpoint")
    ve.reload
    expect(ve.private_dns_zone.name).to eq "vpce.clickhouse-dev.com"
    expect(ve.dns_record_names).to eq ["a.vpce.clickhouse-dev.com", "01.b.vpce.clickhouse-dev.com"]
    expect(semaphore_count(ve, "update_dns_records")).to eq 1
  end

  it "updates the records of an endpoint's zone and refuses a different zone" do
    ve = assemble(private_dns_zone: "vpce.clickhouse-dev.com", dns_records: ["a.vpce.clickhouse-dev.com"])
    visit networking_path
    within("#vpc-endpoint-#{ve.ubid}") do
      expect(page).to have_field("private-dns-zone-#{ve.ubid}", with: "vpce.clickhouse-dev.com", readonly: true)
      fill_in "dns-records-#{ve.ubid}", with: "b.vpce.clickhouse-dev.com"
      click_button "Update records"
    end
    expect(page).to have_flash_notice("Private DNS is being applied to the VPC endpoint")
    expect(ve.reload.dns_record_names).to eq ["b.vpce.clickhouse-dev.com"]

    ve.update(dns_records: Sequel.pg_array(["b.vpce.clickhouse-dev.com"], :text))
    page.driver.post "#{project.path}#{pg.path}/vpc-endpoint/#{ve.ubid}/private-dns", {private_dns_zone: "other.clickhouse-dev.com", dns_records: "x.other.clickhouse-dev.com", _csrf: find("input[name=_csrf]", match: :first, visible: false).value}
    expect(page.status_code).to eq 400
    expect(ve.reload.private_dns_zone.name).to eq "vpce.clickhouse-dev.com"
  end

  it "requires records when attaching a zone from the form" do
    ve = assemble
    visit networking_path
    within("#vpc-endpoint-#{ve.ubid}") do
      fill_in "private-dns-zone-#{ve.ubid}", with: "vpce.clickhouse-dev.com"
      fill_in "dns-records-#{ve.ubid}", with: ""
      click_button "Attach private DNS"
    end

    expect(page).to have_flash_error("Validation failed for following fields: dns_records")
    expect(ve.reload.private_dns_zone_id).to be_nil
  end

  it "hides the private DNS form while a detach is in flight" do
    ve = assemble(private_dns_zone: "vpce.clickhouse-dev.com", dns_records: ["a.vpce.clickhouse-dev.com"])
    ve.incr_detach_private_dns_zone
    visit networking_path
    within("#vpc-endpoint-#{ve.ubid}") do
      expect(page).to have_no_field("private-dns-zone-#{ve.ubid}")
      expect(page).to have_no_button "Attach private DNS"
    end
  end

  it "removes private DNS from an endpoint" do
    ve = assemble(private_dns_zone: "vpce.clickhouse-dev.com", dns_records: ["a.vpce.clickhouse-dev.com"])
    visit networking_path
    click_button "Remove private DNS"

    expect(page).to have_flash_notice("Private DNS is being removed from the VPC endpoint")
    expect(semaphore_count(ve, "detach_private_dns_zone")).to eq 1

    visit networking_path
    expect(page).to have_no_button "Remove private DNS"
  end

  it "reports a detach already in progress" do
    ve = assemble(private_dns_zone: "vpce.clickhouse-dev.com", dns_records: ["a.vpce.clickhouse-dev.com"])
    visit networking_path
    ve.incr_detach_private_dns_zone
    click_button "Remove private DNS"

    expect(page).to have_flash_error("Validation failed for following fields: private_dns_zone")
    expect(semaphore_count(ve, "detach_private_dns_zone")).to eq 1
  end

  it "deletes an endpoint" do
    ve = assemble
    visit networking_path
    find("#vpc-endpoint-#{ve.ubid} .delete-btn").click

    expect(page).to have_flash_notice("VPC endpoint is being deleted")
    expect(semaphore_count(ve, "destroy")).to eq 1
  end

  it "offers no forms without edit permission" do
    assemble
    AccessControlEntry.dataset.destroy
    AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Postgres:view"])
    visit networking_path

    expect(page).to have_content service_name
    expect(page).to have_no_button "Create"
    expect { find ".delete-btn" }.to raise_error Capybara::ElementNotFound
  end
end
