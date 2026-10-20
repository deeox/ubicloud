# frozen_string_literal: true

require_relative "../../spec_helper"

RSpec.describe Clover, "postgres blocking-queries opt-in" do
  let(:user) { create_account }

  let(:project) { project_with_default_policy(user) }

  let(:pg) do
    Prog::Postgres::PostgresResourceNexus.assemble(
      project_id: project.id,
      location_id: Location::HETZNER_FSN1_ID,
      name: "pg-blocking-queries",
      target_vm_size: "standard-2",
      target_storage_size_gib: 128,
      target_version: "17",
    ).subject
  end

  before do
    login_api
    postgres_project = Project.create(name: "default")
    allow(Config).to receive(:postgres_service_project_id).and_return(postgres_project.id)
  end

  it "reruns configure_metrics on the servers when an update adds the opt-in tag" do
    patch "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}", {
      tags: [{key: "chc_postgres_blocking_queries_enabled", value: "true"}],
    }.to_json

    expect(last_response.status).to eq(200)
    expect(pg.reload.blocking_queries_enabled?).to be(true)
    expect(Semaphore.where(strand_id: pg.servers.map(&:id), name: "configure_metrics").count).to eq(1)
  end
end
