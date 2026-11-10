# frozen_string_literal: true

require "fileutils"
require "json"
require_relative "../../common/lib/util"

# Runs samples/<name>.sql, or samples/<name>/ in each database, and spools
# its rows for otelcol's filelog receiver.
class PgSample
  RETENTION_US = 3_600_000_000
  MAX_DATABASES = 20
  INDEX_LIMIT = 400
  TABLE_LIMIT = 200
  SERVER_SQL = <<~SQL
    SELECT pg_is_in_recovery() AS in_recovery,
           current_setting('server_version_num') AS server_version_num,
           ARRAY(SELECT datname FROM pg_database WHERE datallowconn AND NOT datistemplate AND datname <> 'ubi_admin' ORDER BY datname) AS databases
  SQL

  def initialize(name, spool_dir: "/var/lib/pg-samples/#{name}", metric_dir: "/var/lib/node_exporter")
    @name = name
    @sample_path = File.expand_path("../samples/#{name}", __dir__)
    @spool_dir = spool_dir
    @metric_path = "#{metric_dir}/pg_sample_#{name}.prom"
  end

  def run
    now = Time.now
    now_us = now.strftime("%s%6N").to_i
    prune_buffer(now_us)
    begin
      rows = File.directory?(@sample_path) ? query_databases(now.getutc.strftime("%FT%T.%6NZ")) : query_samples
    rescue CommandFail => e
      warn e.stderr
      return false
    end
    write_buffer(rows, now_us) unless rows.empty?
    record_success
    true
  end

  private

  # filelog does not delete files after reading them.
  def prune_buffer(now_us)
    FileUtils.rm_f(Dir.glob("#{@spool_dir}/*.json{,.tmp}").select { |f| File.basename(f).to_i < now_us - RETENTION_US })
  end

  # filelog tells files apart by their first 1 KB; rows must lead with a per-run value.
  def query_samples
    sql = File.read("#{@sample_path}.sql")
    r("psql", "-d", "ubi_admin", "-q", "-t", "-A", "-X", "-c", "SELECT row_to_json(s) FROM (#{sql}) s")
  end

  # The reader takes a snapshot as complete once it holds as many rows as the run row counts.
  def query_databases(sampled_at)
    servers, settings = select_json("ubi_admin", SERVER_SQL, sample_sql("settings"))
    server = servers.first
    # An empty file from a standby would read as the newest complete snapshot.
    return "" if server["in_recovery"]

    databases = server["databases"]
    rows = settings.map { |setting| ["setting", setting] }
    databases.first(MAX_DATABASES).each { |database| rows.concat(database_rows(database)) }
    databases.drop(MAX_DATABASES).each { |database| rows << database_row(database, "skipped") }
    rows << ["run", {"rows" => (rows.size + 1).to_s, "server_version_num" => server["server_version_num"]}]
    rows.map { |kind, fields| "#{JSON.generate({"sampled_at" => sampled_at, "kind" => kind}.merge(fields))}\n" }.join
  end

  def database_rows(database)
    begin
      indexes, tables = select_json(database, sample_sql("indexes"), sample_sql("tables"))
    rescue CommandFail => e
      warn e.stderr
      return [database_row(database, "failed")]
    end
    indexes.first(INDEX_LIMIT).map { |index| ["index", {"database" => database}.merge(index)] } +
      tables.first(TABLE_LIMIT).map { |table| ["table", {"database" => database}.merge(table)] } +
      [database_row(database, "ok", indexes_truncated: indexes.size > INDEX_LIMIT, tables_truncated: tables.size > TABLE_LIMIT)]
  end

  def database_row(database, status, indexes_truncated: false, tables_truncated: false)
    ["database", {"database" => database, "status" => status, "indexes_truncated" => indexes_truncated, "tables_truncated" => tables_truncated}]
  end

  def sample_sql(file)
    File.read("#{@sample_path}/#{file}.sql")
  end

  # Each query is its own statement, with its own statement_timeout, and prints one JSON array line.
  def select_json(database, *queries)
    commands = queries.flat_map { |sql| ["-c", "SELECT coalesce(array_to_json(array_agg(q)), '[]') FROM (#{sql}) q"] }
    # Unlike -d, PGDATABASE is never parsed as a connection string.
    output = r({"PGDATABASE" => database, "PGCLIENTENCODING" => "UTF8"}, "psql", "-q", "-t", "-A", "-X", "-v", "ON_ERROR_STOP=1", *commands)
    # PGCLIENTENCODING makes this UTF-8 whatever the service's locale says.
    String.new(output, encoding: Encoding::UTF_8).lines.map { |line| JSON.parse(line) }
  end

  def write_buffer(rows, now_us)
    path = "#{@spool_dir}/#{now_us}.json"
    File.write("#{path}.tmp", rows)
    File.rename("#{path}.tmp", path)
  end

  # Empty samples refresh it too, so a stale value means sampling failed.
  def record_success
    safe_write_to_file(@metric_path, <<~PROM, perm: 0o644)
      # HELP pg_sample_last_success_timestamp_seconds Unix time of the sample's last successful run
      # TYPE pg_sample_last_success_timestamp_seconds gauge
      pg_sample_last_success_timestamp_seconds{sample="#{@name}"} #{Time.now.to_i}
    PROM
  end
end
