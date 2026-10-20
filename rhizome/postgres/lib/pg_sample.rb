# frozen_string_literal: true

require "fileutils"
require_relative "../../common/lib/util"

# Runs samples/<name>.sql and spools its rows for otelcol's filelog receiver.
class PgSample
  RETENTION_US = 3_600_000_000

  def initialize(name, spool_dir: "/var/lib/pg-samples/#{name}", metric_dir: "/var/lib/node_exporter")
    @name = name
    @spool_dir = spool_dir
    @metric_path = "#{metric_dir}/pg_sample_#{name}.prom"
  end

  def run
    now_us = Time.now.strftime("%s%6N").to_i
    prune_buffer(now_us)
    begin
      rows = query_samples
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
    sql = File.read(File.expand_path("../samples/#{@name}.sql", __dir__))
    r("psql", "-d", "ubi_admin", "-q", "-t", "-A", "-X", "-c", "SELECT row_to_json(s) FROM (#{sql}) s")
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
