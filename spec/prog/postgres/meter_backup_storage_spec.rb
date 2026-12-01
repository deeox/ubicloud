# frozen_string_literal: true

require_relative "../../model/spec_helper"
require "aws-sdk-cloudwatch"

RSpec.describe Prog::Postgres::MeterBackupStorage do
  subject(:nx) {
    described_class.new(Strand.create_with_id(described_class::STRAND_ID, prog: "Postgres::MeterBackupStorage", label: "wait"))
  }

  let(:project) { Project.create(name: "postgres-service") }

  let(:aws_location) {
    loc = Location.create(name: "us-west-2", display_name: "aws-us-west-2", ui_name: "aws-us-west-2", visible: true, provider: "aws", project:)
    LocationCredentialAws.create_with_id(loc, access_key: "access-key-id", secret_key: "secret-access-key")
    LocationAz.create(location_id: loc.id, az: "a", zone_id: "usw2-az1")
    loc
  }

  let(:gcp_location) {
    loc = Location.create(name: "us-central1", display_name: "gcp-us-central1", ui_name: "gcp-us-central1", visible: true, provider: "gcp", project:)
    LocationCredentialGcp.create_with_id(loc, project_id: "test-gcp-project", service_account_email: "test@test-gcp-project.iam.gserviceaccount.com", credentials_json: "{}")
    loc
  }
  let(:aws_resource) { create_running_resource }
  let(:aws_server) { create_postgres_server(resource: aws_resource) }
  let(:cloudwatch) { instance_double(Aws::CloudWatch::Client) }

  # Billing eligibility needs a running strand label; the helper leaves "start".
  def create_running_resource(location_id: aws_location.id)
    create_postgres_resource(project:, location_id:).tap { it.strand.update(label: "wait") }
  end

  # Assembled in AWS and moved: VM assembly validates a billing rate.
  def create_gcp_server
    server = create_postgres_server(resource: create_running_resource)
    server.resource.update(location_id: gcp_location.id)
    server.timeline.update(location_id: gcp_location.id)
    PostgresServer[server.id]
  end

  def metric_data(*values)
    Aws::CloudWatch::Types::GetMetricDataOutput.new(
      metric_data_results: values.each_with_index.map { |value, i|
        Aws::CloudWatch::Types::MetricDataResult.new(
          id: "m#{i}", timestamps: value ? [Time.now] : [], values: value ? [value] : [],
        )
      },
    )
  end

  def expect_cloudwatch
    expect(Aws::CloudWatch::Client).to receive(:new).and_return(cloudwatch)
  end

  def metric_rows(server)
    DB[:postgres_int_metric_monitor]
      .where(postgres_server_id: server.id)
      .to_h { [it[:metric_name], it[:value]] }
  end

  def mark_measured(server, observed_at, metric_name: described_class::BUCKET_SIZE_METRIC, value: 1)
    DB[:postgres_int_metric_monitor].insert(
      postgres_server_id: server.id, metric_name:, value:, observed_at:,
    )
  end

  before do
    allow(Config).to receive_messages(postgres_backup_metering_enabled: true, postgres_cp_metrics_export_enabled: true)
  end

  it "retries an empty measurement well inside the sweep interval" do
    expect(described_class::ZERO_RETRY_SECONDS).to be < described_class::SWEEP_INTERVAL_SECONDS
  end

  describe "#wait" do
    it "naps without measuring anything while the kill switch is off" do
      expect(Config).to receive(:postgres_backup_metering_enabled).and_return(false)
      expect(nx).not_to receive(:meter_batch)
      expect { nx.wait }.to nap(described_class::INTERVAL_SECONDS)
    end

    it "naps without measuring anything while the exporter is off" do
      expect(Config).to receive(:postgres_cp_metrics_export_enabled).and_return(false)
      expect(nx).not_to receive(:meter_batch)
      expect { nx.wait }.to nap(described_class::INTERVAL_SECONDS)
    end

    # A raise while metering must not skip the restamp.
    it "re-stamps even when metering raises" do
      expect(nx).to receive(:due_servers).and_raise(Sequel::DatabaseDisconnectError.new("gone"))
      expect(nx).to receive(:restamp_billable)
      expect { nx.wait }.to raise_error(Sequel::DatabaseDisconnectError)
    end

    it "meters a batch, re-stamps, and naps the interval" do
      expect(nx).to receive(:meter_batch)
      expect(nx).to receive(:restamp_billable)
      expect { nx.wait }.to nap(described_class::INTERVAL_SECONDS)
    end
  end

  describe "#meter_batch" do
    it "stops measuring once the deadline has passed, leaving the rest for the next wake" do
      aws_server
      expect(Aws::CloudWatch::Client).not_to receive(:new)
      expect(Clog).to receive(:emit).with("postgres backup metering ran out of budget").and_call_original

      nx.meter_batch(Time.now - 1)
    end

    # One line per wake, not one per server.
    it "reports an unmeasurable location once per wake, with its server count" do
      aws_server
      create_postgres_server(resource: create_running_resource)
      expect_cloudwatch
      expect(cloudwatch).to receive(:get_metric_data).once
        .and_raise(Aws::CloudWatch::Errors::AccessDenied.new(nil, "denied"))
      expect(Clog).to receive(:emit).with("postgres backup metering could not measure some locations",
        {failures: [hash_including(location: "aws-us-west-2", servers: 2, exception: anything)]}).once.and_call_original

      nx.meter_batch(Time.now + 60)
      expect(metric_rows(aws_server)).to be_empty
    end

    it "batches per location, so one provider failing does not blind the other" do
      gcp_server = create_gcp_server
      aws_server
      expect_cloudwatch
      expect(cloudwatch).to receive(:get_metric_data).and_raise(Aws::CloudWatch::Errors::AccessDenied.new(nil, "denied"))

      monitoring = Google::Apis::MonitoringV3::MonitoringService.new
      expect(Google::Apis::MonitoringV3::MonitoringService).to receive(:new).and_return(monitoring)
      expect(Google::Auth::ServiceAccountCredentials).to receive(:make_creds).and_return(nil)
      expect(monitoring).to receive(:list_project_time_series).and_return(
        Google::Apis::MonitoringV3::ListTimeSeriesResponse.new(time_series: [
          Google::Apis::MonitoringV3::TimeSeries.new(
            resource: Google::Apis::MonitoringV3::MonitoredResource.new(labels: {"bucket_name" => gcp_server.timeline.bucket_name}),
            points: [Google::Apis::MonitoringV3::Point.new(
              interval: Google::Apis::MonitoringV3::TimeInterval.new(end_time: "2026-10-07T00:00:00Z"),
              value: Google::Apis::MonitoringV3::TypedValue.new(double_value: 1.0e11),
            )],
          ),
        ]),
      )

      nx.meter_batch(Time.now + 60)

      expect(metric_rows(aws_server)).to be_empty
      expect(metric_rows(gcp_server)[described_class::BUCKET_SIZE_METRIC]).to eq(100_000_000_000)
    end

    # Signet errors are not Google::Apis::Error.
    it "treats a failed GCP token fetch as a metering failure, not a crash" do
      gcp_server = create_gcp_server
      expect(Google::Auth::ServiceAccountCredentials).to receive(:make_creds)
        .and_raise(Signet::AuthorizationError.new("bad token"))

      nx.meter_batch(Time.now + 60)
      expect(metric_rows(gcp_server)).to be_empty
    end

    it "lets a database error escape rather than reporting it as a metering failure" do
      aws_server
      expect_cloudwatch
      expect(cloudwatch).to receive(:get_metric_data).and_raise(Sequel::DatabaseDisconnectError.new("gone"))

      expect { nx.meter_batch(Time.now + 60) }.to raise_error(Sequel::DatabaseDisconnectError)
    end

    it "counts buckets that went quiet rather than naming each one" do
      DB[:postgres_int_metric_monitor].insert(
        postgres_server_id: aws_server.id, metric_name: described_class::BUCKET_SIZE_METRIC,
        value: 5_000_000_000_000, observed_at: Time.now - described_class::SWEEP_INTERVAL_SECONDS - 60,
      )
      expect_cloudwatch
      expect(cloudwatch).to receive(:get_metric_data).and_return(metric_data(nil))
      expect(Clog).to receive(:emit).with("postgres backup buckets stopped reporting", {stale: 1}).and_call_original

      nx.meter_batch(Time.now + 60)

      expect(metric_rows(aws_server)).to eq(described_class::BUCKET_SIZE_METRIC => 5_000_000_000_000)
    end

    # Stubbed because meter_batch checks its deadline before any provider call,
    # so truncation cannot be produced at the wire.
    it "leaves a server due rather than zeroing it when the batch was cut short" do
      aws_server
      expect(PostgresTimeline).to receive(:bucket_size_bytes).and_return([{}, true])
      expect(Clog).to receive(:emit).with("postgres backup metering ran out of budget mid-batch",
        {location: "aws-us-west-2"}).and_call_original

      nx.meter_batch(Time.now + 60)

      expect(metric_rows(aws_server)).to be_empty
      expect(described_class.new(nx.strand).due_servers).to eq([aws_server])
    end

    # due_servers eager-loads the timeline, so a switch completing before the
    # write would attribute the old bucket's size to the new one.
    it "discards a reading whose timeline was switched while measuring" do
      aws_server
      expect_cloudwatch
      expect(cloudwatch).to receive(:get_metric_data) do
        aws_server.this.update(timeline_id: create_postgres_timeline(location_id: aws_location.id).id)
        metric_data(5_000_000_000.0)
      end

      nx.meter_batch(Time.now + 60)

      expect(metric_rows(aws_server)).to be_empty
    end

    it "counts and names a server whose row is gone" do
      aws_server
      expect_cloudwatch
      expect(cloudwatch).to receive(:get_metric_data) do
        DB[:postgres_server].where(id: aws_server.id).delete
        metric_data(5_000_000_000.0)
      end
      expect(Clog).to receive(:emit).with("postgres backup metering skipped locked or deleted servers", {skipped: 1, servers: [aws_server.ubid]}).and_call_original

      nx.meter_batch(Time.now + 60)

      expect(metric_rows(aws_server)).to be_empty
    end

    it "says nothing when every bucket measured" do
      aws_server
      expect_cloudwatch
      expect(cloudwatch).to receive(:get_metric_data).and_return(metric_data(1.0))
      expect(Clog).not_to receive(:emit).with("postgres backup metering could not measure some locations", anything)
      expect(Clog).not_to receive(:emit).with("postgres backup buckets stopped reporting", anything)
      expect(Clog).not_to receive(:emit).with("postgres backup metering ran out of budget")

      nx.meter_batch(Time.now + 60)
    end
  end

  # The whole label, with only the HTTP boundary stubbed.
  describe "end to end" do
    it "turns a CloudWatch datapoint into both rows for the right server" do
      cloudwatch = Aws::CloudWatch::Client.new(stub_responses: true, region: "us-west-2")
      cloudwatch.stub_responses(:get_metric_data, metric_data_results: [
        {id: "m0", timestamps: [Time.now], values: [200_000_000_000.0]},
      ])
      expect(Aws::CloudWatch::Client).to receive(:new).and_return(cloudwatch)
      replica_resource = create_running_resource
      replica = create_postgres_server(resource: replica_resource, timeline: aws_server.timeline, timeline_access: "fetch")

      expect { nx.wait }.to nap(described_class::INTERVAL_SECONDS)

      expect(metric_rows(aws_server)).to eq(
        described_class::BUCKET_SIZE_METRIC => 200_000_000_000,
        described_class::BILLABLE_METRIC => 200_000_000_000 - 64_000_000_000,
      )
      expect(metric_rows(replica)).to be_empty
    end
  end

  describe "#due_servers" do
    it "returns the server holding the timeline's push access" do
      server = aws_server
      expect(nx.due_servers).to eq([server])
    end

    it "ignores a read replica sharing the parent's timeline, so one bucket bills once" do
      replica_resource = create_running_resource
      create_postgres_server(resource: replica_resource, timeline: aws_server.timeline, timeline_access: "fetch")

      expect(nx.due_servers).to eq([aws_server])
    end

    it "ignores standbys, which also hold fetch access" do
      create_postgres_server(resource: aws_resource, timeline: aws_server.timeline, is_representative: false, timeline_access: "fetch")

      expect(nx.due_servers).to eq([aws_server])
    end

    it "skips a server measured within the sweep interval" do
      mark_measured(aws_server, Time.now)
      expect(nx.due_servers).to be_empty
    end

    it "still measures a server whose billable row is fresh but was never measured" do
      mark_measured(aws_server, Time.now, metric_name: described_class::BILLABLE_METRIC)
      expect(nx.due_servers).to eq([aws_server])
    end

    it "returns a server whose measurement has aged past the sweep interval" do
      mark_measured(aws_server, Time.now - described_class::SWEEP_INTERVAL_SECONDS - 60)
      expect(nx.due_servers).to eq([aws_server])
    end

    # A zero is retried hourly rather than daily.
    it "re-measures a zero well before the sweep interval" do
      mark_measured(aws_server, Time.now - described_class::ZERO_RETRY_SECONDS - 60, value: 0)
      expect(nx.due_servers).to eq([aws_server])
    end

    it "leaves a zero alone until the retry interval passes" do
      mark_measured(aws_server, Time.now, value: 0)
      expect(nx.due_servers).to be_empty
    end

    # Out of scope: the billed size is the local cache, not the data volume.
    it "skips a network-backed resource" do
      aws_resource.update(target_storage_configuration: PostgresResource.build_storage_configuration("gp3", 4096, nil, nil, cache: "bcache", vm_size: "m8gd.large"))
      aws_server

      expect(nx.due_servers).to be_empty
    end

    it "skips locations with no bucket-size metric to read" do
      hetzner_server = create_postgres_server(resource: create_running_resource(location_id: Location::HETZNER_FSN1_ID))
      expect(nx.due_servers).not_to include(hetzner_server)
    end

    it "skips resources on their way out" do
      aws_resource.incr_destroy
      expect(nx.due_servers).to be_empty
    end

    # Two push servers on one timeline would bill it twice.
    it "skips a departing primary that still holds push access after a promote" do
      promoted = create_postgres_server(resource: aws_resource, timeline: aws_server.timeline, is_representative: false, timeline_access: "push")
      aws_server.incr_destroy

      expect(nx.due_servers).to eq([promoted])
    end

    it "caps the number measured in one run and says what it deferred" do
      aws_server
      create_postgres_server(resource: create_running_resource)
      expect(Clog).to receive(:emit).with("postgres backup metering deferred some timelines", {due: 2, measuring: 1}).and_call_original

      expect(nx.due_servers(1).length).to eq(1)
    end

    it "says nothing when it is keeping up" do
      aws_server
      expect(Clog).not_to receive(:emit).with("postgres backup metering deferred some timelines", anything)

      expect(nx.due_servers(1).length).to eq(1)
    end
  end

  describe "recording a measurement" do
    it "records the measured bucket size and the billable remainder" do
      aws_server
      expect_cloudwatch
      expect(cloudwatch).to receive(:get_metric_data).and_return(metric_data(100_000_000_000.0))

      nx.meter_batch(Time.now + 60)

      expect(aws_server.billed_storage_bytes).to eq(64_000_000_000)
      expect(metric_rows(aws_server)).to eq(
        described_class::BUCKET_SIZE_METRIC => 100_000_000_000,
        described_class::BILLABLE_METRIC => 100_000_000_000 - 64_000_000_000,
      )
    end

    it "clamps the billable figure at zero rather than going negative" do
      aws_server
      expect_cloudwatch
      expect(cloudwatch).to receive(:get_metric_data).and_return(metric_data(1_000.0))

      nx.meter_batch(Time.now + 60)

      expect(metric_rows(aws_server)).to eq(
        described_class::BUCKET_SIZE_METRIC => 1_000,
        described_class::BILLABLE_METRIC => 0,
      )
    end

    it "records a zero when the provider reports no data for the bucket" do
      aws_server
      expect_cloudwatch
      expect(cloudwatch).to receive(:get_metric_data).and_return(metric_data(nil))
      expect(Clog).to receive(:emit).with("postgres backup bucket reported no data", hash_including(ubid: aws_server.timeline.ubid)).and_call_original
      expect(Clog).not_to receive(:emit).with("postgres backup metering ran out of budget mid-batch", anything)

      nx.meter_batch(Time.now + 60)

      expect(metric_rows(aws_server)).to eq(
        described_class::BUCKET_SIZE_METRIC => 0,
        described_class::BILLABLE_METRIC => 0,
      )
      # The exporter publishes observed_at verbatim.
      observed = DB[:postgres_int_metric_monitor]
        .where(postgres_server_id: aws_server.id).select_map(:observed_at)
      expect(observed).to all(be_within(60).of(Time.now))
    end
  end

  # Timestamps only advance on a wake.
  it "wakes often enough to put several datapoints in each billing window" do
    expect(described_class::INTERVAL_SECONDS * 3).to be <= described_class::BILLING_WINDOW_SECONDS
  end

  describe "#restamp_billable" do
    def observed(server, metric)
      DB[:postgres_int_metric_monitor]
        .where(postgres_server_id: server.id, metric_name: metric).get(:observed_at)
    end

    before do
      mark_measured(aws_server, Time.now - 3600)
      mark_measured(aws_server, Time.now - 3600, metric_name: described_class::BILLABLE_METRIC)
    end

    it "advances the billable timestamp for an eligible server" do
      expect { nx.restamp_billable }.to change { observed(aws_server, described_class::BILLABLE_METRIC) }
    end

    it "leaves the measurement timestamp alone, so the sweep clock still runs" do
      expect { nx.restamp_billable }.not_to change { observed(aws_server, described_class::BUCKET_SIZE_METRIC) }
    end

    it "does not advance a deactivated resource's timestamp" do
      aws_resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_state", "value" => "deactivated"}]))
      expect { nx.restamp_billable }.not_to change { observed(aws_server, described_class::BILLABLE_METRIC) }
    end
  end

  describe "eligibility, enforced in SQL so ineligible rows cannot hold the batch" do
    it "skips a server that is itself being destroyed" do
      aws_server.incr_destroying
      expect(nx.due_servers).to be_empty
    end

    it "skips a resource whose strand has left a running label" do
      aws_server
      aws_resource.strand.update(label: "destroy")
      expect(nx.due_servers).to be_empty
    end

    it "skips a resource with no strand at all" do
      aws_server
      aws_resource.strand.destroy
      expect(nx.due_servers).to be_empty
    end

    it "skips a resource that is still provisioning" do
      aws_server
      aws_resource.incr_initial_provisioning
      expect(nx.due_servers).to be_empty
    end

    it "skips a deactivated resource" do
      aws_server
      aws_resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_state", "value" => "deactivated"}]))
      expect(nx.due_servers).to be_empty
    end

    it "skips a resource already marked destroying" do
      aws_server
      aws_resource.incr_destroying
      expect(nx.due_servers).to be_empty
    end

    it "does not let an ineligible resource consume the batch" do
      deactivated = create_running_resource
      create_postgres_server(resource: deactivated)
      deactivated.update(tags: Sequel.pg_jsonb([{"key" => "chc_state", "value" => "deactivated"}]))
      wanted = aws_server

      expect(nx.due_servers(1).map(&:id)).to eq([wanted.id])
    end
  end

  # One credential and one provider call per location.
  describe "one call per location" do
    it "measures several servers in the same location in a single request" do
      cloudwatch = Aws::CloudWatch::Client.new(stub_responses: true, region: "us-west-2")
      cloudwatch.stub_responses(:get_metric_data, metric_data_results: [
        {id: "m0", timestamps: [Time.now], values: [1.0]},
        {id: "m1", timestamps: [Time.now], values: [1.0]},
        {id: "m2", timestamps: [Time.now], values: [1.0]},
      ])
      expect(Aws::CloudWatch::Client).to receive(:new).once.and_return(cloudwatch)
      expect(cloudwatch).to receive(:get_metric_data).once.and_call_original
      3.times { create_postgres_server(resource: create_running_resource) }

      nx.meter_batch(Time.now + 60)

      expect(DB[:postgres_int_metric_monitor].where(metric_name: described_class::BUCKET_SIZE_METRIC).count).to eq(3)
    end

    it "keeps the per-run cap inside what one provider call accepts" do
      expect(described_class::SERVERS_PER_RUN).to be <= PostgresTimeline::BUCKET_SIZE_QUERIES_PER_CALL
    end
  end
end
