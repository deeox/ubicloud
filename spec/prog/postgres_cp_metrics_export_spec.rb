# frozen_string_literal: true

require_relative "../model/spec_helper"

RSpec.describe Prog::PostgresCpMetricsExport do
  subject(:nx) {
    described_class.new(Strand.create_with_id("ffffffff-ff00-833a-87c0-cb01ddb031a0", prog: "PostgresCpMetricsExport", label: "wait"))
  }

  let(:project) { Project.create(name: "postgres-service") }
  let(:resource) { create_postgres_resource(project:, location_id: Location::HETZNER_FSN1_ID) }
  let(:rows) { POSTGRES_MONITOR_DB[:postgres_int_metric_monitor] }

  # POSTGRES_MONITOR_DB is a separate connection, so the suite rollback does
  # not cover it.
  after { rows.delete }

  describe "#wait" do
    # The expectation goes on SINGLETON rather than on PostgresCpMetricsExporter
    # itself: clover_freeze freezes the autoloaded class objects, and rspec-mocks
    # cannot proxy a frozen class, so stubbing the class method fails under
    # `rake frozen_spec`. The exporter keeps its state on that eagerly-created
    # instance for the same reason, and .export just delegates to it.
    it "naps a minute without exporting while the kill switch is off" do
      expect(PostgresCpMetricsExporter::SINGLETON).not_to receive(:export)
      expect { nx.wait }.to nap(60)
    end

    it "exports the full table state and naps the export interval when enabled" do
      allow(Config).to receive(:postgres_cp_metrics_export_enabled).and_return(true)
      server = create_postgres_server(resource:)
      server.timeline.update(latest_backup_lsn: "C2/C6000028")
      expect(PostgresCpMetricsExporter::SINGLETON).to receive(:export)
      expect { nx.wait }.to nap(30)
      expect(rows.select_map(:postgres_server_id)).to eq([server.id])
    end
  end

  describe "#refresh_backup_lsn_metrics" do
    let(:timeline) { create_postgres_timeline(location_id: Location::HETZNER_FSN1_ID) }

    before { allow(Config).to receive(:postgres_cp_metrics_export_enabled).and_return(true) }

    it "publishes the stored LSN in bytes for each timeline's leader" do
      server = create_postgres_server(resource:, timeline:)
      create_postgres_server(resource:, timeline:, is_representative: false)
      timeline.update(latest_backup_lsn: "C2/C6000028")

      nx.refresh_backup_lsn_metrics

      expect(rows.count).to eq(1)
      expect(rows.where(postgres_server_id: server.id, metric_name: PostgresServer::BACKUP_LSN_METRIC).get(:value)).to eq(836545544232)
    end

    it "skips an LSN too big for the value column and publishes the rest" do
      server = create_postgres_server(resource:, timeline:)
      timeline.update(latest_backup_lsn: "C2/C6000028")
      other = create_postgres_resource(project:, location_id: Location::HETZNER_FSN1_ID)
      create_postgres_server(resource: other).timeline.update(latest_backup_lsn: "FFFFFFFF/FFFFFFFF")

      nx.refresh_backup_lsn_metrics

      expect(rows.select_map(:postgres_server_id)).to eq([server.id])
    end

    it "writes nothing when no timeline has a stored LSN" do
      create_postgres_server(resource:, timeline:)

      nx.refresh_backup_lsn_metrics

      expect(rows.count).to eq(0)
    end
  end
end
