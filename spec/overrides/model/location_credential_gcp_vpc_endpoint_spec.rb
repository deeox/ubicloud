# frozen_string_literal: true

require_relative "../../model/spec_helper"

# The clients added for PostgreSQL VPC endpoints on GCP.
RSpec.describe LocationCredentialGcp::PrependMethods do # rubocop:disable RSpec/SpecFilePathFormat
  let(:location) { Location.create(name: "gcp-us-central1", provider: "gcp", display_name: "gcp-us-central1", ui_name: "GCP US Central 1", visible: true) }
  let(:credential) { LocationCredentialGcp.create_with_id(location, project_id: "test-gcp-project", service_account_email: "test@test-gcp-project.iam.gserviceaccount.com", credentials_json: "{}") }

  before do
    allow(Google::Auth::ServiceAccountCredentials).to receive(:make_creds).and_return(:creds)
  end

  it "builds one forwarding rules client with the credential" do
    client = instance_double(Google::Cloud::Compute::V1::ForwardingRules::Rest::Client)
    config = instance_double(Google::Cloud::Compute::V1::ForwardingRules::Rest::Client::Configuration)
    expect(config).to receive(:credentials=).with(:creds)
    expect(Google::Cloud::Compute::V1::ForwardingRules::Rest::Client).to receive(:new).and_yield(config).and_return(client).once
    expect(credential.forwarding_rules_client).to be client
    expect(credential.forwarding_rules_client).to be client
  end

  it "builds one Cloud DNS client authorized with the credential" do
    dns = instance_double(Google::Apis::DnsV1::DnsService)
    expect(Google::Apis::DnsV1::DnsService).to receive(:new).and_return(dns).once
    expect(dns).to receive(:authorization=).with(:creds).once
    expect(credential.dns_client).to be dns
    expect(credential.dns_client).to be dns
  end
end
