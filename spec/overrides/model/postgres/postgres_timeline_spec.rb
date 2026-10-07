# frozen_string_literal: true

require_relative "../../../model/spec_helper"

RSpec.describe PostgresTimeline do
  def create_aws_location(name: "us-west-2")
    loc = Location.create(name:, display_name: "aws-#{name}", ui_name: "AWS #{name}", visible: true, provider: "aws")
    LocationCredentialAws.create_with_id(loc, access_key: "aws-access-key", secret_key: "aws-secret-key")
    loc
  end

  def create_gcp_location
    loc = Location.create(name: "us-central1", display_name: "gcp-us-central1", ui_name: "GCP US Central 1", visible: true, provider: "gcp")
    LocationCredentialGcp.create_with_id(loc, project_id: "test-project",
      service_account_email: "test@test-project.iam.gserviceaccount.com",
      credentials_json: '{"type":"service_account","project_id":"test-project"}')
    loc
  end

  def timeline(location)
    described_class.create(access_key: "k", secret_key: "s", location_id: location.id)
  end

  it "looks back past the observed publication lag" do
    expect(described_class::BUCKET_SIZE_LOOKBACK_SECONDS).to be >= 7 * 24 * 60 * 60
  end

  describe "on AWS" do
    let(:location) { create_aws_location }
    let(:cloudwatch) { Aws::CloudWatch::Client.new(stub_responses: true, region: "us-west-2") }

    before { allow(Aws::CloudWatch::Client).to receive(:new).and_return(cloudwatch) }

    it "measures a whole batch in one call, newest datapoint per bucket" do
      first, second = timeline(location), timeline(location)
      cloudwatch.stub_responses(:get_metric_data, metric_data_results: [
        {id: "m0", timestamps: [Time.now, Time.now - 86400], values: [4_200_000_000.4, 1.0]},
        {id: "m1", timestamps: [], values: []},
      ])

      expect(cloudwatch).to receive(:get_metric_data).once.and_call_original
      sizes, truncated = described_class.bucket_size_bytes(location, [first, second], deadline: Time.now + 60)

      # A bucket CloudWatch has no datapoint for is absent, not zero.
      expect(sizes).to eq(first.bucket_name => 4_200_000_000)
      expect(truncated).to be(false)
    end

    it "asks for the daily maximum of StandardStorage, newest first" do
      only = timeline(location)
      expect(cloudwatch).to receive(:get_metric_data) { |kwargs|
        expect(kwargs[:scan_by]).to eq("TimestampDescending")
        expect(kwargs[:metric_data_queries].length).to eq(1)
        query = kwargs[:metric_data_queries].first
        expect(query[:metric_stat][:stat]).to eq("Maximum")
        expect(query[:metric_stat][:period]).to eq(described_class::BUCKET_SIZE_PERIOD_SECONDS)
        expect(query[:metric_stat][:metric]).to eq(
          namespace: "AWS/S3",
          metric_name: "BucketSizeBytes",
          dimensions: [
            {name: "BucketName", value: only.bucket_name},
            {name: "StorageType", value: "StandardStorage"},
          ],
        )
        Aws::CloudWatch::Types::GetMetricDataOutput.new(metric_data_results: [])
      }

      expect(described_class.bucket_size_bytes(location, [only], deadline: Time.now + 60)).to eq([{}, false])
    end

    it "splits a batch larger than one call allows" do
      stub_const("PostgresTimeline::BUCKET_SIZE_QUERIES_PER_CALL", 1)
      first, second = timeline(location), timeline(location)
      cloudwatch.stub_responses(:get_metric_data,
        {metric_data_results: [{id: "m0", timestamps: [Time.now], values: [1.0]}]},
        {metric_data_results: [{id: "m0", timestamps: [Time.now], values: [2.0]}]})

      expect(cloudwatch).to receive(:get_metric_data).twice.and_call_original
      expect(described_class.bucket_size_bytes(location, [first, second], deadline: Time.now + 60))
        .to eq([{first.bucket_name => 1, second.bucket_name => 2}, false])
    end

    it "follows next_token rather than billing a later page as zero" do
      first, second = timeline(location), timeline(location)
      cloudwatch.stub_responses(:get_metric_data,
        {metric_data_results: [{id: "m0", timestamps: [Time.now], values: [1.0]}], next_token: "more"},
        {metric_data_results: [{id: "m1", timestamps: [Time.now], values: [2.0]}]})

      expect(cloudwatch).to receive(:get_metric_data).twice.and_call_original
      expect(described_class.bucket_size_bytes(location, [first, second], deadline: Time.now + 60))
        .to eq([{first.bucket_name => 1, second.bucket_name => 2}, false])
    end

    it "keeps the newest value when a bucket appears on more than one page" do
      only = timeline(location)
      cloudwatch.stub_responses(:get_metric_data,
        {metric_data_results: [{id: "m0", timestamps: [Time.now], values: [9.0]}], next_token: "more"},
        {metric_data_results: [{id: "m0", timestamps: [Time.now - 86400], values: [1.0]}]})

      expect(described_class.bucket_size_bytes(location, [only], deadline: Time.now + 60))
        .to eq([{only.bucket_name => 9}, false])
    end

    it "stops paging once the budget is spent" do
      only = timeline(location)
      cloudwatch.stub_responses(:get_metric_data,
        metric_data_results: [{id: "m0", timestamps: [Time.now], values: [1.0]}], next_token: "more")

      expect(cloudwatch).to receive(:get_metric_data).once.and_call_original
      expect(described_class.bucket_size_bytes(location, [only], deadline: Time.now - 1))
        .to eq([{only.bucket_name => 1}, true])
    end

    # A spent budget still measures one chunk.
    it "stops between chunks once the budget is spent" do
      stub_const("PostgresTimeline::BUCKET_SIZE_QUERIES_PER_CALL", 1)
      first, second = timeline(location), timeline(location)
      cloudwatch.stub_responses(:get_metric_data, metric_data_results: [{id: "m0", timestamps: [Time.now], values: [1.0]}])

      expect(cloudwatch).to receive(:get_metric_data).once.and_call_original
      expect(described_class.bucket_size_bytes(location, [first, second], deadline: Time.now - 1))
        .to eq([{first.bucket_name => 1}, true])
    end
  end

  describe "on GCP" do
    let(:location) { create_gcp_location }
    let(:monitoring) { Google::Apis::MonitoringV3::MonitoringService.new }

    before do
      allow(Google::Apis::MonitoringV3::MonitoringService).to receive(:new).and_return(monitoring)
      allow(Google::Auth::ServiceAccountCredentials).to receive(:make_creds).and_return(nil)
    end

    def series(bucket_name, double_value, end_time: "2026-10-07T00:00:00Z")
      Google::Apis::MonitoringV3::TimeSeries.new(
        resource: Google::Apis::MonitoringV3::MonitoredResource.new(labels: {"bucket_name" => bucket_name}),
        points: [
          Google::Apis::MonitoringV3::Point.new(
            interval: Google::Apis::MonitoringV3::TimeInterval.new(end_time:),
            value: Google::Apis::MonitoringV3::TypedValue.new(double_value:),
          ),
        ],
      )
    end

    it "measures every bucket in the project in one call, latest point each" do
      only = timeline(location)
      quiet = Google::Apis::MonitoringV3::TimeSeries.new(
        resource: Google::Apis::MonitoringV3::MonitoredResource.new(labels: {"bucket_name" => "ptquiet"}),
        points: nil,
      )
      expect(monitoring).to receive(:list_project_time_series).once.and_return(
        Google::Apis::MonitoringV3::ListTimeSeriesResponse.new(time_series: [
          series(only.bucket_name, 5.0e10),
          series("ptorphan", 1.0),
          quiet,
        ]),
      )

      # Orphan buckets ride along harmlessly; a bucket with no points is absent.
      expect(described_class.bucket_size_bytes(location, [only], deadline: Time.now + 60))
        .to eq([{only.bucket_name => 50_000_000_000, "ptorphan" => 1}, false])
    end

    it "follows pagination rather than billing a truncated page as zero" do
      only = timeline(location)
      expect(monitoring).to receive(:list_project_time_series).twice.and_return(
        Google::Apis::MonitoringV3::ListTimeSeriesResponse.new(time_series: [series("ptfirst", 1.0)], next_page_token: "more"),
        Google::Apis::MonitoringV3::ListTimeSeriesResponse.new(time_series: [series(only.bucket_name, 2.0)]),
      )

      expect(described_class.bucket_size_bytes(location, [only], deadline: Time.now + 60))
        .to eq([{"ptfirst" => 1, only.bucket_name => 2}, false])
    end

    it "stops paginating once the budget is spent" do
      only = timeline(location)
      expect(monitoring).to receive(:list_project_time_series).once.and_return(
        Google::Apis::MonitoringV3::ListTimeSeriesResponse.new(time_series: [series(only.bucket_name, 1.0)], next_page_token: "more"),
      )

      expect(described_class.bucket_size_bytes(location, [only], deadline: Time.now - 1))
        .to eq([{only.bucket_name => 1}, true])
    end

    # pageSize caps points, not series, so a series can span pages and the
    # later page must not overwrite a newer reading.
    it "keeps the newest point when one series spans pages" do
      only = timeline(location)
      expect(monitoring).to receive(:list_project_time_series).twice.and_return(
        Google::Apis::MonitoringV3::ListTimeSeriesResponse.new(
          time_series: [series(only.bucket_name, 9.0, end_time: "2026-10-07T00:00:00Z")], next_page_token: "more",
        ),
        Google::Apis::MonitoringV3::ListTimeSeriesResponse.new(
          time_series: [series(only.bucket_name, 1.0, end_time: "2026-10-05T00:00:00Z")],
        ),
      )

      expect(described_class.bucket_size_bytes(location, [only], deadline: Time.now + 60))
        .to eq([{only.bucket_name => 9}, false])
    end

    it "takes the latest point even when RFC3339 precision is mixed" do
      only = timeline(location)
      expect(monitoring).to receive(:list_project_time_series).and_return(
        Google::Apis::MonitoringV3::ListTimeSeriesResponse.new(time_series: [
          Google::Apis::MonitoringV3::TimeSeries.new(
            resource: Google::Apis::MonitoringV3::MonitoredResource.new(labels: {"bucket_name" => only.bucket_name}),
            points: series(only.bucket_name, 7.0, end_time: "2026-10-07T00:00:00.5Z").points +
              series(only.bucket_name, 3.0, end_time: "2026-10-06T00:00:00Z").points,
          ),
        ]),
      )

      expect(described_class.bucket_size_bytes(location, [only], deadline: Time.now + 60)).to eq([{only.bucket_name => 7}, false])
    end

    it "filters on the timeline bucket prefix and sums the storage classes away" do
      only = timeline(location)
      expect(monitoring).to receive(:list_project_time_series) { |name, **kwargs|
        expect(name).to eq("projects/test-project")
        expect(kwargs[:filter]).to include(%(resource.labels.bucket_name=starts_with("pt")))
        # These buckets report REGIONAL, so an AWS-shaped predicate matches nothing.
        expect(kwargs[:filter]).not_to include("storage_class")
        expect(kwargs[:aggregation_per_series_aligner]).to eq("ALIGN_MAX")
        expect(kwargs[:aggregation_cross_series_reducer]).to eq("REDUCE_SUM")
        Google::Apis::MonitoringV3::ListTimeSeriesResponse.new(time_series: nil)
      }

      expect(described_class.bucket_size_bytes(location, [only], deadline: Time.now + 60)).to eq([{}, false])
    end
  end

  it "has no measurable bucket size on metal" do
    location = Location[Location::HETZNER_FSN1_ID]
    expect { described_class.bucket_size_bytes(location, [timeline(location)], deadline: Time.now + 60) }
      .to raise_error(/not measurable on metal/)
  end

  # The generated dispatcher is what makes ProviderDispatcher's load-time
  # all-providers check apply.
  it "dispatches through the generated class method, not a hand-written one" do
    expect(described_class.singleton_class.instance_method(:bucket_size_bytes).owner)
      .to be(described_class.singleton_class)
    expect(described_class::Metal.singleton_methods(false)).to include(:bucket_size_bytes)
  end
end
