# frozen_string_literal: true

require "tmpdir"
require_relative "../lib/pg_sample"

RSpec.describe PgSample do
  let(:tmp) { Dir.mktmpdir }
  let(:spool_dir) { File.join(tmp, "spool").tap { |dir| Dir.mkdir(dir) } }
  let(:metric_dir) { File.join(tmp, "metrics").tap { |dir| Dir.mkdir(dir) } }
  let(:sample) { described_class.new("pg_blocking", spool_dir: spool_dir, metric_dir: metric_dir) }
  let(:now) { Time.at(1_792_098_693, 940_234, :usec) }
  let(:now_us) { 1_792_098_693_940_234 }
  let(:metric_path) { File.join(metric_dir, "pg_sample_pg_blocking.prom") }
  let(:sql) { File.read(File.expand_path("../samples/pg_blocking.sql", __dir__)) }

  before { allow(Time).to receive(:now).and_return(now) }

  after { FileUtils.rm_rf(tmp) }

  def expect_query
    expect(sample).to receive(:_run_command).with("psql", "-d", "ubi_admin", "-q", "-t", "-A", "-X", "-c", "SELECT row_to_json(s) FROM (#{sql}) s")
  end

  def spool_files
    Dir.children(spool_dir).sort
  end

  it "spools the sample's rows and records the success time" do
    expect_query.and_return(%({"sampled_at":"a"}\n{"sampled_at":"b"}\n))
    expect(sample.run).to be(true)
    expect(spool_files).to eq(["#{now_us}.json"])
    expect(File.read(File.join(spool_dir, "#{now_us}.json"))).to eq(%({"sampled_at":"a"}\n{"sampled_at":"b"}\n))
    expect(File.read(metric_path)).to end_with(%(pg_sample_last_success_timestamp_seconds{sample="pg_blocking"} 1792098693\n))
    expect(File.stat(metric_path).mode & 0o777).to eq(0o644)
  end

  it "records the success time without spooling a file when nothing is blocked" do
    expect_query.and_return("")
    expect(sample.run).to be(true)
    expect(spool_files).to be_empty
    expect(File).to exist(metric_path)
  end

  it "prunes spool and leftover temporary files older than an hour" do
    expired = now_us - described_class::RETENTION_US - 1
    kept = now_us - described_class::RETENTION_US
    ["#{expired}.json", "#{expired}.json.tmp", "#{kept}.json", "#{kept}.json.tmp"].each { |file| File.write(File.join(spool_dir, file), "") }
    expect_query.and_return("")
    sample.run
    expect(spool_files).to eq(["#{kept}.json", "#{kept}.json.tmp"])
  end

  it "prints only psql's error and writes nothing when the sample fails" do
    expect_query.and_raise(CommandFail.new("command failed", "", "ERROR:  canceling statement due to statement timeout\n"))
    expect { expect(sample.run).to be(false) }.to output("ERROR:  canceling statement due to statement timeout\n").to_stderr
    expect(spool_files).to be_empty
    expect(File).not_to exist(metric_path)
  end

  describe "with a sample run in each database" do
    let(:sample) { described_class.new("pg_advisor", spool_dir: spool_dir, metric_dir: metric_dir) }
    let(:metric_path) { File.join(metric_dir, "pg_sample_pg_advisor.prom") }
    let(:setting) { {"name" => "autovacuum", "value" => "on"} }
    let(:index) { {"schema_name" => "public", "table_name" => "orders", "index_name" => "orders_pkey", "scans" => "7"} }
    let(:table) { {"schema_name" => "public", "table_name" => "orders", "dead_tuples" => "12"} }

    def advisor_sql(file)
      File.read(File.expand_path("../samples/pg_advisor/#{file}.sql", __dir__))
    end

    def expect_select(database, *queries)
      commands = queries.flat_map { |sql| ["-c", "SELECT coalesce(array_to_json(array_agg(q)), '[]') FROM (#{sql}) q"] }
      expect(sample).to receive(:_run_command).with({"PGDATABASE" => database, "PGCLIENTENCODING" => "UTF8"}, "psql", "-q", "-t", "-A", "-X", "-v", "ON_ERROR_STOP=1", *commands)
    end

    def expect_server_select
      expect_select("ubi_admin", described_class::SERVER_SQL, advisor_sql("settings"))
    end

    def expect_database_select(database)
      expect_select(database, advisor_sql("indexes"), advisor_sql("tables"))
    end

    def expect_server(databases, settings: [setting], in_recovery: false)
      server = {"in_recovery" => in_recovery, "server_version_num" => "180001", "databases" => databases}
      expect_server_select.and_return(psql_output([server], settings))
    end

    def expect_database(database, indexes: [index], tables: [table])
      expect_database_select(database).and_return(psql_output(indexes, tables))
    end

    def psql_output(*results)
      results.map { |rows| "#{JSON.generate(rows)}\n" }.join
    end

    def spooled_rows
      File.readlines(File.join(spool_dir, "#{now_us}.json"), encoding: Encoding::UTF_8).map { |line| JSON.parse(line) }
    end

    it "spools the settings, each database's indexes and tables, and a closing run row" do
      expect_server(["app", "shop"])
      expect_database("app")
      expect_database("shop", indexes: [])
      expect(sample.run).to be(true)
      expect(File.read(File.join(spool_dir, "#{now_us}.json"))).to eq(<<~JSONL)
        {"sampled_at":"2026-10-15T21:11:33.940234Z","kind":"setting","name":"autovacuum","value":"on"}
        {"sampled_at":"2026-10-15T21:11:33.940234Z","kind":"index","database":"app","schema_name":"public","table_name":"orders","index_name":"orders_pkey","scans":"7"}
        {"sampled_at":"2026-10-15T21:11:33.940234Z","kind":"table","database":"app","schema_name":"public","table_name":"orders","dead_tuples":"12"}
        {"sampled_at":"2026-10-15T21:11:33.940234Z","kind":"database","database":"app","status":"ok","indexes_truncated":false,"tables_truncated":false}
        {"sampled_at":"2026-10-15T21:11:33.940234Z","kind":"table","database":"shop","schema_name":"public","table_name":"orders","dead_tuples":"12"}
        {"sampled_at":"2026-10-15T21:11:33.940234Z","kind":"database","database":"shop","status":"ok","indexes_truncated":false,"tables_truncated":false}
        {"sampled_at":"2026-10-15T21:11:33.940234Z","kind":"run","rows":"7","server_version_num":"180001"}
      JSONL
      expect(File.read(metric_path)).to end_with(%(pg_sample_last_success_timestamp_seconds{sample="pg_advisor"} 1792098693\n))
    end

    it "records a database it can't read as failed, prints only psql's error, and samples the rest" do
      expect_server(["locked", "shop"])
      expect_database_select("locked").and_raise(CommandFail.new("command failed", "", %(psql: error: FATAL:  permission denied for database "locked"\n)))
      expect_database("shop")
      expect { expect(sample.run).to be(true) }.to output(%(psql: error: FATAL:  permission denied for database "locked"\n)).to_stderr
      expect(spooled_rows.select { |row| row["kind"] == "database" }.map { |row| row.values_at("database", "status") }).to eq([["locked", "failed"], ["shop", "ok"]])
      expect(spooled_rows.last).to include("kind" => "run", "rows" => "6")
      expect(File).to exist(metric_path)
    end

    it "keeps the first 400 indexes and 200 tables and flags each list as truncated" do
      expect_server(["app"], settings: [])
      indexes = Array.new(401) { |i| index.merge("index_name" => "index_#{i}") }
      tables = Array.new(201) { |i| table.merge("table_name" => "table_#{i}") }
      expect_database("app", indexes: indexes, tables: tables)
      sample.run
      rows = spooled_rows
      expect(rows.select { |row| row["kind"] == "index" }.map { |row| row["index_name"] }).to eq(indexes.first(400).map { |row| row["index_name"] })
      expect(rows.count { |row| row["kind"] == "table" }).to eq(200)
      expect(rows.find { |row| row["kind"] == "database" }).to include("indexes_truncated" => true, "tables_truncated" => true)
      expect(rows.last).to include("kind" => "run", "rows" => "602")
    end

    it "samples the first 20 databases and records the rest as skipped" do
      databases = Array.new(22) { |i| format("db%02d", i) }
      expect_server(databases)
      databases.first(20).each { |database| expect_database(database, indexes: [], tables: []) }
      sample.run
      statuses = spooled_rows.select { |row| row["kind"] == "database" }.map { |row| row.values_at("database", "status") }
      expect(statuses).to eq(databases.first(20).map { |database| [database, "ok"] } + [["db20", "skipped"], ["db21", "skipped"]])
      expect(spooled_rows.last).to include("kind" => "run", "rows" => "24")
    end

    it "decodes psql's output as UTF-8 whatever the locale" do
      expect_server(["app"], settings: [])
      expect_database_select("app").and_return((+%([{"index_name":"caf\xC3\xA9"}]\n[]\n)).force_encoding(Encoding::US_ASCII))
      sample.run
      expect(spooled_rows.select { |row| row["kind"] == "index" }.map { |row| row["index_name"] }).to eq(["caf\u00e9"])
    end

    it "records the success time without spooling a file on a standby" do
      expect_server(["app"], settings: [], in_recovery: true)
      expect(sample.run).to be(true)
      expect(spool_files).to be_empty
      expect(File).to exist(metric_path)
    end

    it "prints only psql's error and writes nothing when ubi_admin can't be read" do
      expect_server_select.and_raise(CommandFail.new("command failed", "", "ERROR:  canceling statement due to statement timeout\n"))
      expect { expect(sample.run).to be(false) }.to output("ERROR:  canceling statement due to statement timeout\n").to_stderr
      expect(spool_files).to be_empty
      expect(File).not_to exist(metric_path)
    end
  end
end
