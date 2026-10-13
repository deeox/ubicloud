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
end

RSpec.configure do |config|
  config.include PostgresVpcEndpointTestHelpers
end
