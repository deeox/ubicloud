# frozen_string_literal: true

require "etc"
require "fileutils"
require_relative "../../common/lib/util"

# Network and CPU scheduler tuning for Postgres VMs, enabled by the
# ubicloud.net_cpu_tuning config. Ubuntu 26.04 or later only: 22.04 runs
# irqbalance, and revert restores the ENA driver defaults of 26.04 kernels.
#
# - RPS (receive packet steering): ENA has at most 8 queues, each with one
#   interrupt pinned to one CPU, so on larger VMs receive processing runs on
#   a few CPUs only. RPS spreads workload across all CPUs.
#   Skipped when every CPU has a queue or irqbalance is active.
# - Interrupt coalescing: replaces the driver's adaptive rx moderation with a
#   fixed 64us rx/tx window, so the NIC raises one interrupt per batch of
#   packets instead of nearly one per packet under load, at up to 64us of
#   extra latency per packet.
# - NO_SIS_UTIL: SIS_UTIL stops the scheduler's search for an idle CPU on
#   wakeup once the cache domain looks busy, so woken backends queue behind
#   busy CPUs while others idle. Turned off below 64 vCPUs only.
# - Walsender nice -10: with synchronous replication every commit waits for
#   a walsender to relay the replica's flush and wake backends while holding
#   SyncRepLock. At nice 0 it waits for a CPU like any backend and gets
#   preempted holding the lock.
class NetCpuTuning
  UNIT_NAME = "pg-net-cpu-tuning.service"
  UNIT_PATH = "/etc/systemd/system/#{UNIT_NAME}".freeze
  UDEV_RULE_PATH = "/etc/udev/rules.d/90-pg-net-cpu-tuning.rules"
  WALSENDER_SCRIPT = "/home/ubi/postgres/bin/apply-walsender-priority"
  SCHED_FEATURES = "/sys/kernel/debug/sched/features"

  # Below this, every CPU already owns a NIC queue and the tuning only adds
  # latency (coalescing) or cross-CPU work (RPS).
  MIN_VCPUS = 16
  COALESCE_USECS = 64
  # ENA driver defaults on 26.04 kernels: adaptive (DIM) rx moderation
  # starting at 20us, and 64us tx moderation.
  DEFAULT_RX_USECS = 20
  DEFAULT_TX_USECS = 64
  # NO_SIS_UTIL is only applied below this many vCPUs.
  SIS_UTIL_MAX_VCPUS = 64
  WALSENDER_NICE = -10
  WALSENDER_INTERVAL_SECS = 30

  UNIT = <<~UNIT
    [Unit]
    Description=Postgres network and CPU scheduler tuning
    After=network-pre.target sys-kernel-debug.mount

    [Service]
    Type=simple
    ExecStartPre=-/home/ubi/postgres/bin/apply-net-cpu-tuning
    ExecStart=#{WALSENDER_SCRIPT} #{WALSENDER_NICE} #{WALSENDER_INTERVAL_SECS}
    Restart=on-failure
    RestartSec=30

    [Install]
    WantedBy=multi-user.target
  UNIT

  UDEV_RULE = %(ACTION=="add", SUBSYSTEM=="net", DRIVERS=="ena", RUN+="/usr/bin/systemctl --no-block try-restart #{UNIT_NAME}"\n)

  FILES = {UNIT_PATH => UNIT, UDEV_RULE_PATH => UDEV_RULE}.freeze

  def self.configure(enabled:)
    if enabled && ubuntu26_or_later?
      install
    elsif File.exist?(UNIT_PATH)
      uninstall
    end
  end

  # Always restarts: the tuning values live in this file and its scripts,
  # not in the unit, so a rhizome update only applies through ExecStartPre.
  def self.install
    changed = false
    FILES.each do |path, content|
      next if File.exist?(path) && File.read(path) == content
      safe_write_to_file(path, content)
      changed = true
    end
    if changed
      r "systemctl", "daemon-reload"
      r "udevadm", "control", "--reload"
      r "systemctl", "enable", UNIT_NAME
    end
    r "systemctl", "restart", UNIT_NAME
  end

  # Reverts before removing the unit, since configure only uninstalls while
  # the unit exists: a failed revert is retried by the next configure.
  def self.uninstall
    r "systemctl", "disable", "--now", UNIT_NAME
    revert
    FileUtils.rm_f(FILES.keys)
    r "systemctl", "daemon-reload"
    r "udevadm", "control", "--reload"
  end

  # ExecStartPre of the service.
  def self.apply
    vcpus = Etc.nprocessors
    return if vcpus < MIN_VCPUS
    irqbalance = irqbalance_active?
    ena_nics.each do |nic|
      queues = rx_queues(nic)
      set_rps(queues, (queues.length < vcpus && !irqbalance) ? rps_mask(vcpus) : "0")
      r "ethtool", "-C", nic, "adaptive-rx", "off", "rx-usecs", COALESCE_USECS.to_s, "tx-usecs", COALESCE_USECS.to_s
    end
    # Larger VMs have enough CPUs per cache domain for SIS_UTIL's cutoff to
    # pay off, so leave the kernel's heuristic in place there.
    set_sched_feature((vcpus < SIS_UTIL_MAX_VCPUS) ? "NO_SIS_UTIL" : "SIS_UTIL")
  end

  def self.revert
    ena_nics.each do |nic|
      set_rps(rx_queues(nic), "0")
      r "ethtool", "-C", nic, "adaptive-rx", "on", "rx-usecs", DEFAULT_RX_USECS.to_s, "tx-usecs", DEFAULT_TX_USECS.to_s
    end
    set_sched_feature("SIS_UTIL")
    r WALSENDER_SCRIPT, "0"
  end

  def self.ubuntu26_or_later?
    Gem::Version.new(File.read("/etc/os-release")[/^VERSION_ID="?([\d.]+)/, 1] || "0") >= Gem::Version.new("26.04")
  end

  def self.ena_nics
    Dir.glob("/sys/class/net/*/device/driver").filter_map do |link|
      File.basename(File.dirname(File.dirname(link))) if File.basename(File.readlink(link)) == "ena"
    end.sort
  end

  def self.rx_queues(nic)
    Dir.glob("/sys/class/net/#{nic}/queues/rx-*").sort
  end

  def self.irqbalance_active?
    r("systemctl", "is-active", "irqbalance", expect: [0, 3, 4]).strip == "active"
  end

  # rps_cpus takes a hex mask in comma-separated 32-bit groups, most
  # significant first, e.g. 64 CPUs -> "ffffffff,ffffffff".
  def self.rps_mask(vcpus)
    hex = ((1 << vcpus) - 1).to_s(16)
    hex = hex.rjust((hex.length + 7) / 8 * 8, "0")
    hex.scan(/.{8}/).join(",").sub(/\A0+(?=[0-9a-f])/, "")
  end

  def self.set_rps(queues, mask)
    queues.each { |q| File.write(File.join(q, "rps_cpus"), mask) }
  end

  # sched features live in debugfs, which is not a stable interface: skip
  # quietly if the file or the feature is missing on this kernel.
  def self.set_sched_feature(feature)
    return unless File.exist?(SCHED_FEATURES)
    return unless File.read(SCHED_FEATURES).split.any? { |f| f.delete_prefix("NO_") == "SIS_UTIL" }
    File.write(SCHED_FEATURES, feature)
  end
end
