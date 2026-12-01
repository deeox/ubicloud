# frozen_string_literal: true

require_relative "../../model/spec_helper"
require "aws-sdk-cloudwatch"

# A timeline switch, a server destroy and a metering wake serialise on the
# server's row lock. This needs two real DB connections, so it opts out of
# the wrapping rollback-only transaction and cleans up its own committed rows.
RSpec.describe Prog::Postgres::MeterBackupStorage, :no_db_transaction do
  let(:nx) { described_class.new(Strand.new(prog: "Postgres::MeterBackupStorage", label: "wait")) }
  let(:ids) {
    {project: Project, location: Location, resource: PostgresResource, timeline: PostgresTimeline, vm: Vm, server: PostgresServer}
      .transform_values(&:generate_uuid)
  }
  let(:server) { PostgresServer[ids[:server]] }
  let(:metric_rows) { DB[:postgres_int_metric_monitor].where(postgres_server_id: server.id) }
  let(:wake_lock) { -> { nx.lock_timeline_ids([server.id]) } }
  # What switch_to_new_timeline takes before anything else.
  let(:switch_lock) { -> { server.this.for_no_key_update.get(:id) } }

  # The least a server needs to be due for metering.
  before do
    allow(Config).to receive(:postgres_cp_metrics_export_enabled).and_return(true)
    project_id, location_id = ids.values_at(:project, :location)
    DB[:project].insert(id: project_id, name: "postgres-service")
    DB[:location].insert(id: location_id, project_id:, name: "us-west-2", display_name: "aws-us-west-2", ui_name: "aws-us-west-2", visible: true, provider: "aws")
    LocationCredentialAws.create_with_id(location_id, access_key: "access-key-id", secret_key: "secret-access-key")
    PostgresResource.create_with_id(ids[:resource], project_id:, location_id:, name: "pg", target_vm_size: "m8gd.large",
      target_storage_size_gib: 118, superuser_password: "password", target_version: "17")
    DB[:strand].insert(id: ids[:resource], prog: "Postgres::PostgresResourceNexus", label: "wait")
    DB[:postgres_timeline].insert(id: ids[:timeline], location_id:)
    DB[:vm].insert(id: ids[:vm], project_id:, location_id:, name: "pg-vm", unix_user: "ubi", public_key: "key", boot_image: "image",
      family: "m8gd", cores: 1, vcpus: 2, memory_gib: 8)
    DB[:postgres_server].insert(id: ids[:server], resource_id: ids[:resource], timeline_id: ids[:timeline], vm_id: ids[:vm],
      version: "17", timeline_access: "push")
    nx
    server
  end

  after do
    metric_rows.delete
    DB[:deleted_record].where(record_id: ids[:server]).delete
    DB[:postgres_server].where(id: ids[:server]).delete
    DB[:vm].where(id: ids[:vm]).delete
    switched_to = DB[:postgres_timeline].where(parent_id: ids[:timeline])
    DB[:strand].where(id: switched_to.select(:id)).delete
    switched_to.delete
    DB[:postgres_timeline].where(id: ids[:timeline]).delete
    DB[:strand].where(id: ids[:resource]).delete
    DB[:postgres_resource].where(id: ids[:resource]).delete
    DB[:location_credential_aws].where(id: ids[:location]).delete
    DB[:location].where(id: ids[:location]).delete
    DB[:project].where(id: ids[:project]).delete
  end

  def while_another_transaction_holds(lock)
    ready = Queue.new
    release = Queue.new
    holder = Thread.new do
      DB.transaction do
        lock.call
        ready.push(true)
        release.pop
      end
    end

    begin
      raise "holder never took its lock" unless ready.pop(timeout: 10)

      DB.transaction(rollback: :always) do
        DB.run("SET LOCAL lock_timeout = '1s'")
        yield
      end
    ensure
      release.push(true)
      holder.join
    end
  end

  it "measures nothing for a server whose timeline switch is in flight, without waiting for it" do
    cloudwatch = instance_double(Aws::CloudWatch::Client)
    expect(Aws::CloudWatch::Client).to receive(:new).and_return(cloudwatch)
    expect(cloudwatch).to receive(:get_metric_data).and_return(Aws::CloudWatch::Types::GetMetricDataOutput.new(
      metric_data_results: [Aws::CloudWatch::Types::MetricDataResult.new(id: "m0", timestamps: [Time.now], values: [5_000_000_000.0])],
    ))
    expect(Clog).to receive(:emit).with("postgres backup metering skipped locked or deleted servers", {skipped: 1, servers: [server.ubid]}).and_call_original

    while_another_transaction_holds(switch_lock) do
      nx.meter_batch(Time.now + 60)
      expect(metric_rows.count).to eq(0)
    end
  end

  # The VM has no sshable, so the switch itself would fail at its wal-g stop:
  # a lock timeout means the lock came first.
  it "makes a timeline switch wait, before it does anything else, while a wake is about to write for the server" do
    while_another_transaction_holds(wake_lock) do
      expect { server.switch_to_new_timeline }.to raise_error(Sequel::DatabaseLockTimeout)
    end
  end

  # A Hetzner timeline has no blob storage, so the switch runs without SSH.
  it "has a timeline switch remove a metric row a wake wrote while the switch waited on it" do
    DB[:postgres_resource].where(id: ids[:resource]).update(location_id: Location::HETZNER_HEL1_ID)
    DB[:postgres_timeline].where(id: ids[:timeline]).update(location_id: Location::HETZNER_HEL1_ID)
    written = Queue.new
    release = Queue.new
    wake = Thread.new do
      DB.transaction do
        wake_lock.call
        metric_rows.insert(postgres_server_id: server.id, metric_name: described_class::BUCKET_SIZE_METRIC, value: 5, observed_at: Time.now)
        written.push(true)
        release.pop
      end
    end
    switch = nil

    begin
      raise "wake never wrote" unless written.pop(timeout: 10)

      switch = Thread.new { DB.transaction { server.switch_to_new_timeline } }
      waiting = DB[:pg_stat_activity]
        .where(datname: Sequel.function(:current_database), wait_event_type: "Lock")
        .where(Sequel.like(:query, "%FOR NO KEY UPDATE%"))
      deadline = Time.now + 10
      sleep 0.05 while waiting.empty? && Time.now < deadline
      expect(waiting.count).to eq(1)
    ensure
      release.push(true)
      wake.join
      switch&.join
    end

    expect(metric_rows.count).to eq(0)
    expect(server.this.get(:timeline_id)).not_to eq(ids[:timeline])
  end

  it "has a server destroy remove a metric row a wake wrote while the destroy waited on it" do
    written = Queue.new
    release = Queue.new
    wake = Thread.new do
      DB.transaction do
        wake_lock.call
        metric_rows.insert(postgres_server_id: server.id, metric_name: described_class::BUCKET_SIZE_METRIC, value: 5, observed_at: Time.now)
        written.push(true)
        release.pop
      end
    end
    destroy = nil

    begin
      raise "wake never wrote" unless written.pop(timeout: 10)

      destroy = Thread.new { server.destroy }
      waiting = DB[:pg_stat_activity]
        .where(datname: Sequel.function(:current_database), wait_event_type: "Lock")
        .where(Sequel.like(:query, 'DELETE FROM "postgres_server"%'))
      deadline = Time.now + 10
      sleep 0.05 while waiting.empty? && Time.now < deadline
      expect(waiting.count).to eq(1)
    ensure
      release.push(true)
      wake.join
      destroy&.join
    end

    expect(metric_rows.count).to eq(0)
    expect(server.this.count).to eq(0)
  end
end
