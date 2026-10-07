# frozen_string_literal: true

require_relative "../../lib/postgres_setup"
require_relative "../../lib/override/postgres_setup"

RSpec.describe PostgresSetup do
  let(:pg_setup) { described_class.new("17") }

  describe "#wal_mounted?" do
    it "reports whether /wal is a mountpoint" do
      expect(File).to receive(:foreach).with("/proc/mounts").and_return(["/dev/nvme1n1p1 /wal ext4 rw 0 0\n"].each)
      expect(pg_setup.wal_mounted?).to be true
      expect(File).to receive(:foreach).with("/proc/mounts").and_return(["/dev/bcache0 /dat ext4 rw 0 0\n"].each)
      expect(pg_setup.wal_mounted?).to be false
    end

    it "reports false where /proc/mounts does not exist" do
      expect(File).to receive(:foreach).with("/proc/mounts").and_raise(Errno::ENOENT)
      expect(pg_setup.wal_mounted?).to be false
    end
  end

  describe "#setup_data_directory" do
    it "resets the WAL directory when /wal is mounted" do
      expect(pg_setup).to receive(:wal_mounted?).and_return(true)
      expect(pg_setup).to receive(:_run_command).with("chown postgres /dat")
      expect(pg_setup).to receive(:_run_command).with("rm", "-rf", "/dat/17")
      expect(pg_setup).to receive(:_run_command).with("rm", "-rf", "/etc/postgresql/17")
      expect(pg_setup).to receive(:_run_command).with("echo data_directory\\ \\=\\ \\'/dat/17/data\\' | sudo tee /etc/postgresql-common/createcluster.d/data-dir.conf")
      expect(pg_setup).to receive(:_run_command).with("install", "-m", "0755", File.expand_path("../../bin/disk-full-check", __dir__), "/usr/local/sbin/disk-full-check")
      expect(pg_setup).to receive(:_run_command).with("install", "-d", "-m", "0755", "/etc/postgresql-common/pg-logs-throttle")
      expect(pg_setup).to receive(:_run_command).with("install", "-m", "0644", File.expand_path("../../lib/pg-logs-throttle/991-pg-logs-throttle.conf", __dir__), "/etc/postgresql-common/pg-logs-throttle/991-pg-logs-throttle.conf")
      expect(pg_setup).to receive(:safe_write_to_file).with("/etc/systemd/system/disk-full-check@.service", satisfy { |s| s.include?("disk-full-check") })
      expect(pg_setup).to receive(:safe_write_to_file).with("/etc/systemd/system/disk-full-check@.timer", satisfy { |s| s.include?("OnBootSec=30s") })
      expect(pg_setup).to receive(:_run_command).with("sudo systemctl daemon-reload")
      expect(pg_setup).to receive(:_run_command).with("sudo", "systemctl", "enable", "--now", "disk-full-check@17.timer")
      expect(pg_setup).to receive(:_run_command).with("rm", "-rf", "/wal/17")
      expect(pg_setup).to receive(:_run_command).with("install", "-d", "-o", "postgres", "/wal/17")
      pg_setup.setup_data_directory
    end
  end

  describe "#create_cluster" do
    it "puts pg_wal under /wal when mounted, after the initdb separator" do
      expect(pg_setup).to receive(:wal_mounted?).and_return(true)
      expect(pg_setup).to receive(:_run_command).with("pg_createcluster", "17", "main", "--port=5432", "--", "--locale-provider=builtin", "--builtin-locale=C.UTF-8", "--waldir=/wal/17/pg_wal")
      pg_setup.create_cluster
    end

    it "adds the initdb separator for the waldir on 16" do
      pg_setup = described_class.new("16")
      expect(pg_setup).to receive(:wal_mounted?).and_return(true)
      expect(pg_setup).to receive(:_run_command).with("pg_createcluster", "16", "main", "--port=5432", "--locale=C.UTF8", "--", "--waldir=/wal/16/pg_wal")
      pg_setup.create_cluster
    end
  end

  describe "#after_backup_fetch" do
    it "moves a restored pg_wal onto the WAL filesystem" do
      expect(pg_setup).to receive(:wal_mounted?).and_return(true)
      expect(File).to receive(:directory?).with("/dat/17/data/pg_wal").and_return(true)
      expect(File).to receive(:symlink?).with("/dat/17/data/pg_wal").and_return(false)
      expect(pg_setup).to receive(:_run_command).with("sudo", "-u", "postgres", "mv", "/dat/17/data/pg_wal", "/wal/17/pg_wal")
      expect(pg_setup).to receive(:_run_command).with("sudo", "-u", "postgres", "ln", "-s", "/wal/17/pg_wal", "/dat/17/data/pg_wal")
      pg_setup.after_backup_fetch
    end

    it "creates the WAL directory when the restore left no real one" do
      expect(pg_setup).to receive(:wal_mounted?).and_return(true)
      expect(File).to receive(:directory?).with("/dat/17/data/pg_wal").and_return(false)
      expect(pg_setup).to receive(:_run_command).with("sudo", "-u", "postgres", "rm", "-f", "/dat/17/data/pg_wal")
      expect(pg_setup).to receive(:_run_command).with("sudo", "-u", "postgres", "install", "-d", "/wal/17/pg_wal")
      expect(pg_setup).to receive(:_run_command).with("sudo", "-u", "postgres", "ln", "-s", "/wal/17/pg_wal", "/dat/17/data/pg_wal")
      pg_setup.after_backup_fetch
    end

    it "leaves a single-filesystem restore alone" do
      expect(pg_setup).to receive(:wal_mounted?).and_return(false)
      expect(pg_setup).not_to receive(:_run_command)
      expect(pg_setup.after_backup_fetch).to be_nil
    end
  end
end
