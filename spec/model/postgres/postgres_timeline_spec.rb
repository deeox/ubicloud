# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe PostgresTimeline do
  subject(:postgres_timeline) { described_class.create(access_key: "dummy-access-key", secret_key: "dummy-secret-key", location_id: Location::HETZNER_FSN1_ID) }

  def create_aws_location(name: "us-west-2")
    loc = Location.create(
      name:,
      display_name: "aws-#{name}",
      ui_name: "AWS #{name}",
      visible: true,
      provider: "aws",
    )
    LocationCredentialAws.create_with_id(loc, access_key: "aws-access-key", secret_key: "aws-secret-key")
    loc
  end

  def create_gcp_location
    Location.create(name: "us-central1", display_name: "gcp-us-central1", ui_name: "GCP US Central 1", visible: true, provider: "gcp")
  end

  def create_minio_cluster
    project = Project.create(name: "minio-service")
    allow(Config).to receive(:postgres_service_project_id).and_return(project.id)
    MinioCluster.create(project_id: project.id, location_id: postgres_timeline.location_id, name: "test-mc", admin_user: "admin", admin_password: "pw", root_cert_1: "ca-bundle")
  end

  it "returns ubid as bucket name" do
    expect(postgres_timeline.bucket_name).to eq(postgres_timeline.ubid)
  end

  it "returns walg config for metal" do
    expect(postgres_timeline).to receive(:blob_storage).and_return(instance_double(MinioCluster, url: "https://blob-endpoint"))

    walg_config = <<-WALG_CONF
WALG_S3_PREFIX=s3://#{postgres_timeline.ubid}
WALG_S3_MAX_PART_SIZE=16777216
AWS_ENDPOINT=https://blob-endpoint
AWS_ACCESS_KEY_ID=dummy-access-key
AWS_SECRET_ACCESS_KEY=dummy-secret-key

AWS_REGION=us-east-1
AWS_S3_FORCE_PATH_STYLE=true
PGHOST=/var/run/postgresql
PGDATA=/dat/16/data
    WALG_CONF

    expect(postgres_timeline.generate_walg_config(16, instance_double(PostgresServer))).to eq(walg_config)
  end

  it "returns walg config for aws" do
    postgres_timeline.update(location_id: create_aws_location(name: "us-east-2").id)
    expect(postgres_timeline).to receive(:blob_storage).and_return(instance_double(MinioCluster, url: "https://blob-endpoint"))

    walg_config = <<-WALG_CONF
WALG_S3_PREFIX=s3://#{postgres_timeline.ubid}
AWS_ENDPOINT=https://blob-endpoint
AWS_ACCESS_KEY_ID=dummy-access-key
AWS_SECRET_ACCESS_KEY=dummy-secret-key

AWS_REGION=us-east-2
AWS_S3_FORCE_PATH_STYLE=true
PGHOST=/var/run/postgresql
PGDATA=/dat/16/data
    WALG_CONF

    expect(postgres_timeline.generate_walg_config(16, instance_double(PostgresServer))).to eq(walg_config)
  end

  it "returns walg config without keys when vm has iam_role for metal" do
    postgres_timeline.update(access_key: nil, secret_key: nil)
    expect(postgres_timeline).to receive(:blob_storage).and_return(instance_double(MinioCluster, url: "https://blob-endpoint"))

    walg_config = <<-WALG_CONF
WALG_S3_PREFIX=s3://#{postgres_timeline.ubid}
WALG_S3_MAX_PART_SIZE=16777216
AWS_ENDPOINT=https://blob-endpoint

AWS_REGION=us-east-1
AWS_S3_FORCE_PATH_STYLE=true
PGHOST=/var/run/postgresql
PGDATA=/dat/17/data
    WALG_CONF

    expect(postgres_timeline.generate_walg_config(17, instance_double(PostgresServer))).to eq(walg_config)
  end

  it "returns walg config without keys when vm has iam_role for aws" do
    postgres_timeline.update(access_key: nil, secret_key: nil, location_id: create_aws_location(name: "us-east-2").id)
    expect(postgres_timeline).to receive(:blob_storage).and_return(instance_double(MinioCluster, url: "https://blob-endpoint"))

    walg_config = <<-WALG_CONF
WALG_S3_PREFIX=s3://#{postgres_timeline.ubid}
AWS_ENDPOINT=https://blob-endpoint

