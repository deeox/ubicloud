# frozen_string_literal: true

# Fixtures for the PostgreSQL VPC endpoint specs, kept out of
# spec/common/postgres.rb so the fork does not touch that upstream file.
# Specs that need them require this file explicitly.
module PostgresVpcEndpointTestHelpers
  # An AWS resource whose subnet already has its VPC, split security groups
  # and one subnet per AZ, as VpcNexus leaves them.
  def create_aws_postgres_resource(project:, azs: %w[a b])
    location = Location.create(name: "us-west-2", provider: "aws", project_id: project.id, display_name: "aws-us-west-2", ui_name: "AWS US West 2", visible: true)
    LocationCredentialAws.create_with_id(location, access_key: "stubbed-akid", secret_key: "stubbed-secret")
    azs.each_with_index { |az, i| LocationAz.create(location_id: location.id, az:, zone_id: "usw2-az#{i + 1}") }
    ps = Prog::Vnet::SubnetNexus.assemble(project.id, name: "pg-subnet", location_id: location.id).subject
    ps_aws = ps.private_subnet_aws_resource
    ps_aws.update(vpc_id: "vpc-0123456789abcdefg", mgmt_security_group_id: "sg-mgmt", user_security_group_id: "sg-user")
    ps_aws.aws_subnets.each { it.update(subnet_id: "subnet-#{it.az_suffix}") }
    pg = create_postgres_resource(project:, location_id: location.id)
    pg.update(private_subnet_id: ps.id)
    pg
  end

  # A GCP resource whose subnet and VPC exist, as SubnetNexus and VpcNexus
  # leave them.
  def create_gcp_postgres_resource(project:)
    location = Location.create(name: "gcp-us-central1", provider: "gcp", project_id: project.id, display_name: "gcp-us-central1", ui_name: "GCP US Central 1", visible: true)
    LocationCredentialGcp.create_with_id(location, project_id: "test-gcp-project", service_account_email: "test@test-gcp-project.iam.gserviceaccount.com", credentials_json: "{}")
    ps = Prog::Vnet::SubnetNexus.assemble(project.id, name: "pg-subnet", location_id: location.id).subject
    ps.strand.update(label: "wait")
    GcpVpc.create(project_id: project.id, location_id: location.id, name: "ubicloud-#{project.ubid}-#{location.ubid}",
      network_self_link: "https://www.googleapis.com/compute/v1/projects/test-gcp-project/global/networks/12345").add_private_subnet(ps)
    pg = create_postgres_resource(project:, location_id: location.id)
    pg.update(private_subnet_id: ps.id)
    pg
  end

  # A representative server for a GCP resource. Its VM is placed on metal,
  # since the test GCP location has no billing rates for VMs; the routes
  # only need the server's strand and timeline.
  def create_gcp_postgres_server(resource)
    vm = Prog::Vm::Nexus.assemble_with_sshable(resource.project_id, location_id: Location::HETZNER_FSN1_ID).subject
    timeline = create_postgres_timeline(location_id: resource.location_id)
    server = PostgresServer.create(timeline:, resource:, vm_id: vm.id, is_representative: true, synchronization_status: "ready", timeline_access: "push", version: PostgresResource.default_version)
    Strand.create_with_id(server, prog: "Postgres::PostgresServerNexus", label: "start")
    server
  end
end

RSpec.configure do |config|
  config.include PostgresVpcEndpointTestHelpers
end
