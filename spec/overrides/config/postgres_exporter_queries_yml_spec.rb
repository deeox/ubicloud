# frozen_string_literal: true

require "yaml"

# rubocop:disable RSpec/DescribeClass
# There is no class in this case; the spec verifies a static config file.
RSpec.describe "override/config/postgres_exporter_queries.yml" do
  # rubocop:enable RSpec/DescribeClass
  it "parses as YAML" do
    expect { YAML.safe_load_file("override/config/postgres_exporter_queries.yml") }.not_to raise_error
  end

  it "parses to a Hash mapping query names to query definitions (use `{}` for an explicit no-op placeholder)" do
    parsed = YAML.safe_load_file("override/config/postgres_exporter_queries.yml")
    expect(parsed).to be_a(Hash)
  end

  it "counts active client sessions by wait event, excluding monitoring sessions" do
    query = YAML.safe_load_file("override/config/postgres_exporter_queries.yml").fetch("pg_stat_activity_wait").fetch("query")
    sql = <<~SQL + query
      WITH pg_stat_activity(backend_type, state, wait_event_type, wait_event, usename) AS (
        VALUES
          ('client backend', 'active', 'Lock', 'transactionid', 'app'),
          ('client backend', 'active', 'Lock', 'transactionid', 'app'),
          ('client backend', 'active', 'IO', 'DataFileRead', 'app'),
          ('client backend', 'active', NULL, NULL, 'app'),
          ('client backend', 'idle in transaction', 'Client', 'ClientRead', 'app'),
          ('parallel worker', 'active', 'Lock', 'transactionid', 'app'),
          ('autovacuum worker', 'active', 'Lock', 'relation', NULL),
          ('client backend', 'active', NULL, NULL, 'ubi_monitoring')
      )
    SQL

    expect(DB.fetch(sql.freeze).to_hash(:wait, :count)).to eq("Lock:transactionid" => 2, "IO:DataFileRead" => 1, "None" => 1, "Lock:relation" => 1)
  end

  it "reports how long each blocked client session has been waiting, longest first" do
    query = YAML.safe_load_file("override/config/postgres_exporter_queries.yml").fetch("pg_lock_wait").fetch("query")
    shadow = <<~SQL
      WITH pg_locks(pid, granted, waitstart) AS (
        VALUES (1, false, clock_timestamp() - interval '0.5 seconds'), (2, false, clock_timestamp() - interval '30 seconds'),
          (3, true, NULL::timestamptz), (4, false, clock_timestamp() - interval '300 seconds'),
          (5, false, NULL::timestamptz), (6, false, clock_timestamp() - interval '300 seconds'),
          (7, false, clock_timestamp()), (8, false, clock_timestamp() - interval '60 seconds')
      ),
      pg_stat_activity(pid, backend_type, usename) AS (
        VALUES (1, 'client backend', 'app'), (2, 'client backend', 'app'), (3, 'client backend', 'app'),
          (4, 'client backend', 'ubi_monitoring'), (5, 'client backend', 'app'), (6, 'parallel worker', 'app'),
          (7, 'client backend', 'app'), (8, 'autovacuum worker', NULL)
      )
    SQL
    sql = query.sub(/^SELECT/) { shadow + it }

    expect(DB.fetch(sql.freeze).to_hash(:rank, :seconds)).to match(
      "1" => be_within(0.01).of(60), "2" => be_within(0.01).of(30), "3" => be_within(0.01).of(0.5), "4" => be_between(0, 0.01),
    )
  end
end
