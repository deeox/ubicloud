# frozen_string_literal: true

# Publishes the control plane's Postgres observations
# from postgres_int_metric_monitor to the regional OTLP collectors. A single strand
# fleet-wide: leader election and crash takeover come from the strand lease.
class Prog::PostgresCpMetricsExport < Prog::Base
  label def wait
    nap 60 unless Config.postgres_cp_metrics_export_enabled

    refresh_backup_lsn_metrics
    PostgresCpMetricsExporter.export

    nap Config.postgres_cp_metrics_export_nap_seconds
  end

  # Re-sent every pass so the gauge keeps reporting.
  def refresh_backup_lsn_metrics
    rows = PostgresTimeline
      .join(:postgres_server, timeline_id: :id)
      .where(Sequel[:postgres_server][:timeline_access] => "push")
      # The LSN comes from a customer-writable sentinel; skip any too big for the bigint value column.
      .where(Sequel[:postgres_timeline][:latest_backup_lsn] < Sequel.lit("'80000000/0'::pg_lsn"))
      .select_map([
        Sequel[:postgres_server][:id].as(:postgres_server_id),
        Sequel.lit("(postgres_timeline.latest_backup_lsn - '0/0'::pg_lsn)::bigint").as(:value),
      ])
    PostgresServer.bulk_record_cp_metrics(rows.to_h { |server_id, bytes| [server_id, {PostgresServer::BACKUP_LSN_METRIC => bytes}] })
  end
end
