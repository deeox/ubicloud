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

  describe "transaction duration" do
    let(:query) { YAML.safe_load_file("override/config/postgres_exporter_queries.yml").fetch("pg_stat_activity").fetch("query") }

    it "runs against the real catalog view" do
      expect { DB.fetch(query.freeze).all }.not_to raise_error
    end

    it "measures client transaction age outside plain idle without changing backend counts" do
      fixtures = <<~SQL
        WITH pg_stat_activity(pid, datname, state, backend_type, xact_start) AS (
          VALUES
            (-1, 'a', 'active', 'client backend', now() - interval '2 hours'),
            (-2, 'a', 'active', 'autovacuum worker', now() - interval '1 day'),
            (-3, 'a', 'active', 'parallel worker', now() - interval '2 days'),
            (-4, 'a', 'active', 'walsender', now() - interval '3 days'),
            (-5, 'b', 'idle in transaction', 'client backend', now() - interval '3 hours'),
            (-6, 'b', 'idle in transaction (aborted)', 'client backend', NULL),
            (-7, 'b', 'idle', 'client backend', now() - interval '5 hours')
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

  describe "connection usage query" do
    let(:query) { YAML.safe_load_file("override/config/postgres_exporter_queries.yml").fetch("pg_connections").fetch("query") }

    it "counts client backends against max_connections minus both reserved pools" do
      sql = <<~SQL + query
        WITH pg_stat_activity(backend_type) AS (
          VALUES ('client backend'), ('client backend'), ('client backend'), ('walsender'), ('autovacuum worker'), ('parallel worker')
        ),
        pg_settings(name, setting) AS (
          VALUES ('max_connections', '500'), ('superuser_reserved_connections', '3'), ('reserved_connections', '2'), ('max_wal_senders', '10')
        )
      SQL

      expect(DB.fetch(sql.freeze).all).to eq([{used: 3, capacity: 495}])
    end

    it "reads the real settings" do
      expected = DB.get(Sequel.lit("current_setting('max_connections')::int - current_setting('superuser_reserved_connections')::int - current_setting('reserved_connections')::int"))
      expect(DB.fetch(query.freeze).all).to match([{used: be_positive, capacity: expected}])
    end
  end

  describe "replication slot queries" do
    let(:queries) { YAML.safe_load_file("override/config/postgres_exporter_queries.yml") }
    let(:replication_query) { queries.fetch("pg_replication").fetch("query") }
    let(:logical_query) { queries.fetch("pg_logical_slot").fetch("query") }
    let(:fixtures) {
      <<~SQL
        WITH pg_replication_slots(slot_name, slot_type, active, active_pid, failover, restart_lsn, confirmed_flush_lsn) AS (
          VALUES ('streaming', 'logical', true, 102, true, '0/0'::pg_lsn, '0/0'::pg_lsn), ('streaming2', 'logical', true, 104, true, '0/0', '0/0'),
            ('idle', 'logical', false, NULL, false, '0/0', '0/0'), ('invalidated', 'logical', false, NULL, false, NULL, NULL),
            ('pvconnected', 'physical', true, 101, false, '0/0', NULL), ('pvdown', 'physical', false, NULL, false, '0/0', NULL)
        ),
        pg_stat_replication(pid, application_name, client_addr, state, sync_state, sent_lsn, write_lsn, flush_lsn, replay_lsn, write_lag, flush_lag, replay_lag) AS (
          VALUES (101, 'pvconnected', '10.0.0.2'::inet, 'streaming', 'async', '0/30'::pg_lsn, '0/20'::pg_lsn, '0/10'::pg_lsn, '0/0'::pg_lsn, NULL::interval, NULL::interval, NULL::interval),
            (102, 'peerdb', '10.0.0.3', 'streaming', 'async', '0/30', '0/30', '0/30', '0/30', NULL, NULL, NULL),
            (104, 'peerdb', '10.0.0.3', 'streaming', 'async', '0/30', '0/30', '0/30', '0/30', NULL, NULL, NULL),
            (103, 'pg_basebackup', '10.0.0.4', 'backup', 'async', '0/30', '0/30', '0/30', '0/30', NULL, NULL, NULL)
        )
      SQL
    }

    it "runs both queries against the real catalog views" do
      expect { [replication_query, logical_query].each { DB.fetch(it.freeze).all } }.not_to raise_error
    end

    it "reports each logical slot's activity, failover flag, retained WAL and flush lag" do
      rows = DB.fetch((fixtures + logical_query).freeze).to_hash(:slot_name)
      expect(rows.keys).to contain_exactly("streaming", "streaming2", "idle", "invalidated")
      expect(rows["streaming"]).to include(active: 1, failover: 1, retained_bytes: be_positive, flush_lag_bytes: be_positive)
      expect(rows["idle"]).to include(active: 0, failover: 0, retained_bytes: be_positive)
      expect(rows["invalidated"]).to include(retained_bytes: nil, flush_lag_bytes: nil)
    end

    it "leaves failover NULL on PG16, which has no failover column" do
      pg16 = "WITH pg_replication_slots(slot_name, slot_type, active, restart_lsn, confirmed_flush_lsn) AS (VALUES ('idle', 'logical', false, '0/0'::pg_lsn, '0/0'::pg_lsn))\n"
      expect(DB.fetch((pg16 + logical_query).freeze).all).to match([include(slot_name: "idle", active: 0, failover: nil)])
    end

    it "keeps physical slots and slotless senders but excludes logical senders sharing labels" do
      rows = DB.fetch((fixtures + replication_query).freeze).all
      expect(rows).to contain_exactly(
        include(application_name: "pvconnected", slot_name: "pvconnected", replica_server_ubid: "pvconnected", slot_active: 1, write_lag_bytes: 16),
        include(application_name: "", slot_name: "pvdown", replica_server_ubid: "pvdown", slot_active: 0, write_lag_bytes: nil),
        include(application_name: "pg_basebackup", slot_name: "", replica_server_ubid: "", slot_active: nil, write_lag_bytes: 0, slot_retained_bytes: nil),
      )
    end
  end
end
