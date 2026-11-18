# frozen_string_literal: true

require_relative "../../model/spec_helper"

# The clients added for PostgreSQL VPC endpoints on GCP.
RSpec.describe LocationCredentialGcp::PrependMethods do # rubocop:disable RSpec/SpecFilePathFormat
  let(:location) { Location.create(name: "gcp-us-central1", provider: "gcp", display_name: "gcp-us-central1", ui_name: "GCP US Central 1", visible: true) }
  let(:credentials_json) {
    {
      type: "service_account", project_id: "test-gcp-project", private_key_id: "key-1", private_key: OpenSSL::PKey::RSA.new(2048).to_pem,
      client_email: "test@test-gcp-project.iam.gserviceaccount.com", client_id: "1",
      token_uri: "https://oauth2.googleapis.com/token",
    }.to_json
  }
  let(:credential) { LocationCredentialGcp.create_with_id(location, project_id: "test-gcp-project", service_account_email: "test@test-gcp-project.iam.gserviceaccount.com", credentials_json:) }
  let(:creds) { credential.compute_client.configure.credentials }

  it "builds one forwarding rules client with the credential and an 8 second timeout on every RPC" do
    client = credential.forwarding_rules_client
    expect(client).to be_a(Google::Cloud::Compute::V1::ForwardingRules::Rest::Client)
    expect(credential.forwarding_rules_client).to be(client)
    expect(client.configure.credentials).to be(creds)
    rpcs = client.configure.rpcs
    expect(rpcs.class.instance_methods(false).map { rpcs.public_send(it).timeout }.uniq).to eq([8])
  end

  it "builds one Cloud DNS client authorized with the credential" do
    dns = credential.dns_client
    expect(dns).to be_a(Google::Apis::DnsV1::DnsService)
    expect(credential.dns_client).to be(dns)
    expect(dns.authorization).to be(creds)
  end
end