AWS_REGION=us-east-2
AWS_S3_FORCE_PATH_STYLE=true
PGHOST=/var/run/postgresql
PGDATA=/dat/17/data
    WALG_CONF

    expect(postgres_timeline.generate_walg_config(17, instance_double(PostgresServer))).to eq(walg_config)
  end

  it "appends hardware-sized wal-g config for aws when the feature is enabled (O_DIRECT on)" do
    postgres_timeline.update(location_id: create_aws_location(name: "us-east-2").id)
    expect(postgres_timeline).to receive(:blob_storage).and_return(instance_double(MinioCluster, url: "https://blob-endpoint"))
    allow(postgres_timeline).to receive(:leader).and_return(instance_double(PostgresServer,
      resource: instance_double(PostgresResource, project: instance_double(Project, get_ff_postgres_walg_optimized_config_disabled: false, get_ff_postgres_walg_direct_io_disabled: false))))
    server = instance_double(PostgresServer, vm: instance_double(Vm, vcpus: 48, memory_gib: 384),
      storage_device_paths: ["/dev/nvme1n1", "/dev/nvme2n1", "/dev/nvme3n1"],
      resource: instance_double(PostgresResource, target_vm_size: "i8ge.12xlarge"))

    config = postgres_timeline.generate_walg_config(17, server)
    expect(config).to include("WALG_UPLOAD_DISK_CONCURRENCY=24")   # i8ge dense NVMe -> 1/2 vCPU under O_DIRECT
    expect(config).to include("WALG_S3_MAX_PART_SIZE=#{64 * 1024 * 1024}")
    expect(config).to include("WALG_DOWNLOAD_CONCURRENCY=48")
    expect(config).to include("WALG_DIRECT_IO=true")
    expect(config).to include("WALG_DIRECT_IO_BLOCK_COUNT=#{3 * 256}")   # drive count = RAID0 members (storage_device_paths)
  end

  it "uses buffered config (no O_DIRECT) when walg_config is on but direct_io is off" do
    postgres_timeline.update(location_id: create_aws_location(name: "us-east-2").id)
    expect(postgres_timeline).to receive(:blob_storage).and_return(instance_double(MinioCluster, url: "https://blob-endpoint"))
    allow(postgres_timeline).to receive(:leader).and_return(instance_double(PostgresServer,
      resource: instance_double(PostgresResource, project: instance_double(Project, get_ff_postgres_walg_optimized_config_disabled: nil, get_ff_postgres_walg_direct_io_disabled: true))))
    server = instance_double(PostgresServer, vm: instance_double(Vm, vcpus: 48, memory_gib: 384),
      resource: instance_double(PostgresResource, target_vm_size: "i8ge.12xlarge"))

    config = postgres_timeline.generate_walg_config(17, server)
    expect(config).to include("WALG_UPLOAD_DISK_CONCURRENCY=24")   # 1/2 vCPU (buffered; cpu.weight governs impact)
    expect(config).not_to include("WALG_DIRECT_IO")
  end

  it "omits wal-g config for aws when the feature is disabled (default no-op)" do
    postgres_timeline.update(location_id: create_aws_location(name: "us-east-2").id)
    expect(postgres_timeline).to receive(:blob_storage).and_return(instance_double(MinioCluster, url: "https://blob-endpoint"))
    allow(postgres_timeline).to receive(:leader).and_return(instance_double(PostgresServer,
      resource: instance_double(PostgresResource, project: instance_double(Project, get_ff_postgres_walg_optimized_config_disabled: true))))

    expect(postgres_timeline.generate_walg_config(17, instance_double(PostgresServer))).not_to include("WALG_UPLOAD_DISK_CONCURRENCY")
  end

  it "leaves stock config for aws when enabled but the server has no vm yet" do
    postgres_timeline.update(location_id: create_aws_location(name: "us-east-2").id)
    expect(postgres_timeline).to receive(:blob_storage).and_return(instance_double(MinioCluster, url: "https://blob-endpoint"))
    allow(postgres_timeline).to receive(:leader).and_return(instance_double(PostgresServer,
      resource: instance_double(PostgresResource, project: instance_double(Project, get_ff_postgres_walg_optimized_config_disabled: false))))

    expect(postgres_timeline.generate_walg_config(17, instance_double(PostgresServer, vm: nil))).not_to include("WALG_UPLOAD_DISK_CONCURRENCY")
  end

  it "leaves stock config when the timeline has no push-leader yet" do
    postgres_timeline.update(location_id: create_aws_location(name: "us-east-2").id)
    expect(postgres_timeline).to receive(:blob_storage).and_return(instance_double(MinioCluster, url: "https://blob-endpoint"))

    expect(postgres_timeline.generate_walg_config(17, instance_double(PostgresServer))).not_to include("WALG_UPLOAD_DISK_CONCURRENCY")
  end

  it "returns nil walg_config_params for metal (stock config, no hardware sizing)" do
    expect(postgres_timeline.walg_config_params(instance_double(PostgresServer))).to be_nil
  end

  it "returns walg_config_region for metal" do
    expect(postgres_timeline.walg_config_region).to eq("us-east-1")
  end

  it "returns walg_config_region for aws" do
    postgres_timeline.update(location_id: create_aws_location.id)
    expect(postgres_timeline.walg_config_region).to eq("us-west-2")
  end

  describe "#need_backup?" do
    let(:sshable) { Sshable.new }
    let(:leader) {
      instance_double(
        PostgresServer,
        strand: instance_double(Strand, label: "wait"),
        vm: instance_double(Vm, sshable:),
      )
    }

    before do
      allow(postgres_timeline).to receive(:leader).and_return(leader).at_least(:once)
    end

    it "returns false as backup needed if there is no backup endpoint is set" do
      expect(postgres_timeline).to receive(:blob_storage).and_return(nil)
      expect(postgres_timeline.need_backup?).to be(false)
    end

    it "returns false as backup needed if there is no leader" do
      expect(postgres_timeline).to receive(:blob_storage).and_return("dummy-blob-storage")
      expect(postgres_timeline).to receive(:leader).and_return(nil)
      expect(postgres_timeline.need_backup?).to be(false)
    end

    it "returns true if no backup has been started yet" do
      expect(postgres_timeline).to receive(:blob_storage).and_return("dummy-blob-storage").twice
      expect(sshable).to receive(:_cmd).and_return("NotStarted", "Failed")
      expect(postgres_timeline.need_backup?).to be(true)
      expect(postgres_timeline.need_backup?).to be(true)
    end

    it "returns true if the previous backup is older than backup_period_hours" do
      expect(postgres_timeline).to receive(:blob_storage).and_return("dummy-blob-storage").twice
      expect(postgres_timeline).to receive(:latest_backup_started_at).and_return(Time.now - 60 * 60 * 25).exactly(4).times
      expect(sshable).to receive(:_cmd).and_return("NotStarted")
      expect(postgres_timeline.need_backup?).to be(true)
      postgres_timeline.update(backup_period_hours: 48)
      expect(postgres_timeline.need_backup?).to be(false)
    end

    it "returns false if the previous backup is within backup_period_hours" do
      expect(postgres_timeline).to receive(:blob_storage).and_return("dummy-blob-storage").twice
      expect(postgres_timeline).to receive(:latest_backup_started_at).and_return(Time.now - 60 * 60 * 23).exactly(4).times
      expect(sshable).to receive(:_cmd).and_return("NotStarted")
      expect(postgres_timeline.need_backup?).to be(false)
      postgres_timeline.update(backup_period_hours: 12)
      expect(postgres_timeline.need_backup?).to be(true)
    end

    it "returns false if a backup is currently in progress" do
      expect(postgres_timeline).to receive(:blob_storage).and_return("dummy-blob-storage")
      expect(sshable).to receive(:_cmd).and_return("InProgress")
      expect(postgres_timeline.need_backup?).to be(false)
    end

    it "returns true when take_backup_for_converge semaphore is set, even if last backup is recent" do
      expect(postgres_timeline).to receive(:blob_storage).and_return("dummy-blob-storage")
      postgres_timeline.update(latest_backup_started_at: Time.now)
      Strand.create_with_id(postgres_timeline, prog: "Postgres::PostgresTimelineNexus", label: "wait")
      postgres_timeline.incr_take_backup_for_converge
      expect(postgres_timeline.need_backup?).to be(true)
    end
  end

  describe "backup window" do
    let(:now) { Time.utc(2026, 11, 4, 10, 30) }

    before do
      allow(Time).to receive(:now).and_return(now)
    end

    it "opens slots every period from the start hour" do
      postgres_timeline.update(latest_backup_started_at: now, backup_window_start_at: 9, backup_period_hours: 24)
      expect(postgres_timeline.backup_slot_open_at).to eq(Time.utc(2026, 11, 4, 9))
      expect(postgres_timeline.next_backup_slot_at).to eq(Time.utc(2026, 11, 5, 9))

      postgres_timeline.update(backup_window_start_at: 23, backup_period_hours: 24)
      expect(postgres_timeline.backup_slot_open_at).to eq(Time.utc(2026, 11, 3, 23))
      expect(postgres_timeline.next_backup_slot_at).to eq(Time.utc(2026, 11, 4, 23))

      postgres_timeline.update(backup_window_start_at: 0, backup_period_hours: 6, backup_retention_days: 8)
      expect(postgres_timeline.backup_slot_open_at).to eq(Time.utc(2026, 11, 4, 6))
      expect(postgres_timeline.next_backup_slot_at).to eq(Time.utc(2026, 11, 4, 12))

      postgres_timeline.update(backup_window_start_at: 0, backup_period_hours: 168, backup_retention_days: 35)
      expect(postgres_timeline.next_backup_slot_at).to eq(Time.utc(2026, 11, 5))
    end

    it "reports the latest slot as the next one until it has its backup" do
      postgres_timeline.update(backup_window_start_at: 9, backup_period_hours: 24)
      expect(postgres_timeline.next_backup_slot_at).to eq(Time.utc(2026, 11, 4, 9))
      postgres_timeline.update(latest_backup_started_at: now)
      expect(postgres_timeline.next_backup_slot_at).to eq(Time.utc(2026, 11, 5, 9))
    end

    it "has no next slot without a window" do
      expect(postgres_timeline.next_backup_slot_at).to be_nil
    end

    it "returns the schedule columns" do
      postgres_timeline.update(backup_window_start_at: 3, backup_retention_days: 10, backup_period_hours: 12)
      expect(postgres_timeline.backup_schedule).to eq(backup_window_start_at: 3, backup_retention_days: 10, backup_period_hours: 12)
    end

    it "is due without a backup or when the last one started before the latest slot opened" do
      postgres_timeline.update(backup_window_start_at: 9)
      expect(postgres_timeline.backup_due?).to be(true)
      postgres_timeline.update(latest_backup_started_at: Time.utc(2026, 11, 3, 12))
      expect(postgres_timeline.backup_due?).to be(true)
      postgres_timeline.update(latest_backup_started_at: Time.utc(2026, 11, 4, 9))
      expect(postgres_timeline.backup_due?).to be(false)
    end

    describe "validation" do
      it "accepts every period option and the boundaries" do
        described_class::BACKUP_PERIOD_HOURS_OPTIONS.each do |period|
          postgres_timeline.set(backup_window_start_at: 23, backup_period_hours: period, backup_retention_days: 35)
          expect(postgres_timeline.valid?).to be(true), "period #{period}"
        end
        postgres_timeline.set(backup_window_start_at: 0, backup_period_hours: 6, backup_retention_days: 1)
        expect(postgres_timeline.valid?).to be(true)
      end

      it "rejects out of range values" do
        postgres_timeline.set(backup_window_start_at: 24, backup_period_hours: 5, backup_retention_days: 36)
        expect(postgres_timeline.valid?).to be(false)
        expect(postgres_timeline.errors).to eq(
          backup_window_start_at: ["must be between 0 and 23"],
          backup_period_hours: ["must be one of 6, 8, 12, 24, 48, 72, 168"],
          backup_retention_days: ["must be between 1 and 35"],
        )
      end

      it "lists periods longer than 24 hours only when asked, and always the current one" do
        expect(postgres_timeline.backup_period_hours_options(long_periods: false)).to eq([6, 8, 12, 24])
        expect(postgres_timeline.backup_period_hours_options(long_periods: true)).to eq([6, 8, 12, 24, 48, 72, 168])
        postgres_timeline.this.update(backup_period_hours: 72)
        postgres_timeline.refresh
        expect(postgres_timeline.backup_period_hours_options(long_periods: false)).to eq([6, 8, 12, 24, 72])
      end
    end

    describe "#need_backup?" do
      let(:sshable) { postgres_timeline.leader.vm.sshable }

      before do
        create_minio_cluster
        resource = create_postgres_resource(project: Project.create(name: "test-project"), location_id: postgres_timeline.location_id)
        create_postgres_server(resource:, timeline: postgres_timeline)
      end

      it "skips a backup that started in the current slot" do
        postgres_timeline.update(backup_window_start_at: 9, latest_backup_started_at: Time.utc(2026, 11, 4, 9, 20))
        expect(postgres_timeline.need_backup?).to be(false)
      end

      it "backs up in a slot even if the last backup started late in the previous slot" do
        postgres_timeline.update(backup_window_start_at: 9, latest_backup_started_at: Time.utc(2026, 11, 3, 12, 40))
        expect(sshable).to receive(:_cmd).and_return("NotStarted")
        expect(postgres_timeline.need_backup?).to be(true)
      end

      it "backs up in a slot when none was ever started" do
        postgres_timeline.update(backup_window_start_at: 9)
        expect(sshable).to receive(:_cmd).and_return("NotStarted")
        expect(postgres_timeline.need_backup?).to be(true)
      end

      it "does not start a second backup while one is in progress" do
        postgres_timeline.update(backup_window_start_at: 9)
        expect(sshable).to receive(:_cmd).and_return("InProgress")
        expect(postgres_timeline.need_backup?).to be(false)
      end

      it "skips outside the slot once the slot's backup has started" do
        postgres_timeline.update(backup_window_start_at: 6, latest_backup_started_at: Time.utc(2026, 11, 4, 8))
        expect(postgres_timeline.need_backup?).to be(false)
      end

      it "backs up outside the slot when the slot's backup was missed" do
        postgres_timeline.update(backup_window_start_at: 6, latest_backup_started_at: Time.utc(2026, 11, 3, 8))
        expect(sshable).to receive(:_cmd).and_return("NotStarted")
        expect(postgres_timeline.need_backup?).to be(true)
      end

      it "backs up outside the slot for converge" do
        postgres_timeline.update(backup_window_start_at: 6, latest_backup_started_at: Time.utc(2026, 11, 4, 8))
        Strand.create_with_id(postgres_timeline, prog: "Postgres::PostgresTimelineNexus", label: "wait")
        postgres_timeline.incr_take_backup_for_converge
        expect(postgres_timeline.need_backup?).to be(true)
      end
    end
  end

  it "#provider_dispatcher_group_name delegates to location" do
    expect(postgres_timeline.provider_dispatcher_group_name).to eq("metal")
  end

  describe "#any_archived_wal?" do
    def blob(key)
      instance_double(Minio::Client::Blob, key: "wal_005/#{key}")
    end

    it "returns false if blob storage is not configured" do
      expect(postgres_timeline).to receive(:blob_storage).and_return(nil)
      expect(described_class.any_archived_wal?(postgres_timeline)).to be false
    end

    context "with blob storage" do
      before do
        allow(postgres_timeline).to receive(:blob_storage).and_return(instance_double(MinioCluster))
      end

      it "returns false when no WAL segments archived" do
        expect(postgres_timeline).to receive(:list_objects).with("wal_005/").and_return([])
        expect(postgres_timeline.any_archived_wal?).to be false
      end

      it "returns true when a WAL segment is archived" do
        expect(postgres_timeline).to receive(:list_objects).with("wal_005/").and_return([blob("000000010000000200000003.lz4")])
        expect(postgres_timeline.any_archived_wal?).to be true
      end

      it "ignores non-segment keys like timeline history files" do
        expect(postgres_timeline).to receive(:list_objects).with("wal_005/").and_return([blob("00000002.history")])
        expect(postgres_timeline.any_archived_wal?).to be false
      end
    end
  end

  describe "#latest_backup_label_before_target" do
    it "returns most recent backup before given target" do
      most_recent_backup_time = Time.now
      expect(postgres_timeline).to receive(:backups).and_return(
        [
          instance_double(Minio::Client::Blob, key: "basebackups_005/0001_backup_stop_sentinel.json", last_modified: most_recent_backup_time - 200),
          instance_double(Minio::Client::Blob, key: "basebackups_005/0002_backup_stop_sentinel.json", last_modified: most_recent_backup_time - 100),
          instance_double(Minio::Client::Blob, key: "basebackups_005/0003_backup_stop_sentinel.json", last_modified: most_recent_backup_time),
        ],
      )

      expect(postgres_timeline.latest_backup_label_before_target(target: most_recent_backup_time - 50)).to eq("0002")
    end

    it "raises error if no backups before given target" do
      expect(postgres_timeline).to receive(:backups).and_return([])

      expect { postgres_timeline.latest_backup_label_before_target(target: Time.now) }.to raise_error RuntimeError, "BUG: no backup found"
    end
  end

  it "returns empty array if blob storage is not configured" do
    expect(postgres_timeline).to receive(:blob_storage).and_return(nil)
    expect(postgres_timeline.backups).to eq([])
  end

  it "returns empty array if user is not created yet" do
    expect(postgres_timeline).to receive(:blob_storage).and_return(instance_double(MinioCluster, url: "https://blob-endpoint", root_certs: "certs")).at_least(:once)
    minio_client = instance_double(Minio::Client)
    expect(minio_client).to receive(:list_objects).and_raise(RuntimeError.new("The Access Key Id you provided does not exist in our records."))
    expect(Minio::Client).to receive(:new).and_return(minio_client)
    expect(postgres_timeline.backups).to eq([])
  end

  it "re-raises exceptions other than missin access key" do
    expect(postgres_timeline).to receive(:blob_storage).and_return(instance_double(MinioCluster, url: "https://blob-endpoint", root_certs: "certs")).at_least(:once)
    minio_client = instance_double(Minio::Client)
    expect(minio_client).to receive(:list_objects).and_raise(RuntimeError.new("some error"))
    expect(Minio::Client).to receive(:new).and_return(minio_client)
    expect { postgres_timeline.backups }.to raise_error(RuntimeError)
  end

  it "returns list of backups" do
    expect(postgres_timeline).to receive(:blob_storage).and_return(instance_double(MinioCluster, url: "https://blob-endpoint", root_certs: "certs")).at_least(:once)

    minio_client = Minio::Client.new(endpoint: "https://blob-endpoint", access_key: "access_key", secret_key: "secret_key", ssl_ca_data: "data")
    expect(minio_client).to receive(:list_objects).with(postgres_timeline.ubid, "basebackups_005/", delimiter: "/").and_return([instance_double(Minio::Client::Blob, key: "backup_stop_sentinel.json"), instance_double(Minio::Client::Blob, key: "unrelated_file.txt")])
    expect(Minio::Client).to receive(:new).and_return(minio_client)

    expect(postgres_timeline.backups.map(&:key)).to eq(["backup_stop_sentinel.json"])
  end

  it "returns list of backups for AWS regions" do
    postgres_timeline.update(location_id: create_aws_location.id)

    s3_client = Aws::S3::Client.new(stub_responses: true)
    s3_client.stub_responses(:list_objects_v2, {contents: [{key: "backup_stop_sentinel.json"}, {key: "unrelated_file.txt"}], is_truncated: false})
    expect(s3_client).to receive(:list_objects_v2).with(bucket: postgres_timeline.ubid, prefix: "basebackups_005/", delimiter: "/").and_call_original
    expect(Aws::S3::Client).to receive(:new).and_return(s3_client)
    expect(postgres_timeline.backups.map(&:key)).to eq(["backup_stop_sentinel.json"])
  end

  it "returns list of backups with enumeration for AWS regions" do
    postgres_timeline.update(location_id: create_aws_location.id)

    s3_client = Aws::S3::Client.new(stub_responses: true)
    s3_client.stub_responses(:list_objects_v2, {contents: [{key: "backup_stop_sentinel.json"}, {key: "unrelated_file.txt"}], is_truncated: true, next_continuation_token: "token"}, {contents: [{key: "backup_stop_sentinel.json"}, {key: "unrelated_file.txt"}], is_truncated: false})
    expect(s3_client).to receive(:list_objects_v2).with(bucket: postgres_timeline.ubid, prefix: "basebackups_005/", delimiter: "/").and_call_original
    expect(s3_client).to receive(:list_objects_v2).with(bucket: postgres_timeline.ubid, prefix: "basebackups_005/", delimiter: "/", continuation_token: "token").and_call_original
    expect(Aws::S3::Client).to receive(:new).and_return(s3_client)
    expect(postgres_timeline.backups.map(&:key)).to eq(["backup_stop_sentinel.json", "backup_stop_sentinel.json"])
  end

  it "returns blob storage endpoint" do
    expect(MinioCluster).to receive(:first).and_return(instance_double(MinioCluster, url: "https://blob-endpoint"))
    expect(postgres_timeline.blob_storage_endpoint).to eq("https://blob-endpoint")
  end

  it "works correctly with MinioCluster in Minio project" do
    minio_project = Project.create(name: "mc-project")
    pg_project = Project.create(name: "mc-project")
    expect(Config).to receive(:minio_service_project_id).and_return(minio_project.id).at_least(:once)
    expect(Config).to receive(:postgres_service_project_id).and_return(pg_project.id)
    mc = Prog::Minio::MinioClusterNexus.assemble(minio_project.id, "minio", Location::HETZNER_FSN1_ID, "minio-admin", 100, 1, 1, 1, "standard-2").subject

    expect(postgres_timeline.blob_storage.id).to eq(mc.id)
  end

  it "returns blob storage client from cache" do
    expect(postgres_timeline).to receive(:blob_storage_endpoint).and_return("https://blob-endpoint")
    expect(postgres_timeline).to receive(:blob_storage).and_return(instance_double(MinioCluster, root_certs: "certs")).once
    expect(Minio::Client).to receive(:new).and_return("dummy-client").once
    expect(postgres_timeline.blob_storage_client).to eq("dummy-client")
    expect(postgres_timeline.blob_storage_client).to eq("dummy-client")
  end

  it "returns blob storage client for metal" do
    expect(postgres_timeline).to receive(:blob_storage_endpoint).and_return("https://blob-endpoint")
    expect(postgres_timeline).to receive(:blob_storage).and_return(instance_double(MinioCluster, root_certs: "certs")).once
    expect(Minio::Client).to receive(:new).and_return("dummy-client").once
    expect(postgres_timeline.blob_storage_client).to eq("dummy-client")
  end

  it "returns blob storage policy" do
    policy = {Version: "2012-10-17", Statement: [{Effect: "Allow", Action: ["s3:*"], Resource: ["arn:aws:s3:::dummy-ubid*"]}]}
    expect(postgres_timeline).to receive(:ubid).and_return("dummy-ubid")
    expect(postgres_timeline.blob_storage_policy).to eq(policy)
  end

  it "returns read-only download blob storage policy" do
    ubid = postgres_timeline.ubid
    policy = {Version: "2012-10-17", Statement: [
      {Effect: "Allow", Action: ["s3:ListBucket", "s3:GetBucketLocation"], Resource: ["arn:aws:s3:::#{ubid}"]},
      {Effect: "Allow", Action: ["s3:GetObject", "s3:GetObjectVersion"], Resource: ["arn:aws:s3:::#{ubid}/basebackups_005/*", "arn:aws:s3:::#{ubid}/wal_005/*"]},
    ]}
    expect(postgres_timeline.download_blob_storage_policy).to eq(policy)
  end

  it "returns earliest restore time" do
    expect(postgres_timeline).to receive(:backups).and_return([instance_double(Minio::Client::Blob, last_modified: Time.now - 60 * 60 * 24 * 5)])
    expect(postgres_timeline.earliest_restore_time.to_i).to be_within(5 * 60).of(Time.now.to_i - 60 * 60 * 24 * 5 + 5 * 60)
  end

  it "keeps objects for the retention window plus one backup period" do
    expect(postgres_timeline.backup_bucket_expiration_days).to eq(PostgresTimeline::BACKUP_BUCKET_EXPIRATION_DAYS)
    postgres_timeline.update(backup_period_hours: 12)
    expect(postgres_timeline.backup_bucket_expiration_days).to eq(8)
    postgres_timeline.update(backup_period_hours: 48)
    expect(postgres_timeline.backup_bucket_expiration_days).to eq(9)
    postgres_timeline.update(backup_period_hours: 168, backup_retention_days: 35)
    expect(postgres_timeline.backup_bucket_expiration_days).to eq(42)
  end

  it "ignores backups older than the bucket expiration days for earliest restore time" do
    postgres_timeline.update(backup_retention_days: 5)
    create_minio_cluster
    sentinel = ->(name, age) { instance_double(Minio::Client::Blob, key: "basebackups_005/#{name}_backup_stop_sentinel.json", last_modified: Time.now - age) }
    minio_client = instance_double(Minio::Client)
    expect(minio_client).to receive(:list_objects).and_return([sentinel.call("0001", 60 * 60 * 24 * 6 + 60), sentinel.call("0002", 60 * 60 * 24 * 5)])
    expect(Minio::Client).to receive(:new).and_return(minio_client)
    expect(postgres_timeline.earliest_restore_time.to_i).to be_within(5 * 60).of(Time.now.to_i - 60 * 60 * 24 * 5 + 5 * 60)
  end

  describe "aws" do
    let(:s3_client) { Aws::S3::Client.new(stub_responses: true) }

    before do
      expect(postgres_timeline).to receive(:provider_dispatcher_group_name).and_return("aws").at_least(:once)
      expect(Aws::S3::Client).to receive(:new).and_return(s3_client).at_least(:once)
    end

    describe "#create_bucket" do
      let(:bucket_policy) {
        {Version: "2012-10-17", Statement: [{
          Sid: "DenyInsecureTransport",
          Effect: "Deny",
          Principal: "*",
          Action: "s3:*",
          Resource: ["arn:aws:s3:::#{postgres_timeline.ubid}", "arn:aws:s3:::#{postgres_timeline.ubid}/*"],
          Condition: {Bool: {"aws:SecureTransport": "false"}},
        }]}.to_json
      }

      before do
        postgres_timeline.update(location_id: create_aws_location(name: "us-east-2").id)
      end

      it "creates bucket and denies insecure requests" do
        expect(s3_client).to receive(:create_bucket).with({bucket: postgres_timeline.ubid, create_bucket_configuration: {tags: Util.aws_tags(postgres_timeline.ubid), location_constraint: "us-east-2"}}).ordered
        expect(s3_client).to receive(:put_bucket_policy).with(bucket: postgres_timeline.ubid, policy: bucket_policy).ordered
        expect(s3_client).not_to receive(:put_bucket_abac)

        postgres_timeline.create_bucket
      end

      it "enables ABAC on the bucket when configured" do
        expect(Config).to receive(:aws_postgres_blob_storage_abac).and_return(true)
        expect(s3_client).to receive(:create_bucket).with({bucket: postgres_timeline.ubid, create_bucket_configuration: {tags: Util.aws_tags(postgres_timeline.ubid), location_constraint: "us-east-2"}}).ordered
        expect(s3_client).to receive(:put_bucket_policy).with(bucket: postgres_timeline.ubid, policy: bucket_policy).ordered
        expect(s3_client).to receive(:put_bucket_abac).with(bucket: postgres_timeline.ubid, abac_status: {status: "Enabled"}).ordered.and_call_original

        postgres_timeline.create_bucket
      end

      it "creates bucket in us-east-1" do
        postgres_timeline.update(location_id: create_aws_location(name: "us-east-1").id)
        expect(s3_client).to receive(:create_bucket).with({bucket: postgres_timeline.ubid, create_bucket_configuration: {tags: Util.aws_tags(postgres_timeline.ubid)}}).ordered
        expect(s3_client).to receive(:put_bucket_policy).with(bucket: postgres_timeline.ubid, policy: bucket_policy).ordered

        postgres_timeline.create_bucket
      end

      it "retries policy installation after bucket creation succeeds" do
        s3_client.stub_responses(:create_bucket, [{}, "BucketAlreadyOwnedByYou"])
        s3_client.stub_responses(:put_bucket_policy, ["AccessDenied", {}])
        expect(s3_client).to receive(:create_bucket).twice.and_call_original
        expect(s3_client).to receive(:put_bucket_policy).with(bucket: postgres_timeline.ubid, policy: bucket_policy).twice.and_call_original

        expect { postgres_timeline.create_bucket }.to raise_error(Aws::S3::Errors::AccessDenied)
        expect { postgres_timeline.create_bucket }.not_to raise_error
      end

      it "propagates other bucket creation failures" do
        s3_client.stub_responses(:create_bucket, "BucketAlreadyExists")
        expect(s3_client).not_to receive(:put_bucket_policy)

        expect { postgres_timeline.create_bucket }.to raise_error(Aws::S3::Errors::BucketAlreadyExists)
      end
    end

    describe "wal-listener bucket access (override)" do
      let(:bucket) { "arn:aws:s3:::#{postgres_timeline.ubid}" }
      let(:principal) { "arn:aws:iam::794075227955:root" }
      let(:policies) { [] }

      before do
        location = create_aws_location(name: "us-east-2")
        PostgresWalListenerCluster.create(cluster_name: "cell-cluster") { it.id = location.id }
        PostgresWalListenerClusterAws.create(s3_principal_arn: principal) { it.id = location.id }
        postgres_timeline.update(location_id: location.id)
        allow(s3_client).to receive(:put_bucket_policy) { |args| policies << JSON.parse(args.fetch(:policy)) }
      end

      # upstream_policy is what upstream's aws_create_bucket puts. Comparing
      # against it, rather than a copy of its statement, fails here if upstream
      # changes the statement and put_aws_bucket_policy drifts from it.
      it "grants the wal-listener principal cross-account access to the bucket, keeping upstream's statements" do
        postgres_timeline.create_bucket

        expect(policies.size).to eq(2)
        upstream_policy, granted_policy = policies
        expect(upstream_policy["Statement"].map { it["Sid"] }).to eq(["DenyInsecureTransport"])
        expect(granted_policy["Statement"].first(upstream_policy["Statement"].size)).to eq(upstream_policy["Statement"])
        expect(granted_policy["Statement"].drop(upstream_policy["Statement"].size)).to eq(JSON.parse([
          {Sid: "WalListenerCreateArchiveSegments", Effect: "Allow", Principal: {AWS: principal}, Action: "s3:PutObject", Resource: "#{bucket}/wal_005/*", Condition: {Null: {"s3:if-none-match": "false"}}},
          {Sid: "WalListenerWriteDRTail", Effect: "Allow", Principal: {AWS: principal}, Action: "s3:PutObject", Resource: "#{bucket}/dr-tail/*"},
          {Sid: "WalListenerManageStamp", Effect: "Allow", Principal: {AWS: principal}, Action: ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"], Resource: "#{bucket}/listener-state.json"},
        ].to_json))
      end

      it "revokes the wal-listener principal, restoring upstream's policy" do
        expect(s3_client).not_to receive(:delete_bucket_policy)
        postgres_timeline.create_bucket
        postgres_timeline.revoke_listener_s3_bucket_access

        expect(policies.size).to eq(3)
        upstream_policy, _, revoked_policy = policies
        expect(revoked_policy).to eq(upstream_policy)
      end

      describe "cross-region replicas" do
        let(:project) { Project.create(name: "xregion") }
        let(:replica_location) { create_aws_location(name: "us-west-2") }
        let(:leader) { server_in(postgres_timeline.location, timeline_access: "push") }
        let(:replica) { server_in(replica_location) }
        let(:replica_role) { "arn:aws:iam::replica-account:role/#{replica.vm.name}" }

        def server_in(location, timeline_access: "fetch", iam_role: true, aws_instance: true)
          vm = create_vm(project_id: project.id, location_id: location.id, name: "vm#{SecureRandom.hex(4)}")
          AwsInstance.create_with_id(vm, iam_role: iam_role ? vm.name : nil) if aws_instance
          PostgresServer.create(timeline: postgres_timeline, resource: create_postgres_resource(project:, location_id: location.id), vm_id: vm.id,
            is_representative: timeline_access == "push", synchronization_status: "ready", timeline_access:, version: "16")
        end

        def sids = policies.last["Statement"].map { it["Sid"] }

        before do
          replica
          allow(Aws::STS::Client).to receive(:new).and_return(Aws::STS::Client.new(stub_responses: {get_caller_identity: {account: "replica-account"}}))
        end

        it "looks up each replica location's account once" do
          server_in(replica_location)
          expect(Aws::STS::Client).to receive(:new).once.and_return(Aws::STS::Client.new(stub_responses: {get_caller_identity: {account: "replica-account"}}))

          postgres_timeline.refresh_aws_bucket_policy

          expect(policies.last["Statement"].last["Condition"]["ArnEquals"]["aws:PrincipalArn"].size).to eq(2)
        end

        it "grants the replica's exact role read-only access, from its own account" do
          postgres_timeline.refresh_aws_bucket_policy

          read_statements = policies.last["Statement"].select { it["Sid"].start_with?("CrossRegionReplicaRead") }
          expect(read_statements).to eq(JSON.parse(postgres_timeline.download_blob_storage_policy[:Statement].map.with_index { |s, i|
            s.merge(Sid: "CrossRegionReplicaRead#{i}", Principal: {AWS: ["arn:aws:iam::replica-account:root"]}, Condition: {ArnEquals: {"aws:PrincipalArn": [replica_role]}})
          }.to_json))
        end

        it "leaves out the leaving server, same-region servers, and servers without a role" do
          leader
          server_in(replica_location, iam_role: false)
          server_in(replica_location, aws_instance: false)

          postgres_timeline.refresh_aws_bucket_policy(except: replica)

          expect(sids).to eq(["DenyInsecureTransport"])
        end

        it "keeps the replica grant when the listener is granted or revoked" do
          postgres_timeline.grant_listener_s3_bucket_access
          expect(sids).to include("WalListenerWriteDRTail", "CrossRegionReplicaRead0")

          postgres_timeline.revoke_listener_s3_bucket_access
          expect(sids).to eq(["DenyInsecureTransport", "CrossRegionReplicaRead0", "CrossRegionReplicaRead1"])
        end

        it "keeps the listener's statements while its listener is live, and drops them once it starts tearing down" do
          listener = PostgresWalListener.create(postgres_resource_id: leader.resource.id, name: "listener", connection_status: "connected")
          Strand.create_with_id(listener, prog: "Postgres::PostgresWalListenerNexus", label: "wait")

          postgres_timeline.refresh_aws_bucket_policy
          expect(sids).to include("WalListenerWriteDRTail")

          listener.strand.update(label: "wait_pod_deleted")
          postgres_timeline.reload.refresh_aws_bucket_policy
          expect(sids).not_to include("WalListenerWriteDRTail")

          listener.strand.update(label: "wait")
          listener.incr_destroy
          postgres_timeline.reload.refresh_aws_bucket_policy
          expect(sids).not_to include("WalListenerWriteDRTail")
        end

        it "does nothing once the bucket is gone" do
          allow(s3_client).to receive(:put_bucket_policy).and_raise(Aws::S3::Errors::NoSuchBucket.new(nil, "gone"))
          expect(postgres_timeline.refresh_aws_bucket_policy).to be_nil
        end
      end
    end

    describe "#set_lifecycle_policy" do
      def expected_lifecycle_config(days)
        {bucket: postgres_timeline.ubid, lifecycle_configuration: {rules: [{id: "DeleteOldBackups", status: "Enabled", expiration: {days:}, filter: {}}]}}
      end

      before do
        expect(postgres_timeline).to receive(:location).and_return(instance_double(Location, aws?: true, provider_dispatcher_group_name: "aws", name: "us-west-2", location_credential_aws: instance_double(LocationCredentialAws, credentials: nil))).at_least(:once)
        s3_client.stub_responses(:put_bucket_lifecycle_configuration)
      end

      it "defaults to backup_bucket_expiration_days" do
        postgres_timeline.update(backup_retention_days: 14)
        expect(s3_client).to receive(:put_bucket_lifecycle_configuration).with(expected_lifecycle_config(15)).and_return(true)
        expect(postgres_timeline.set_lifecycle_policy).to be(true)
      end

      it "honors expiration_days: override" do
        expect(s3_client).to receive(:put_bucket_lifecycle_configuration).with(expected_lifecycle_config(30)).and_return(true)
        expect(postgres_timeline.set_lifecycle_policy(expiration_days: 30)).to be(true)
      end
    end

    describe "#destroy_blob_storage" do
      let(:iam_client) { Aws::IAM::Client.new(stub_responses: true) }
      let(:policy_arn) { "arn:aws:iam::123456789012:policy/#{postgres_timeline.ubid}" }

      before do
        postgres_timeline.update(location_id: create_aws_location.id)
        allow(Aws::IAM::Client).to receive(:new).and_return(iam_client)
        sts_client = Aws::STS::Client.new(stub_responses: true)
        sts_client.stub_responses(:get_caller_identity, account: "123456789012")
        allow(Aws::STS::Client).to receive(:new).and_return(sts_client)
        # A clean bucket and an unattached policy unless a test overrides them,
        # so each test states only the partial state it is about.
        s3_client.stub_responses(:list_objects_v2, {contents: []})
        s3_client.stub_responses(:delete_bucket)
        iam_client.stub_responses(:list_access_keys, access_key_metadata: [])
        iam_client.stub_responses(:list_attached_user_policies, attached_policies: [])
        iam_client.stub_responses(:list_entities_for_policy, policy_users: [], policy_roles: [], policy_groups: [])
      end

      it "empties the bucket, then tears down the user and its policy" do
        s3_client.stub_responses(:list_objects_v2, {contents: [{key: "basebackups_005/backup"}]}, {contents: []})
        iam_client.stub_responses(:list_access_keys, access_key_metadata: [{access_key_id: "AKIA"}])
        iam_client.stub_responses(:list_attached_user_policies, attached_policies: [{policy_arn:}])

        expect(s3_client).to receive(:delete_objects).with(bucket: postgres_timeline.ubid, delete: {objects: [{key: "basebackups_005/backup"}]})
        expect(s3_client).to receive(:delete_bucket).with(bucket: postgres_timeline.ubid)
        expect(iam_client).to receive(:delete_access_key).with(user_name: postgres_timeline.ubid, access_key_id: "AKIA")
        expect(iam_client).to receive(:detach_user_policy).with(user_name: postgres_timeline.ubid, policy_arn:)
        expect(iam_client).to receive(:delete_user).with(user_name: postgres_timeline.ubid)
        expect(iam_client).to receive(:delete_policy).with(policy_arn:)

        postgres_timeline.destroy_blob_storage
      end

      it "detaches the policy from its server role and deletes it (iam-access mode)" do
        # iam-access mode creates no user, and attaches the policy to a server
        # role instead; the unconditional user teardown no-ops on the absent
        # user while the policy is detached and deleted.
        gone = Aws::IAM::Errors::NoSuchEntity.new(nil, "NoSuchEntity")
        expect(iam_client).to receive(:list_access_keys).and_raise(gone)
        expect(iam_client).to receive(:list_attached_user_policies).and_raise(gone)
        expect(iam_client).to receive(:delete_user).and_raise(gone)
        iam_client.stub_responses(:list_entities_for_policy, policy_users: [], policy_roles: [{role_name: "server-role"}], policy_groups: [])

        expect(iam_client).to receive(:detach_role_policy).with(role_name: "server-role", policy_arn:)
        expect(iam_client).to receive(:delete_policy).with(policy_arn:)

        postgres_timeline.destroy_blob_storage
      end

      it "detaches every remaining user, role and group before deleting the policy" do
        iam_client.stub_responses(:list_entities_for_policy, policy_users: [{user_name: "u"}], policy_roles: [{role_name: "r"}], policy_groups: [{group_name: "g"}])

        expect(iam_client).to receive(:detach_user_policy).with(user_name: "u", policy_arn:)
        expect(iam_client).to receive(:detach_role_policy).with(role_name: "r", policy_arn:)
        expect(iam_client).to receive(:detach_group_policy).with(group_name: "g", policy_arn:)
        expect(iam_client).to receive(:delete_policy).with(policy_arn:)

        postgres_timeline.destroy_blob_storage
      end

      it "completes the policy teardown when the user is already gone" do
        gone = Aws::IAM::Errors::NoSuchEntity.new(nil, "NoSuchEntity")
        expect(iam_client).to receive(:list_access_keys).and_raise(gone)
        expect(iam_client).to receive(:list_attached_user_policies).and_raise(gone)
        expect(iam_client).to receive(:delete_user).and_raise(gone)

        expect(iam_client).to receive(:delete_policy).with(policy_arn:)

        postgres_timeline.destroy_blob_storage
      end

      it "tolerates a policy that is already gone" do
        gone = Aws::IAM::Errors::NoSuchEntity.new(nil, "NoSuchEntity")
        expect(iam_client).to receive(:list_entities_for_policy).and_raise(gone)
        expect(iam_client).to receive(:delete_policy).and_raise(gone)

        postgres_timeline.destroy_blob_storage
      end

      it "clears the extra policy versions when the policy will not delete with them" do
        # Every policy-document refresh leaves a version behind, and delete_policy
        # refuses until only the default one is left.
        iam_client.stub_responses(:delete_policy, "DeleteConflict", {})
        iam_client.stub_responses(:list_policy_versions, versions: [
          {version_id: "v1", is_default_version: false},
          {version_id: "v2", is_default_version: false},
          {version_id: "v3", is_default_version: true},
        ])

        expect(iam_client).to receive(:delete_policy_version).with(policy_arn:, version_id: "v1")
        expect(iam_client).to receive(:delete_policy_version).with(policy_arn:, version_id: "v2")
        expect(iam_client).to receive(:delete_policy).twice.and_call_original

        postgres_timeline.destroy_blob_storage
      end

      it "leaves the policy versions alone when the policy deletes on the first try" do
        expect(iam_client).not_to receive(:list_policy_versions)
        expect(iam_client).to receive(:delete_policy).with(policy_arn:)

        postgres_timeline.destroy_blob_storage
      end

      it "tolerates a policy that goes away between the conflict and the version listing" do
        gone = Aws::IAM::Errors::NoSuchEntity.new(nil, "NoSuchEntity")
        iam_client.stub_responses(:delete_policy, "DeleteConflict", gone)
        expect(iam_client).to receive(:list_policy_versions).and_raise(gone)

        expect(iam_client).to receive(:delete_policy).twice.and_call_original

        postgres_timeline.destroy_blob_storage
      end

      it "gives up when the policy still will not delete without its extra versions" do
        # An attachment the sweep could not clear blocks the delete as well, so the
        # retry is bounded rather than a loop over version listings.
        iam_client.stub_responses(:delete_policy, "DeleteConflict")
        iam_client.stub_responses(:list_policy_versions, versions: [{version_id: "v1", is_default_version: false}, {version_id: "v2", is_default_version: true}])
        allow(iam_client).to receive(:delete_policy_version)

        expect(iam_client).to receive(:list_policy_versions).once.and_call_original
        expect(iam_client).to receive(:delete_policy).twice.and_call_original

        expect { postgres_timeline.destroy_blob_storage }.to raise_error(Aws::IAM::Errors::DeleteConflict)
      end

      it "treats a missing bucket as already deleted" do
        s3_client.stub_responses(:list_objects_v2, "NoSuchBucket")

        expect(iam_client).to receive(:delete_policy).with(policy_arn:)

        postgres_timeline.destroy_blob_storage
      end

      it "re-empties and retries a bucket that briefly reports BucketNotEmpty" do
        s3_client.stub_responses(:delete_bucket, "BucketNotEmpty", {})

        expect(s3_client).to receive(:delete_bucket).twice.and_call_original
        expect(iam_client).to receive(:delete_policy).with(policy_arn:)

        postgres_timeline.destroy_blob_storage
      end

      it "gives up on a bucket that never empties, after a bounded number of tries" do
        s3_client.stub_responses(:delete_bucket, "BucketNotEmpty")

        expect(s3_client).to receive(:delete_bucket).exactly(PostgresTimeline::Aws::AWS_BUCKET_DELETE_ATTEMPTS).times.and_call_original

        expect { postgres_timeline.destroy_blob_storage }.to raise_error(Aws::S3::Errors::BucketNotEmpty)
      end

      it "deletes only the bucket and the policy when the IAM sweep is disabled" do
        # A deployment that has only ever run in iam-access mode has no user,
        # no access key and no surviving role attachment, so it can drop the
        # IAM permissions the sweep needs.
        expect(Config).to receive(:aws_postgres_blob_storage_iam_sweep).and_return(false)

        expect(s3_client).to receive(:delete_bucket).with(bucket: postgres_timeline.ubid)
        expect(iam_client).not_to receive(:list_access_keys)
        expect(iam_client).not_to receive(:list_attached_user_policies)
        expect(iam_client).not_to receive(:delete_user)
        expect(iam_client).not_to receive(:list_entities_for_policy)
        expect(iam_client).to receive(:delete_policy).with(policy_arn:)

        postgres_timeline.destroy_blob_storage
      end
    end
  end

  describe "minio" do
    let(:minio_client) { instance_double(Minio::Client) }

    before do
      expect(postgres_timeline).to receive(:provider_dispatcher_group_name).and_return("metal").at_least(:once)
      expect(postgres_timeline).to receive(:blob_storage).and_return(instance_double(MinioCluster, url: "https://blob-endpoint", root_certs: "certs")).at_least(:once)
      expect(Minio::Client).to receive(:new).and_return(minio_client).at_least(:once)
    end

    it "creates bucket" do
      expect(minio_client).to receive(:create_bucket).with(postgres_timeline.ubid).and_return(true)
      expect(postgres_timeline.create_bucket).to be(true)
    end

    it "swallows BucketAlreadyOwnedByYou errors on bucket creation" do
      expect(minio_client).to receive(:create_bucket).with(postgres_timeline.ubid).and_raise(RuntimeError.new("Error: <Code>BucketAlreadyOwnedByYou</Code>"))
      expect { postgres_timeline.create_bucket }.not_to raise_error
    end

    it "re-raises other RuntimeErrors on bucket creation" do
      expect(minio_client).to receive(:create_bucket).with(postgres_timeline.ubid).and_raise(RuntimeError.new("Error: something else"))
      expect { postgres_timeline.create_bucket }.to raise_error(RuntimeError, /something else/)
    end

    describe "#set_lifecycle_policy" do
      it "defaults to backup_bucket_expiration_days" do
        postgres_timeline.update(backup_retention_days: 14)
        expect(minio_client).to receive(:set_lifecycle_policy).with(postgres_timeline.ubid, postgres_timeline.ubid, 15).and_return(true)
        expect(postgres_timeline.set_lifecycle_policy).to be(true)
      end

      it "honors expiration_days: override" do
        expect(minio_client).to receive(:set_lifecycle_policy).with(postgres_timeline.ubid, postgres_timeline.ubid, 30).and_return(true)
        expect(postgres_timeline.set_lifecycle_policy(expiration_days: 30)).to be(true)
      end
    end
  end

  describe "#create_download_credentials" do
    context "when aws" do
      before do
        postgres_timeline.update(location_id: create_aws_location(name: "us-east-2").id)
      end

      it "federates a session down from the timeline's own writer credential" do
        sts_client = Aws::STS::Client.new(stub_responses: true)
        expect(Aws::STS::Client).to receive(:new) do |region:, credentials:|
          expect(region).to eq("us-east-2")
          expect(credentials.access_key_id).to eq("dummy-access-key")
          expect(credentials.secret_access_key).to eq("dummy-secret-key")
          sts_client
        end
        expiration = Time.at((Time.now + 36 * 60 * 60).to_i)
        sts_client.stub_responses(:get_federation_token, credentials: {access_key_id: "AKID", secret_access_key: "SECRET", session_token: "TOKEN", expiration:})
        expect(sts_client).to receive(:get_federation_token).with(hash_including(name: postgres_timeline.ubid, duration_seconds: PostgresTimeline::DOWNLOAD_CREDENTIALS_DURATION_SECONDS)).and_call_original

        result = postgres_timeline.create_download_credentials
        expect(result).to eq({access_key_id: "AKID", secret_access_key: "SECRET", session_token: "TOKEN", expiration:})
      end

      it "raises when the timeline has no static writer credential to federate from" do
        postgres_timeline.update(access_key: nil, secret_key: nil)
        expect { postgres_timeline.create_download_credentials }.to raise_error(RuntimeError, "Backup download credentials require per-timeline blob storage credentials, which are not configured for this resource")
      end
    end

    context "when metal" do
      it "assumes role from its own bucket-scoped blob storage client" do
        create_minio_cluster
        expiration = Time.now + 36 * 60 * 60
        minio_client = instance_double(Minio::Client)
        expect(Minio::Client).to receive(:new).and_return(minio_client)
        expect(minio_client).to receive(:assume_role).with(policy: postgres_timeline.download_blob_storage_policy, duration_seconds: PostgresTimeline::DOWNLOAD_CREDENTIALS_DURATION_SECONDS)
          .and_return({access_key_id: "AKID", secret_access_key: "SECRET", session_token: "TOKEN", expiration:})

        result = postgres_timeline.create_download_credentials
        expect(result).to eq({access_key_id: "AKID", secret_access_key: "SECRET", session_token: "TOKEN", expiration:})
      end
    end

    context "when gcp" do
      it "raises, since backup downloads are not supported for gcp" do
        postgres_timeline.update(location_id: create_gcp_location.id)
        expect { postgres_timeline.create_download_credentials }.to raise_error(RuntimeError, "Backup download credentials are not supported for GCP-hosted PostgreSQL resources")
      end
    end
  end

  describe "#refresh_blob_storage_policy" do
    context "when aws" do
      let(:iam_client) { Aws::IAM::Client.new(stub_responses: true) }

      before do
        postgres_timeline.update(location_id: create_aws_location(name: "us-east-2").id)
        credential = postgres_timeline.location.location_credential_aws
        allow(credential).to receive_messages(iam_client:, aws_iam_account_id: "123456789012")
      end

      it "sets a new default policy version from the current policy document" do
        iam_client.stub_responses(:list_policy_versions, versions: [{version_id: "v1", is_default_version: true}])
        expect(iam_client).not_to receive(:delete_policy_version)
        expect(iam_client).to receive(:create_policy_version) do |args|
          expect(args[:policy_arn]).to eq(postgres_timeline.aws_s3_policy_arn)
          expect(args[:set_as_default]).to be(true)
          actions = JSON.parse(args[:policy_document])["Statement"].map { it["Action"] }
          expect(actions).to include(["sts:GetFederationToken"])
        end

        postgres_timeline.refresh_blob_storage_policy
      end

      it "drops the oldest non-default version when the 5-version limit is reached" do
        now = Time.now
        iam_client.stub_responses(:list_policy_versions, versions: [
          {version_id: "v1", is_default_version: false, create_date: now - 500},
          {version_id: "v2", is_default_version: false, create_date: now - 400},
          {version_id: "v3", is_default_version: false, create_date: now - 300},
          {version_id: "v4", is_default_version: false, create_date: now - 200},
          {version_id: "v5", is_default_version: true, create_date: now - 100},
        ])
        expect(iam_client).to receive(:delete_policy_version).with(policy_arn: postgres_timeline.aws_s3_policy_arn, version_id: "v1")
        expect(iam_client).to receive(:create_policy_version).with(hash_including(set_as_default: true))

        postgres_timeline.refresh_blob_storage_policy
      end

      it "prunes against a fresh listing and retries once when a stale count lets the create hit the limit" do
        now = Time.now
        five = [
          {version_id: "v1", is_default_version: false, create_date: now - 500},
          {version_id: "v2", is_default_version: false, create_date: now - 400},
          {version_id: "v3", is_default_version: false, create_date: now - 300},
          {version_id: "v4", is_default_version: false, create_date: now - 200},
          {version_id: "v5", is_default_version: true, create_date: now - 100},
        ]
        # First listing undercounts (skips the prune), so the create trips the cap; the
        # re-read then shows all five and the retry prunes before succeeding.
        iam_client.stub_responses(:list_policy_versions, {versions: [{version_id: "v5", is_default_version: true}]}, {versions: five})
        iam_client.stub_responses(:create_policy_version, "LimitExceeded", {})

        expect(iam_client).to receive(:delete_policy_version).with(policy_arn: postgres_timeline.aws_s3_policy_arn, version_id: "v1")
        expect(iam_client).to receive(:create_policy_version).twice.and_call_original

        postgres_timeline.refresh_blob_storage_policy
      end

      it "gives up after one retry when the limit is exceeded persistently" do
        now = Time.now
        five = [
          {version_id: "v1", is_default_version: false, create_date: now - 500},
          {version_id: "v2", is_default_version: false, create_date: now - 400},
          {version_id: "v3", is_default_version: false, create_date: now - 300},
          {version_id: "v4", is_default_version: false, create_date: now - 200},
          {version_id: "v5", is_default_version: true, create_date: now - 100},
        ]
        iam_client.stub_responses(:list_policy_versions, {versions: five}, {versions: five})
        iam_client.stub_responses(:create_policy_version, "LimitExceeded")
        allow(iam_client).to receive(:delete_policy_version)

        expect(iam_client).to receive(:create_policy_version).twice.and_call_original
        expect { postgres_timeline.refresh_blob_storage_policy }.to raise_error(Aws::IAM::Errors::LimitExceeded)
      end
    end

    it "does nothing for aws timelines using instance-profile credentials" do
      postgres_timeline.update(location_id: create_aws_location(name: "us-east-2").id)
      expect(Config).to receive(:aws_postgres_iam_access).and_return(true)
      expect(Aws::IAM::Client).not_to receive(:new)

      expect(postgres_timeline.refresh_blob_storage_policy).to be_nil
    end

    it "is a no-op for gcp timelines" do
      postgres_timeline.update(location_id: create_gcp_location.id)
      expect(postgres_timeline.refresh_blob_storage_policy).to be_nil
    end

    it "is a no-op for metal timelines" do
      expect(postgres_timeline.refresh_blob_storage_policy).to be_nil
    end
  end

  # GCS bindings helpers for the listener grant and revoke specs below.
  def objects
    "projects/_/buckets/#{postgres_timeline.ubid}/objects"
  end

  def archive_condition
    {title: "wal-listener-archive", expression: %(resource.name.startsWith("#{objects}/wal_005/"))}
  end

  def tail_and_stamp_condition
    {title: "wal-listener-tail-and-stamp", expression: %(resource.name.startsWith("#{objects}/dr-tail/") || resource.name == "#{objects}/listener-state.json")}
  end

  def members_of(role, condition = nil)
    bindings.find { it.role == role && it.condition&.expression == condition&.dig(:expression) }&.members
  end

  # Binding keeps the members array it is given, so each gets its own copy.
  def bind_scoped(*members)
    bindings.insert(role: "roles/storage.objectCreator", members: members.dup, condition: archive_condition)
    bindings.insert(role: "roles/storage.objectUser", members: members.dup, condition: tail_and_stamp_condition)
  end

  def expect_scoped(members)
    expect(members_of("roles/storage.objectCreator", archive_condition)).to match_array(members)
    expect(members_of("roles/storage.objectUser", tail_and_stamp_condition)).to match_array(members)
  end

  # Checked as the policy is written: GCS rejects conditions below version 3.
  def expect_policy_write
    expect(bucket).to receive(:policy=).with(policy) { expect(it.version).to eq(3) }
  end

  describe "#grant_listener_s3_bucket_access (override)" do
    # postgres_timeline.location_id is nullable, unlike postgres_resource's, so a
    # timeline can outlive its location. There is no cluster to look a principal
    # up on then, and the grant must return rather than raise on nil.
    it "is a no-op when the timeline has no location" do
      postgres_timeline.update(location_id: nil)
      expect(postgres_timeline).not_to receive(:blob_storage_client)

      expect(postgres_timeline.grant_listener_s3_bucket_access).to be_nil
    end

    context "when gcp" do
      let(:location) {
        loc = create_gcp_location
        LocationCredentialGcp.create_with_id(loc, project_id: "cell-project", service_account_email: "cell@cell-project.iam.gserviceaccount.com", credentials_json: "{}")
        loc
      }
      let(:member) { "serviceAccount:wal-listener@cell-project.iam.gserviceaccount.com" }
      let(:storage_client) { instance_double(Google::Cloud::Storage::Project) }
      let(:bucket) { instance_double(Google::Cloud::Storage::Bucket) }
      let(:policy) { Google::Cloud::Storage::PolicyV3.new("etag", 1, []) }
      let(:bindings) { policy.bindings }

      def listener_cluster(gcs_principal:)
        PostgresWalListenerCluster.create(cluster_name: "dev-us-central1-cell0-datagres") { it.id = location.id }
        PostgresWalListenerClusterGcp.create(gcs_principal:) { it.id = location.id }
      end

      before do
        postgres_timeline.update(location_id: location.id)
        allow(Google::Auth::ServiceAccountCredentials).to receive(:make_creds).and_return(instance_double(Google::Auth::ServiceAccountCredentials))
        allow(Google::Cloud::Storage).to receive(:new).and_return(storage_client)
        allow(bucket).to receive(:policy).with(requested_policy_version: 3).and_return(policy)
      end

      it "is a no-op when the location has no wal-listener GCS principal" do
        expect(Google::Cloud::Storage).not_to receive(:new)
        expect(postgres_timeline.grant_listener_s3_bucket_access).to be_nil

        listener_cluster(gcs_principal: nil)
        expect(postgres_timeline.reload.grant_listener_s3_bucket_access).to be_nil
      end

      it "defers to bucket creation when the bucket does not exist yet" do
        listener_cluster(gcs_principal: member)
        expect(storage_client).to receive(:bucket).with(postgres_timeline.ubid).and_return(nil)

        expect(postgres_timeline.grant_listener_s3_bucket_access).to be_nil
      end

      it "adds the scoped bindings at policy version 3, leaving other conditional bindings alone" do
        listener_cluster(gcs_principal: member)
        bindings.insert(role: "roles/storage.objectUser", members: ["serviceAccount:scoped@x.iam.gserviceaccount.com"], condition: {title: "dr", expression: "true"})
        expect(storage_client).to receive(:bucket).with(postgres_timeline.ubid).and_return(bucket)
        expect_policy_write

        postgres_timeline.grant_listener_s3_bucket_access

        expect_scoped([member])
        expect(members_of("roles/storage.objectUser")).to be_nil
        expect(bindings.count).to eq(3)
      end

      it "appends to existing scoped bindings" do
        listener_cluster(gcs_principal: member)
        other = "serviceAccount:other@cell-project.iam.gserviceaccount.com"
        bind_scoped(other)
        expect(storage_client).to receive(:bucket).with(postgres_timeline.ubid).and_return(bucket)
        expect_policy_write

        postgres_timeline.grant_listener_s3_bucket_access

        expect_scoped([other, member])
        expect(bindings.count).to eq(2)
      end

      it "moves the member off the whole-bucket objectUser binding, keeping its other members" do
        listener_cluster(gcs_principal: member)
        other = "serviceAccount:other@cell-project.iam.gserviceaccount.com"
        bindings.insert(role: "roles/storage.objectUser", members: [other, member])
        expect(storage_client).to receive(:bucket).with(postgres_timeline.ubid).and_return(bucket)
        expect_policy_write

        postgres_timeline.grant_listener_s3_bucket_access

        expect_scoped([member])
        expect(members_of("roles/storage.objectUser")).to eq([other])
      end

      it "drops the whole-bucket objectUser binding when the member was its last one, even if already scoped" do
        listener_cluster(gcs_principal: member)
        bind_scoped(member)
        bindings.insert(role: "roles/storage.objectUser", members: [member])
        expect(storage_client).to receive(:bucket).with(postgres_timeline.ubid).and_return(bucket)
        expect_policy_write

        postgres_timeline.grant_listener_s3_bucket_access

        expect_scoped([member])
        expect(members_of("roles/storage.objectUser")).to be_nil
      end

      it "binds beside the VM's objectAdmin binding instead of joining it" do
        listener_cluster(gcs_principal: member)
        vm = "serviceAccount:vm@cell-project.iam.gserviceaccount.com"
        bindings.insert(role: "roles/storage.objectAdmin", members: [vm])
        expect(storage_client).to receive(:bucket).with(postgres_timeline.ubid).and_return(bucket)
        expect_policy_write

        postgres_timeline.grant_listener_s3_bucket_access

        expect_scoped([member])
        expect(members_of("roles/storage.objectAdmin")).to eq([vm])
      end

      it "leaves the policy untouched when the member is already scoped" do
        listener_cluster(gcs_principal: member)
        bind_scoped(member)
        expect(storage_client).to receive(:bucket).with(postgres_timeline.ubid).and_return(bucket)
        expect(bucket).not_to receive(:policy=)

        expect(postgres_timeline.grant_listener_s3_bucket_access).to be_nil
      end

      it "grants right after creating the bucket" do
        listener_cluster(gcs_principal: member)
        expect(storage_client).to receive(:create_bucket).with(postgres_timeline.ubid, location: "us-central1").ordered
        expect(storage_client).to receive(:bucket).with(postgres_timeline.ubid).and_return(bucket).ordered
        expect_policy_write.ordered

        postgres_timeline.create_bucket

        expect_scoped([member])
      end
    end
  end

  describe "#refresh_aws_bucket_policy (override)" do
    it "is a no-op when the timeline has no location" do
      postgres_timeline.update(location_id: nil)
      expect(postgres_timeline).not_to receive(:blob_storage_client)

      expect(postgres_timeline.refresh_aws_bucket_policy).to be_nil
    end
  end

  describe "#revoke_listener_s3_bucket_access (override)" do
    it "is a no-op when the timeline has no location" do
      postgres_timeline.update(location_id: nil)
      expect(postgres_timeline).not_to receive(:blob_storage_client)

      expect(postgres_timeline.revoke_listener_s3_bucket_access).to be_nil
    end

    it "is a no-op on aws when no wal-listener principal is configured" do
      allow(postgres_timeline).to receive(:location).and_return(instance_double(Location, provider_dispatcher_group_name: "aws", wal_listener_cluster: nil))
      expect(postgres_timeline).not_to receive(:blob_storage_client)

      expect(postgres_timeline.revoke_listener_s3_bucket_access).to be_nil
    end

    it "is a no-op on metal" do
      allow(postgres_timeline).to receive(:location).and_return(instance_double(Location, provider_dispatcher_group_name: "metal"))
      expect(postgres_timeline).not_to receive(:blob_storage_client)

      expect(postgres_timeline.revoke_listener_s3_bucket_access).to be_nil
    end

    context "when gcp" do
      let(:location) {
        loc = create_gcp_location
        LocationCredentialGcp.create_with_id(loc, project_id: "cell-project", service_account_email: "cell@cell-project.iam.gserviceaccount.com", credentials_json: "{}")
        loc
      }
      let(:member) { "serviceAccount:wal-listener@cell-project.iam.gserviceaccount.com" }
      let(:other) { "serviceAccount:other@cell-project.iam.gserviceaccount.com" }
      let(:storage_client) { instance_double(Google::Cloud::Storage::Project) }
      let(:bucket) { instance_double(Google::Cloud::Storage::Bucket) }
      let(:policy) { Google::Cloud::Storage::PolicyV3.new("etag", 1, []) }
      let(:bindings) { policy.bindings }

      def listener_cluster(gcs_principal:)
        PostgresWalListenerCluster.create(cluster_name: "dev-us-central1-cell0-datagres") { it.id = location.id }
        PostgresWalListenerClusterGcp.create(gcs_principal:) { it.id = location.id }
      end

      before do
        postgres_timeline.update(location_id: location.id)
        allow(Google::Auth::ServiceAccountCredentials).to receive(:make_creds).and_return(instance_double(Google::Auth::ServiceAccountCredentials))
        allow(Google::Cloud::Storage).to receive(:new).and_return(storage_client)
        allow(bucket).to receive(:policy).with(requested_policy_version: 3).and_return(policy)
      end

      it "is a no-op when the location has no wal-listener GCS principal" do
        expect(Google::Cloud::Storage).not_to receive(:new)
        expect(postgres_timeline.revoke_listener_s3_bucket_access).to be_nil

        listener_cluster(gcs_principal: nil)
        expect(postgres_timeline.reload.revoke_listener_s3_bucket_access).to be_nil
      end

      it "is a no-op when the bucket is gone" do
        listener_cluster(gcs_principal: member)
        expect(storage_client).to receive(:bucket).with(postgres_timeline.ubid).and_return(nil)

        expect(postgres_timeline.revoke_listener_s3_bucket_access).to be_nil
      end

      it "removes the member from the scoped bindings, keeping other members" do
        listener_cluster(gcs_principal: member)
        bind_scoped(other, member)
        expect(storage_client).to receive(:bucket).with(postgres_timeline.ubid).and_return(bucket)
        expect_policy_write

        postgres_timeline.revoke_listener_s3_bucket_access

        expect_scoped([other])
      end

      it "drops the scoped bindings when the member was their last one, leaving others alone" do
        listener_cluster(gcs_principal: member)
        vm = "serviceAccount:vm@cell-project.iam.gserviceaccount.com"
        bindings.insert(role: "roles/storage.objectAdmin", members: [vm])
        bind_scoped(member)
        expect(storage_client).to receive(:bucket).with(postgres_timeline.ubid).and_return(bucket)
        expect_policy_write

        postgres_timeline.revoke_listener_s3_bucket_access

        expect(bindings.map(&:role)).to eq(["roles/storage.objectAdmin"])
        expect(members_of("roles/storage.objectAdmin")).to eq([vm])
      end

      it "removes the member from a bucket still on the whole-bucket objectUser binding" do
        listener_cluster(gcs_principal: member)
        bindings.insert(role: "roles/storage.objectUser", members: [other, member])
        expect(storage_client).to receive(:bucket).with(postgres_timeline.ubid).and_return(bucket)
        expect_policy_write

        postgres_timeline.revoke_listener_s3_bucket_access

        expect(members_of("roles/storage.objectUser")).to eq([other])
        expect(bindings.count).to eq(1)
      end

      it "leaves the policy untouched when the member is not bound" do
        listener_cluster(gcs_principal: member)
        bind_scoped(other)
        bindings.insert(role: "roles/storage.objectUser", members: [other])
        expect(storage_client).to receive(:bucket).with(postgres_timeline.ubid).and_return(bucket)
        expect(bucket).not_to receive(:policy=)

        expect(postgres_timeline.revoke_listener_s3_bucket_access).to be_nil
        expect_scoped([other])
        expect(members_of("roles/storage.objectUser")).to eq([other])
      end

      it "leaves the policy untouched when there are no listener bindings" do
        listener_cluster(gcs_principal: member)
        expect(storage_client).to receive(:bucket).with(postgres_timeline.ubid).and_return(bucket)
        expect(bucket).not_to receive(:policy=)

        expect(postgres_timeline.revoke_listener_s3_bucket_access).to be_nil
      end
    end
  end

  describe "#latest_completed_backup_lsn" do
    def sentinel(name, age, size: 392) = instance_double(Minio::Client::Blob, key: "basebackups_005/#{name}_backup_stop_sentinel.json", last_modified: Time.now - age, size:)

    def mock_store(objects, body = :none)
      create_minio_cluster
      client = instance_double(Minio::Client)
      expect(client).to receive(:list_objects).with(postgres_timeline.ubid, "basebackups_005/", delimiter: "/").and_return(objects)
      expect(client).to receive(:get_object).and_return(body) unless body == :none
      expect(Minio::Client).to receive(:new).and_return(client)
    end

    it "reads the start LSN from the newest sentinel" do
      older = sentinel("base_00000003000000BD00000024", 100)
      newest = sentinel("base_00000004000000C2000000C6", 0)
      mock_store([newest, older], '{"LSN":836545544232,"FinishLSN":836545544480,"PgVersion":170000}')

      expect(postgres_timeline.latest_completed_backup_lsn).to eq("C2/C6000028")
    end

    it "re-lists the bucket rather than reusing a memoized listing" do
      newest = sentinel("base_00000004000000C2000000C6", 0)
      create_minio_cluster
      client = instance_double(Minio::Client)
      expect(client).to receive(:list_objects).with(postgres_timeline.ubid, "basebackups_005/", delimiter: "/").and_return([], [newest])
      expect(client).to receive(:get_object).and_return('{"LSN":836545544232}')
      expect(Minio::Client).to receive(:new).and_return(client)

      expect(postgres_timeline.backups).to eq([])

      expect(postgres_timeline.latest_completed_backup_lsn).to eq("C2/C6000028")
    end

    it "returns nil when the store holds no backups" do
      mock_store([])

      expect(postgres_timeline.latest_completed_backup_lsn).to be_nil
    end

    it "skips a sentinel too large to be one" do
      mock_store([sentinel("base_00000004000000C2000000C6", 0, size: 64 * 1024 + 1)])

      expect(postgres_timeline.latest_completed_backup_lsn).to be_nil
    end

    it "skips a listing entry with no size" do
      mock_store([sentinel("base_00000004000000C2000000C6", 0, size: nil)])

      expect(postgres_timeline.latest_completed_backup_lsn).to be_nil
    end

    it "returns nil when the object is gone by the time it is read" do
      mock_store([sentinel("base_00000004000000C2000000C6", 0)], nil)

      expect(postgres_timeline.latest_completed_backup_lsn).to be_nil
    end

    it "returns nil when the sentinel body is null" do
      mock_store([sentinel("base_00000004000000C2000000C6", 0)], "null")

      expect(postgres_timeline.latest_completed_backup_lsn).to be_nil
    end

    it "returns nil when the newest sentinel carries no start LSN" do
      mock_store([sentinel("base_00000004000000C2000000C6", 0)], '{"FinishLSN":836545544480}')

      expect(postgres_timeline.latest_completed_backup_lsn).to be_nil
    end

    it "returns nil when the start LSN is not an integer" do
      mock_store([sentinel("base_00000004000000C2000000C6", 0)], '{"LSN":"x"}')

      expect(postgres_timeline.latest_completed_backup_lsn).to be_nil
    end

    it "returns nil when the start LSN is negative" do
      mock_store([sentinel("base_00000004000000C2000000C6", 0)], '{"LSN":-1}')

      expect(postgres_timeline.latest_completed_backup_lsn).to be_nil
    end

    it "returns nil when the start LSN is past the largest pg_lsn" do
      mock_store([sentinel("base_00000004000000C2000000C6", 0)], '{"LSN":18446744073709551616}')

      expect(postgres_timeline.latest_completed_backup_lsn).to be_nil
    end

    it "logs and returns nil when the read fails" do
      create_minio_cluster
      client = instance_double(Minio::Client)
      expect(client).to receive(:list_objects).and_return([sentinel("base_00000004000000C2000000C6", 0)])
      expect(client).to receive(:get_object).and_raise(RuntimeError.new("AccessDenied"))
      expect(Minio::Client).to receive(:new).and_return(client)
      expect(Clog).to receive(:emit).with("Could not read the wal-g backup sentinel", anything).and_call_original

      expect(postgres_timeline.latest_completed_backup_lsn).to be_nil
    end
  end

  it "reads an object body" do
    create_minio_cluster
    minio_client = instance_double(Minio::Client)
    expect(minio_client).to receive(:get_object).with(postgres_timeline.ubid, "basebackups_005/x_backup_stop_sentinel.json").and_return("{}")
    expect(Minio::Client).to receive(:new).and_return(minio_client)

    expect(postgres_timeline.get_object("basebackups_005/x_backup_stop_sentinel.json")).to eq("{}")
  end

  it "reads an object body with the timeline's own user for AWS regions" do
    postgres_timeline.update(location_id: create_aws_location.id)

    s3_client = Aws::S3::Client.new(stub_responses: true)
    s3_client.stub_responses(:get_object, {body: "{}"})
    expect(Aws::S3::Client).to receive(:new) { |args|
      expect(args[:credentials].access_key_id).to eq("dummy-access-key")
      s3_client
    }

    expect(postgres_timeline.get_object("basebackups_005/x_backup_stop_sentinel.json")).to eq("{}")
  end

  it "falls back to the location credential when the timeline has no user" do
    postgres_timeline.update(location_id: create_aws_location.id, access_key: nil, secret_key: nil)

    s3_client = Aws::S3::Client.new(stub_responses: true)
    s3_client.stub_responses(:get_object, {body: "{}"})
    expect(Aws::S3::Client).to receive(:new) { |args|
      expect(args[:credentials].access_key_id).to eq("aws-access-key")
      s3_client
    }

    expect(postgres_timeline.get_object("basebackups_005/x_backup_stop_sentinel.json")).to eq("{}")
  end
end
