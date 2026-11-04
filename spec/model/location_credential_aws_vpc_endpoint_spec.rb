# frozen_string_literal: true

require_relative "spec_helper"

# The Route53 client added for PostgreSQL VPC endpoints; kept apart from
# location_credential_aws_spec.rb, which is an upstream file.
RSpec.describe LocationCredentialAws do # rubocop:disable RSpec/SpecFilePathFormat
  let(:location) { Location.create(name: "test-location", display_name: "display-name", ui_name: "ui-name", visible: true, provider: "aws") }
  let(:location_credential_aws) { described_class.create_with_id(location, assume_role: "assume-role") }

  it "builds one Route53 client in the location's region" do
    credentials = Aws::Credentials.new("stubbed-akid", "stubbed-secret")
    allow(Aws::AssumeRoleCredentials).to receive(:new).and_return(credentials)
    route53 = Aws::Route53::Client.new(stub_responses: true)
    expect(Aws::Route53::Client).to receive(:new).with(region: "test-location", credentials:).and_return(route53).once
    expect(location_credential_aws.route53_client).to be route53
    expect(location_credential_aws.route53_client).to be route53
  end
end
