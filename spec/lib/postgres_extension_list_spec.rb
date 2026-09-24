# frozen_string_literal: true

require_relative "../model/spec_helper"

RSpec.describe PostgresExtensionList do
  subject(:list) { described_class.new(server) }

  let(:project) { Project.create(name: "extension-list") }
  let(:server) do
    create_postgres_server(resource: create_postgres_resource(project:, location_id: Location::HETZNER_FSN1_ID))
  end
  let(:csv) { "plpgsql,1.0,1.0,PL/pgSQL procedural language" }
  let(:expected_sql) do
    DB[:pg_available_extensions].select(:name, :default_version, :installed_version, :comment)
      .order(:name).no_auto_parameterize.sql
  end
  let(:expected_cmd) do
    "PGOPTIONS=-c\\ statement_timeout\\=#{described_class::STATEMENT_TIMEOUT}s " \
      "psql -U postgres -d postgres -t --csv -v 'ON_ERROR_STOP=1'"
  end

  # server.vm loads its own Vm, so `vm.sshable` is not the instance under test.
  def sshable
    server.vm.sshable
  end

  # Mocks _cmd, not run_query: linter:cmd_exec forbids stubbing run_query.
  it "runs the listing query on a session it closes, not a cached one" do
    session = Object.new
    expect(sshable).to receive(:start_fresh_session).and_yield(session)
    expect(sshable).to receive(:_cmd)
      .with(expected_cmd, stdin: expected_sql, session:)
      .and_return("#{csv}\n")

    expect(list.fetch).to eq csv
  end

  it "raises Unavailable and logs when the vm cannot be reached" do
    expect(sshable).to receive(:start_fresh_session).and_raise(Sshable::SshError.new("cmd", "", "boom", 1, nil))
    expect(Clog).to receive(:emit).with("postgres extension listing failed", anything).and_call_original

    expect { list.fetch }.to raise_error described_class::Unavailable
  end

  it "raises Unavailable when the key no longer authenticates" do
    expect(sshable).to receive(:start_fresh_session).and_raise(Net::SSH::AuthenticationFailed)
    expect(Clog).to receive(:emit).with("postgres extension listing failed", anything).and_call_original

    expect { list.fetch }.to raise_error described_class::Unavailable
  end

  it "raises Unavailable on a connection-level failure" do
    expect(sshable).to receive(:start_fresh_session).and_raise(Errno::ECONNREFUSED)
    expect(Clog).to receive(:emit).with("postgres extension listing failed", anything).and_call_original

    expect { list.fetch }.to raise_error described_class::Unavailable
  end
end
