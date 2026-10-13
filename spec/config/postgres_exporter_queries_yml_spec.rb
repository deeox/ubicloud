# frozen_string_literal: true

require "yaml"

# rubocop:disable RSpec/DescribeClass
# There is no class in this case; the spec verifies a static config file.
RSpec.describe "config/postgres_exporter_queries.yml" do
  # rubocop:enable RSpec/DescribeClass
  it "parses as YAML" do
    expect { YAML.safe_load_file("config/postgres_exporter_queries.yml") }.not_to raise_error
  end

  it "is a non-empty mapping (top-level keys are query names)" do
    parsed = YAML.safe_load_file("config/postgres_exporter_queries.yml")
    expect(parsed).to be_a(Hash)
    expect(parsed).not_to be_empty
  end

  describe "transaction duration" do
    let(:query) { YAML.safe_load_file("config/postgres_exporter_queries.yml").fetch("pg_stat_activity").fetch("query") }

    it "runs against the real catalog view" do
      expect { DB.fetch(query.freeze).all }.not_to raise_error
    end

    it "measures client transaction age in every state without changing backend counts" do
      fixtures = <<~SQL
        WITH pg_stat_activity(pid, datname, state, backend_type, xact_start) AS (
          VALUES
            (-1, 'a', 'active', 'client backend', now() - interval '2 hours'),
            (-2, 'a', 'active', 'autovacuum worker', now() - interval '1 day'),
            (-3, 'a', 'active', 'parallel worker', now() - interval '2 days'),
            (-4, 'a', 'active', 'walsender', now() - interval '3 days'),
            (-5, 'b', 'idle in transaction', 'client backend', now() - interval '3 hours'),
            (-6, 'b', 'idle in transaction (aborted)', 'client backend', NULL),
            (-7, 'b', 'idle', 'client backend', NULL)
        )
      SQL

      expect(DB.fetch((fixtures + query).freeze).all).to contain_exactly(
        {state: "active", count: 4, max_tx_duration: 7200.0},
        {state: "idle in transaction", count: 1, max_tx_duration: 10800.0},
        {state: "idle in transaction (aborted)", count: 1, max_tx_duration: nil},
        {state: "idle", count: 1, max_tx_duration: nil},
      )
    end

    it "leaves transaction duration NULL when only autovacuum is active" do
      fixtures = <<~SQL
        WITH pg_stat_activity(pid, datname, state, backend_type, xact_start) AS (
          VALUES (-1, 'a', 'active', 'autovacuum worker', now() - interval '3 hours')
        )
      SQL

      expect(DB.fetch((fixtures + query).freeze).all).to eq([state: "active", count: 1, max_tx_duration: nil])
    end

    it "excludes the exporter and activity without a database or visible state" do
      fixtures = <<~SQL
        WITH pg_stat_activity(pid, datname, state, backend_type, xact_start) AS (
          VALUES
            (pg_backend_pid(), 'a', 'active', 'client backend', now() - interval '3 hours'),
            (-1, NULL, 'active', 'client backend', now() - interval '3 hours'),
            (-2, 'a', NULL, 'client backend', now() - interval '3 hours')
        )
      SQL

      expect(DB.fetch((fixtures + query).freeze).all).to eq([])
    end
  end
end
