# frozen_string_literal: true

# A separate WAL filesystem can fill while the data filesystem has space.
class IoThrottle
  # The WAL writer is exempt only when WAL shares the data filesystem.
  # With WAL on its own filesystem, the writer must be throttled.
  WAL_PRODUCER_PATTERN = "walwriter"

  WAL_MOUNT = "/wal"

  module PrependMethods
    # "writer" also matches the WAL writer. With a separate WAL filesystem,
    # keep the background writer exempt and throttle the WAL writer.
    def immune_patterns
      patterns = super - ["writer"] + ["background writer"]
      wal_mounted? ? patterns : patterns + [WAL_PRODUCER_PATTERN]
    end

    def remove_throttle
      had_limit = super
      File.write("#{@throttled_cgroup}/io.max", "#{wal_dev_id} wbps=max") if wal_dev_id
      had_limit
    rescue Errno::ENOENT
      false
    end

    def set_io_limit(throttle_mbps)
      changed = super
      File.write("#{@throttled_cgroup}/io.max", "#{wal_dev_id} wbps=#{throttle_mbps * 1024 * 1024}") if wal_dev_id
      changed
    end

    # The WAL filesystem fills from WAL alone, so it throttles on its own
    # pressure as well as the data volume's; the tighter limit wins. Recovery
    # stays exempt for the reason upstream gives.
    def calculate_disk_usage_throttle
      data = super
      return data if in_recovery? || !wal_mounted?

      [data, mount_usage_throttle(WAL_MOUNT)].compact.min
    end

    def mount_usage_throttle(mount)
      disk_usage_percent = Integer(r("df --output=pcent :mount | tail -n 1", mount: mount).strip.delete_suffix("%"), 10)
      return nil if disk_usage_percent < 91
      ratio = 1.0 - 0.11 * (disk_usage_percent - 91)
      (@disk_throughput_baseline_mbps * ratio).round
    end

    def wal_mounted?
      File.foreach("/proc/mounts").any? { |line| line.split[1] == WAL_MOUNT }
    rescue Errno::ENOENT
      false
    end

    def wal_dev_id
      return @wal_dev_id if defined?(@wal_dev_id)
      @wal_dev_id = wal_mounted? ? find_whole_device_id(WAL_MOUNT) : nil
    end

    # io.max accepts whole devices and rejects partition MAJ:MIN with ENODEV.
    # Throttle a WAL partition through its parent disk, including any sibling
    # cache partition. /dat already resolves to a whole device.
    def find_whole_device_id(mount_path)
      source = File.realpath(r("findmnt", "-n", "-o", "SOURCE", mount_path).strip)
      parent = r("lsblk", "-no", "PKNAME", source).lines.first.to_s.strip
      dev_stat = File.stat(parent.empty? ? source : "/dev/#{parent}")
      "#{dev_stat.rdev_major}:#{dev_stat.rdev_minor}"
    end
  end

  prepend PrependMethods
end
