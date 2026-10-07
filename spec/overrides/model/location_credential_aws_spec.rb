# frozen_string_literal: true

require_relative "../../model/spec_helper"

RSpec.describe LocationCredentialAws::PrependMethods do # rubocop:disable RSpec/SpecFilePathFormat
  subject(:location_credential_aws) {
    LocationCredentialAws.create_with_id(location, assume_role: "assume-role")
  }

  let(:location) {
    Location.create(
      name: "test-location",
      display_name: "display-name",
      ui_name: "ui-name",
      visible: true,
      provider: "aws",
    )
  }

  it "memoizes a bounded CloudWatch client" do
    creds = instance_double(Aws::AssumeRoleCredentials)
    expect(Aws::AssumeRoleCredentials).to receive(:new).and_return(creds)
    cw = instance_double(Aws::CloudWatch::Client)
    expect(Aws::CloudWatch::Client).to receive(:new).with(
      region: "test-location", credentials: creds,
      http_open_timeout: LocationCredentialAws::CLOUDWATCH_TIMEOUT_SECONDS,
      http_read_timeout: LocationCredentialAws::CLOUDWATCH_TIMEOUT_SECONDS,
      retry_limit: 1,
    ).and_return(cw)

    expect(location_credential_aws.cloudwatch_client).to be(cw)
    expect(location_credential_aws.cloudwatch_client).to be(cw)
  end
end
