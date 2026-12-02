# frozen_string_literal: true

require "aws-sdk-core"
require "google/apis/monitoring_v3"

# Meters each Postgres timeline's backup bucket for billing: 1 strand for whole fleet
# Publishes two metrics per server: the bucket's size and the billable portion of that size.
# Billable size = max(0, bucket_size - server.billed_storage_bytes)
class Prog::Postgres::MeterBackupStorage < Prog::Base
  STRAND_ID = "ffffffff-ff00-833a-802d-005b0ec86222" # stzzzzzzzz021g0pg0pres1h25

  # Rows are only timestamped when this prog writes them, so the wake interval
  # is also the publishing rate.
  INTERVAL_SECONDS = 5 * 60
  BILLING_WINDOW_SECONDS = 15 * 60
  SWEEP_INTERVAL_SECONDS = 60 * 60 * 24

  RUN_BUDGET_SECONDS = 15
  SERVERS_PER_RUN = PostgresTimeline::BUCKET_SIZE_QUERIES_PER_CALL

  ZERO_RETRY_SECONDS = 60 * 60
  SKIPPED_LOG_LIMIT = 10

  # How long a figure keeps billing after its last successful measurement.
  STALE_MEASUREMENT_SECONDS = 2 * SWEEP_INTERVAL_SECONDS

  BUCKET_SIZE_METRIC = PostgresServer::BACKUP_BUCKET_SIZE_METRIC
  BILLABLE_METRIC = PostgresServer::BACKUP_BILLABLE_METRIC

  MEASURE_ERRORS = [
    Seahorse::Client::NetworkingError,
    Aws::Errors::ServiceError,
    Google::Apis::Error,
    Signet::AuthorizationError,
    Signet::RemoteServerError,
    Signet::UnexpectedStatusError,
  ].freeze

  label def wait
    if Config.postgres_backup_metering_enabled && Config.postgres_cp_metrics_export_enabled
      restamp_billable
      meter_batch(Time.now + RUN_BUDGET_SECONDS)
    end

    nap INTERVAL_SECONDS
  end

  # Republishes the billable figure for eligible servers every INTERVAL_SECONDS
  def restamp_billable
    rows = DB[:postgres_int_metric_monitor]

    # fetch path uses BUCKET_SIZE_METRIC which only refreshes every SWEEP_INTERVAL_SECONDS
    measured_recently = rows
      .where(metric_name: BUCKET_SIZE_METRIC)
      .where { observed_at > Time.now - STALE_MEASUREMENT_SECONDS }
      .select(:postgres_server_id)

    # update path changes BILLABLE_METRIC which needs to be published every INTERVAL_SECONDS
    rows
      .where(postgres_server_id: eligible_servers_dataset.select_map(:id), metric_name: BILLABLE_METRIC)
      .where(postgres_server_id: measured_recently)
      .update(observed_at: Sequel.function(:now))
  end

  # One call per location, since credentials and metrics are both scoped to the
  # cell. A location that fails writes nothing and is retried on the next wake.
  def meter_batch(deadline)
    failures = []
    measured = {}
    measured_timelines = {}
    stale = 0

    due_servers.group_by { it.timeline.location }.each do |location, servers|
      if Time.now > deadline
        Clog.emit("postgres backup metering ran out of budget")
        break
      end

      sizes, truncated = begin
        PostgresTimeline.bucket_size_bytes(location, servers.map(&:timeline), deadline:)
      rescue *MEASURE_ERRORS => ex
        # Narrow: a Sequel error must not be swallowed inside the transaction.
        failures << Util.exception_to_hash(ex, into: {location: location.display_name, servers: servers.length})
        next
      end

      Clog.emit("postgres backup metering ran out of budget mid-batch", {location: location.display_name}) if truncated

      servers.each do |server|
        bytes = sizes[server.timeline.bucket_name]
        # A batch cut short leaves a bucket unmeasured, which is not empty.
        next if bytes.nil? && truncated

        if bytes.nil?
          # A previous reading is kept rather than overwritten with a zero.
          if last_measurements[server.id]&.first.to_i > 0
            stale += 1
            next
          end

          Clog.emit("postgres backup bucket reported no data",
            {ubid: server.timeline.ubid, resource_ubid: server.resource.ubid})
          bytes = 0
        end

        measured[server.id] = {
          BUCKET_SIZE_METRIC => bytes,
          BILLABLE_METRIC => [0, bytes - server.billed_storage_bytes].max,
        }
        measured_timelines[server.id] = server.timeline_id
      end
    end

    # A switch during the batch leaves the reading describing the old bucket.
    current = lock_timeline_ids(measured.keys)
    skipped = measured.keys - current.keys
    measured.select! { |id, _| current[id] == measured_timelines[id] }

    # One statement for the wake, however many locations it covered.
    PostgresServer.bulk_record_cp_metrics(measured)

    if skipped.any?
      Clog.emit("postgres backup metering skipped locked or deleted servers",
        {skipped: skipped.length, servers: skipped.first(SKIPPED_LOG_LIMIT).map { UBID.to_ubid(it) }})
    end
    Clog.emit("postgres backup metering could not measure some locations", {failures:}) if failures.any?
    Clog.emit("postgres backup buckets stopped reporting", {stale:}) if stale > 0
  end

  # Leaves out a server whose row another transaction is changing, such as a
  # timeline switch, and makes a switch that starts later wait for this wake's write.
  def lock_timeline_ids(server_ids)
    PostgresServer.where(id: server_ids).for_share.skip_locked.select_hash(:id, :timeline_id)
  end

  def due_servers(per_run = SERVERS_PER_RUN)
    dataset = due_servers_dataset
    servers = dataset
      .limit(per_run)
      .eager(timeline: :location, vm: :vm_storage_volumes, resource: :location)
      .all

    if servers.length == per_run && (due = dataset.count) > per_run
      Clog.emit("postgres backup metering deferred some timelines", {due:, measuring: servers.length})
    end
    servers
  end

  # Servers that have push access on their timeline's bucket, on a resource that is billable.
  def eligible_servers_dataset
    PostgresServer
      .where(timeline_access: "push")
      .where(timeline_id: PostgresTimeline.where(location_id: Location.where(provider: %w[aws gcp]).select(:id)).select(:id))
      .where(resource_id: PostgresResource.billing_eligible.select(:id))
      # Network-backed resources are out of scope: their billed size is the
      # local cache, while the backups hold the data volume.
      .exclude(resource_id: PostgresResource.network_backed.select(:id))
      .exclude(id: Semaphore.where(name: %w[destroy destroying]).select(:strand_id))
  end

  def due_servers_dataset
    now = Time.now
    fresh = last_measurements.filter_map do |server_id, (value, observed_at)|
      server_id if observed_at > now - ((value > 0) ? SWEEP_INTERVAL_SECONDS : ZERO_RETRY_SECONDS)
    end
    eligible_servers_dataset.exclude(id: fresh)
  end

  def last_measurements
    @last_measurements ||= DB[:postgres_int_metric_monitor]
      .where(metric_name: BUCKET_SIZE_METRIC)
      .select_hash(:postgres_server_id, [:value, :observed_at])
  end
end
