# frozen_string_literal: true

require "logger"
require_relative "../../lib/io_throttle"
require_relative "../../lib/override/io_throttle"

RSpec.describe IoThrottle do
  let(:logger) { instance_double(Logger, info: nil, warn: nil) }
  let(:throttle) { described_class.new("17-main", logger, 100) }
  let(:service_cgroup) { "/sys/fs/cgroup/system.slice/system-postgresql.slice/postgresql@17-main.service" }
  let(:throttled_cgroup) { "#{service_cgroup}/throttled" }

  describe "#find_immune_pids" do
    it "does not exempt walwriter once WAL has its own filesystem" do
      allow(throttle).to receive(:wal_mounted?).and_return(true)
      expect(throttle).to receive(:find_postmaster_pid).and_return(100)
      expect(File).to receive(:read).with("/proc/100/task/100/children").and_return("101")
      expect(File).to receive(:read).with("/proc/101/cmdline").and_return("postgres: 17/main: walwriter")

      expect(throttle.find_immune_pids).not_to include(101)
    end

    it "keeps walwriter exempt on a single-filesystem server, as upstream does" do
      allow(throttle).to receive(:wal_mounted?).and_return(false)
      expect(throttle).to receive(:find_postmaster_pid).and_return(100)
      expect(File).to receive(:read).with("/proc/100/task/100/children").and_return("101")
      expect(File).to receive(:read).with("/proc/101/cmdline").and_return("postgres: 17/main: walwriter")

      expect(throttle.find_immune_pids).to include(101)
    end
  end

  describe "with WAL on its own filesystem" do
    before { allow(throttle).to receive(:wal_mounted?).and_return(true) }

    it "resolves the WAL device alongside the data device" do
      expect(File).to receive(:directory?).with(service_cgroup).and_return(true)
      expect(throttle).to receive(:find_device_id).with("/dat").and_return("8:0")
      expect(throttle).to receive(:find_whole_device_id).with("/wal").and_return("259:1")
      expect(File).to receive(:read).with("#{throttled_cgroup}/io.max").and_return("8:0 wbps=104857600\n")
      expect(File).to receive(:write).with("#{throttled_cgroup}/io.max", "8:0 wbps=max")
      expect(File).to receive(:write).with("#{throttled_cgroup}/io.max", "259:1 wbps=max")
      throttle.apply(nil)
    end

    it "throttles the WAL device too, since io.max is per device" do
      throttle.instance_variable_set(:@dev_id, "8:0")
      throttle.instance_variable_set(:@wal_dev_id, "259:1")
      expect(File).to receive(:read).with("#{throttled_cgroup}/io.max").and_return("8:0 wbps=max\n")
      expect(File).to receive(:write).with("#{throttled_cgroup}/io.max", "8:0 wbps=104857600")
      expect(File).to receive(:write).with("#{throttled_cgroup}/io.max", "259:1 wbps=104857600")
      throttle.send(:set_io_limit, 100)
    end

    it "throttles on whichever filesystem is fuller" do
      allow(File).to receive(:exist?).with("/dat/17/data/standby.signal").and_return(false)
      allow(File).to receive(:exist?).with("/dat/17/data/recovery.signal").and_return(false)
      expect(throttle).to receive(:_run_command).with("df --output=pcent /dat | tail -n 1").and_return("  50%\n")
      expect(throttle).to receive(:_run_command).with("df --output=pcent /wal | tail -n 1").and_return("  97%\n")
      expect(throttle.send(:calculate_disk_usage_throttle)).to eq(34)
    end

    it "leaves a recovering server unthrottled however full WAL is" do
      allow(File).to receive(:exist?).with("/dat/17/data/standby.signal").and_return(true)
      expect(throttle).not_to receive(:_run_command)
      expect(throttle.send(:calculate_disk_usage_throttle)).to be_nil
    end

    it "leaves the data volume's limit alone while WAL has room" do
      allow(File).to receive(:exist?).with("/dat/17/data/standby.signal").and_return(false)
      allow(File).to receive(:exist?).with("/dat/17/data/recovery.signal").and_return(false)
      expect(throttle).to receive(:_run_command).with("df --output=pcent /dat | tail -n 1").and_return("  95%\n")
      expect(throttle).to receive(:_run_command).with("df --output=pcent /wal | tail -n 1").and_return("  40%\n")
      expect(throttle.send(:calculate_disk_usage_throttle)).to eq(56)
    end
  end

  describe "#remove_throttle" do
    it "reports no limit when the cgroup has gone away mid-clear" do
      allow(throttle).to receive_messages(wal_dev_id: "259:1")
      expect(File).to receive(:read).with("#{throttled_cgroup}/io.max").and_return("wbps=104857600")
      allow(File).to receive(:write)
      expect(File).to receive(:write).with("#{throttled_cgroup}/io.max", "259:1 wbps=max").and_raise(Errno::ENOENT)

      expect(throttle.remove_throttle).to be false
    end
  end

  describe "#wal_mounted?" do
    it "is true when /wal is mounted" do
      expect(File).to receive(:foreach).with("/proc/mounts").and_return(["/dev/nvme1n1p1 /wal ext4 rw 0 0"].each)
      expect(throttle.send(:wal_mounted?)).to be true
    end

    it "is false when it is only a directory" do
      expect(File).to receive(:foreach).with("/proc/mounts").and_return(["/dev/bcache0 /dat ext4 rw 0 0"].each)
      expect(throttle.send(:wal_mounted?)).to be false
    end

    it "is false where /proc/mounts does not exist" do
      expect(File).to receive(:foreach).with("/proc/mounts").and_raise(Errno::ENOENT)
      expect(throttle.send(:wal_mounted?)).to be false
    end
  end

  describe "#find_whole_device_id" do
    it "resolves a partition to its parent, which is what io.max accepts" do
      expect(throttle).to receive(:_run_command).with("findmnt", "-n", "-o", "SOURCE", "/wal").and_return("/dev/nvme1n1p1\n")
      expect(File).to receive(:realpath).with("/dev/nvme1n1p1").and_return("/dev/nvme1n1p1")
      expect(throttle).to receive(:_run_command).with("lsblk", "-no", "PKNAME", "/dev/nvme1n1p1").and_return("nvme1n1\n")
      stat = instance_double(File::Stat, rdev_major: 259, rdev_minor: 0)
      expect(File).to receive(:stat).with("/dev/nvme1n1").and_return(stat)
      expect(throttle.send(:find_whole_device_id, "/wal")).to eq("259:0")
    end

    it "uses the device itself when WAL already has a whole disk" do
      expect(throttle).to receive(:_run_command).with("findmnt", "-n", "-o", "SOURCE", "/wal").and_return("/dev/nvme1n1\n")
      expect(File).to receive(:realpath).with("/dev/nvme1n1").and_return("/dev/nvme1n1")
      expect(throttle).to receive(:_run_command).with("lsblk", "-no", "PKNAME", "/dev/nvme1n1").and_return("\n")
      stat = instance_double(File::Stat, rdev_major: 259, rdev_minor: 0)
      expect(File).to receive(:stat).with("/dev/nvme1n1").and_return(stat)
      expect(throttle.send(:find_whole_device_id, "/wal")).to eq("259:0")
    end
  end
end
