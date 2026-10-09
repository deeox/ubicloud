# frozen_string_literal: true

require_relative "../../model/spec_helper"

RSpec.describe LocationCredentialGcp::PrependMethods do # rubocop:disable RSpec/SpecFilePathFormat
  subject(:location_credential_gcp) {
    LocationCredentialGcp.create_with_id(location,
      project_id: "test-gcp-project",
      service_account_email: "test@test-gcp-project.iam.gserviceaccount.com",
      credentials_json: '{"type":"service_account","project_id":"test-gcp-project"}')
  }

  let(:location) {
    Location.create(
      name: "gcp-us-central1",
      display_name: "GCP US Central 1",
      ui_name: "gcp-us-central1",
      visible: true,
      provider: "gcp",
    )
  }

  let(:sa_creds) { instance_double(Google::Auth::ServiceAccountCredentials) }

  before { allow(Google::Auth::ServiceAccountCredentials).to receive(:make_creds).and_return(sa_creds) }

  it "memoizes a bounded monitoring client" do
    # Real, not a double: the accessor mutates its option structs.
    monitoring = Google::Apis::MonitoringV3::MonitoringService.new
    expect(Google::Apis::MonitoringV3::MonitoringService).to receive(:new).and_return(monitoring)

    client = location_credential_gcp.monitoring_client
    expect(location_credential_gcp.monitoring_client).to be(client)
    expect(client.authorization).to be(sa_creds)
    expect(client.client_options.open_timeout_sec).to eq(LocationCredentialGcp::MONITORING_TIMEOUT_SECONDS)
    expect(client.client_options.read_timeout_sec).to eq(LocationCredentialGcp::MONITORING_TIMEOUT_SECONDS)
  end
end
