# frozen_string_literal: true

require_relative "../lib/net_cpu_tuning"

RSpec.describe NetCpuTuning do
  def stub_ena_nics(nics)
    links = nics.map { |n| "/sys/class/net/#{n}/device/driver" }
    allow(Dir).to receive(:glob).with("/sys/class/net/*/device/driver").and_return(links + ["/sys/class/net/lo/device/driver"])
    links.each { |l| allow(File).to receive(:readlink).with(l).and_return("../../../../bus/pci/drivers/ena") }
    allow(File).to receive(:readlink).with("/sys/class/net/lo/device/driver").and_return("../../bus/platform/drivers/other")
  end

  def stub_queues(nic, count)
    allow(Dir).to receive(:glob).with("/sys/class/net/#{nic}/queues/rx-*").and_return((0...count).map { |i| "/sys/class/net/#{nic}/queues/rx-#{i}" })
  end

  # Callers stub File.exist? with and_call_original first, so this does not
  # override their other File.exist? stubs.
  def stub_sched_features(content)
    allow(File).to receive(:exist?).with(NetCpuTuning::SCHED_FEATURES).and_return(!content.nil?)
    allow(File).to receive(:read).with(NetCpuTuning::SCHED_FEATURES).and_return(content) if content
  end

  describe ".configure" do
    before { allow(described_class).to receive(:ubuntu26_or_later?).and_return(true) }

    it "installs the unit and udev rule, enables and restarts the unit when enabled" do
      allow(File).to receive(:exist?).and_call_original
      allow(File).to receive(:exist?).with(described_class::UNIT_PATH).and_return(false)
      allow(File).to receive(:exist?).with(described_class::UDEV_RULE_PATH).and_return(false)
      expect(described_class).to receive(:safe_write_to_file).with(described_class::UNIT_PATH, described_class::UNIT)
      expect(described_class).to receive(:safe_write_to_file).with(described_class::UDEV_RULE_PATH, described_class::UDEV_RULE)
      expect(described_class).to receive(:_run_command).with("systemctl", "daemon-reload")
      expect(described_class).to receive(:_run_command).with("udevadm", "control", "--reload")
      expect(described_class).to receive(:_run_command).with("systemctl", "enable", described_class::UNIT_NAME)
      expect(described_class).to receive(:_run_command).with("systemctl", "restart", described_class::UNIT_NAME)
      described_class.configure(enabled: true)
    end

    it "restarts the unit to reapply the tuning when the files are already current" do
      allow(File).to receive(:exist?).and_call_original
      [described_class::UNIT_PATH, described_class::UDEV_RULE_PATH].each { |p| allow(File).to receive(:exist?).with(p).and_return(true) }
      allow(File).to receive(:read).with(described_class::UNIT_PATH).and_return(described_class::UNIT)
      allow(File).to receive(:read).with(described_class::UDEV_RULE_PATH).and_return(described_class::UDEV_RULE)
      expect(described_class).not_to receive(:safe_write_to_file)
      expect(described_class).to receive(:_run_command).with("systemctl", "restart", described_class::UNIT_NAME)
      described_class.configure(enabled: true)
    end

    it "stops the unit, reverts the tuning, then removes the unit when disabled and the unit is present" do
      allow(File).to receive(:exist?).and_call_original
      allow(File).to receive(:exist?).with(described_class::UNIT_PATH).and_return(true)
      stub_ena_nics(["ens36"])
      stub_queues("ens36", 1)
      stub_sched_features("NO_SIS_UTIL")
      expect(described_class).to receive(:_run_command).with("systemctl", "disable", "--now", described_class::UNIT_NAME).ordered
      expect(File).to receive(:write).with("/sys/class/net/ens36/queues/rx-0/rps_cpus", "0").ordered
      expect(described_class).to receive(:_run_command).with("ethtool", "-C", "ens36", "adaptive-rx", "on", "rx-usecs", "20", "tx-usecs", "64").ordered
      expect(File).to receive(:write).with(described_class::SCHED_FEATURES, "SIS_UTIL").ordered
      expect(described_class).to receive(:_run_command).with(described_class::WALSENDER_SCRIPT, "0").ordered
      expect(FileUtils).to receive(:rm_f).with([described_class::UNIT_PATH, described_class::UDEV_RULE_PATH]).ordered
      expect(described_class).to receive(:_run_command).with("systemctl", "daemon-reload").ordered
      expect(described_class).to receive(:_run_command).with("udevadm", "control", "--reload").ordered
      described_class.configure(enabled: false)
    end

    it "keeps the unit for a retry when revert fails" do
      allow(File).to receive(:exist?).and_call_original
      allow(File).to receive(:exist?).with(described_class::UNIT_PATH).and_return(true)
      stub_ena_nics(["ens36"])
      stub_queues("ens36", 1)
      allow(File).to receive(:write).with("/sys/class/net/ens36/queues/rx-0/rps_cpus", "0")
      expect(described_class).to receive(:_run_command).with("systemctl", "disable", "--now", described_class::UNIT_NAME)
      expect(described_class).to receive(:_run_command).with("ethtool", "-C", "ens36", "adaptive-rx", "on", "rx-usecs", "20", "tx-usecs", "64").and_raise(CommandFail.new("ethtool failed", "", ""))
      expect(FileUtils).not_to receive(:rm_f)
      expect { described_class.configure(enabled: false) }.to raise_error(CommandFail)
    end

    it "does nothing when enabled before Ubuntu 26.04" do
      allow(described_class).to receive(:ubuntu26_or_later?).and_return(false)
      allow(File).to receive(:exist?).and_call_original
      allow(File).to receive(:exist?).with(described_class::UNIT_PATH).and_return(false)
      expect(described_class).not_to receive(:safe_write_to_file)
      expect(described_class).not_to receive(:_run_command)
      described_class.configure(enabled: true)
    end

    it "does nothing when disabled and never installed" do
      allow(File).to receive(:exist?).and_call_original
      allow(File).to receive(:exist?).with(described_class::UNIT_PATH).and_return(false)
      expect(described_class).not_to receive(:_run_command)
      described_class.configure(enabled: false)
    end
  end

  describe ".apply" do
    before do
      stub_ena_nics(["ens36"])
      stub_queues("ens36", 8)
    end

    it "does nothing below the vCPU threshold" do
      allow(Etc).to receive(:nprocessors).and_return(8)
      expect(described_class).not_to receive(:_run_command)
      expect(File).not_to receive(:write)
      described_class.apply
    end

    it "spreads RPS across all CPUs, sets coalescing and NO_SIS_UTIL when queues < vCPUs and irqbalance is inactive" do
      allow(Etc).to receive(:nprocessors).and_return(16)
      stub_sched_features("PLACE_LAG SIS_UTIL WA_IDLE")
      expect(described_class).to receive(:_run_command).with("systemctl", "is-active", "irqbalance", expect: [0, 3, 4]).and_return("inactive\n")
      (0...8).each { |i| expect(File).to receive(:write).with("/sys/class/net/ens36/queues/rx-#{i}/rps_cpus", "ffff") }
      expect(described_class).to receive(:_run_command).with("ethtool", "-C", "ens36", "adaptive-rx", "off", "rx-usecs", "64", "tx-usecs", "64")
      expect(File).to receive(:write).with(described_class::SCHED_FEATURES, "NO_SIS_UTIL")
      described_class.apply
    end

    it "checks irqbalance once for all NICs" do
      allow(Etc).to receive(:nprocessors).and_return(16)
      stub_ena_nics(["ens35", "ens36"])
      stub_queues("ens35", 8)
      stub_sched_features(nil)
      expect(described_class).to receive(:_run_command).with("systemctl", "is-active", "irqbalance", expect: [0, 3, 4]).once.and_return("inactive\n")
      %w[ens35 ens36].each do |n|
        (0...8).each { |i| expect(File).to receive(:write).with("/sys/class/net/#{n}/queues/rx-#{i}/rps_cpus", "ffff") }
        expect(described_class).to receive(:_run_command).with("ethtool", "-C", n, "adaptive-rx", "off", "rx-usecs", "64", "tx-usecs", "64")
      end
      described_class.apply
    end

    it "clears RPS when irqbalance is active" do
      allow(Etc).to receive(:nprocessors).and_return(16)
      stub_sched_features(nil)
      expect(described_class).to receive(:_run_command).with("systemctl", "is-active", "irqbalance", expect: [0, 3, 4]).and_return("active\n")
      (0...8).each { |i| expect(File).to receive(:write).with("/sys/class/net/ens36/queues/rx-#{i}/rps_cpus", "0") }
      expect(described_class).to receive(:_run_command).with("ethtool", "-C", "ens36", "adaptive-rx", "off", "rx-usecs", "64", "tx-usecs", "64")
      described_class.apply
    end

    it "clears RPS when every CPU has a queue" do
      allow(Etc).to receive(:nprocessors).and_return(16)
      stub_queues("ens36", 16)
      stub_sched_features("NO_SIS_UTIL")
      expect(described_class).to receive(:_run_command).with("systemctl", "is-active", "irqbalance", expect: [0, 3, 4]).once.and_return("inactive\n")
      (0...16).each { |i| expect(File).to receive(:write).with("/sys/class/net/ens36/queues/rx-#{i}/rps_cpus", "0") }
      expect(described_class).to receive(:_run_command).with("ethtool", "-C", "ens36", "adaptive-rx", "off", "rx-usecs", "64", "tx-usecs", "64")
      expect(File).to receive(:write).with(described_class::SCHED_FEATURES, "NO_SIS_UTIL")
      described_class.apply
    end

    it "skips the sched feature when the kernel does not have SIS_UTIL" do
      allow(Etc).to receive(:nprocessors).and_return(16)
      stub_queues("ens36", 16)
      stub_sched_features("PLACE_LAG WA_IDLE")
      allow(described_class).to receive(:_run_command).with("systemctl", "is-active", "irqbalance", expect: [0, 3, 4]).and_return("inactive\n")
      allow(File).to receive(:write).with(/rps_cpus\z/, "0")
      expect(described_class).to receive(:_run_command).with("ethtool", "-C", "ens36", "adaptive-rx", "off", "rx-usecs", "64", "tx-usecs", "64")
      expect(File).not_to receive(:write).with(described_class::SCHED_FEATURES, anything)
      described_class.apply
    end

    it "keeps SIS_UTIL on VMs with 64 or more vCPUs" do
      allow(Etc).to receive(:nprocessors).and_return(64)
      stub_queues("ens36", 64)
      stub_sched_features("PLACE_LAG NO_SIS_UTIL WA_IDLE")
      allow(described_class).to receive(:_run_command).with("systemctl", "is-active", "irqbalance", expect: [0, 3, 4]).and_return("inactive\n")
      allow(File).to receive(:write).with(/rps_cpus\z/, "0")
      expect(described_class).to receive(:_run_command).with("ethtool", "-C", "ens36", "adaptive-rx", "off", "rx-usecs", "64", "tx-usecs", "64")
      expect(File).to receive(:write).with(described_class::SCHED_FEATURES, "SIS_UTIL")
      described_class.apply
    end
  end

  describe ".revert" do
    it "clears RPS, restores the ENA driver's default coalescing and SIS_UTIL, and resets walsenders to nice 0" do
      allow(File).to receive(:exist?).and_call_original
      stub_ena_nics(["ens35", "ens36"])
      stub_queues("ens35", 2)
      stub_queues("ens36", 2)
      stub_sched_features("NO_SIS_UTIL")
      %w[ens35 ens36].each do |n|
        (0...2).each { |i| expect(File).to receive(:write).with("/sys/class/net/#{n}/queues/rx-#{i}/rps_cpus", "0") }
        expect(described_class).to receive(:_run_command).with("ethtool", "-C", n, "adaptive-rx", "on", "rx-usecs", "20", "tx-usecs", "64")
      end
      expect(File).to receive(:write).with(described_class::SCHED_FEATURES, "SIS_UTIL")
      expect(described_class).to receive(:_run_command).with(described_class::WALSENDER_SCRIPT, "0")
      described_class.revert
    end
  end

  it "runs the walsender priority loop every 30 seconds as the unit's main process" do
    expect(described_class::UNIT).to include("ExecStart=#{described_class::WALSENDER_SCRIPT} -10 30")
  end

  describe ".ubuntu26_or_later?" do
    it "is true on Ubuntu 26.04 and later only" do
      allow(File).to receive(:read).with("/etc/os-release").and_return(
        %(NAME="Ubuntu"\nVERSION_ID="26.04"\n), %(NAME="Ubuntu"\nVERSION_ID="28.04"\n),
        %(NAME="Ubuntu"\nVERSION_ID="22.04"\n), %(NAME="Ubuntu"\n),
      )
      expect(described_class.ubuntu26_or_later?).to be true
      expect(described_class.ubuntu26_or_later?).to be true
      expect(described_class.ubuntu26_or_later?).to be false
      expect(described_class.ubuntu26_or_later?).to be false
    end
  end

  describe ".rps_mask" do
    it "formats masks as comma-separated 32-bit groups without leading zeros" do
      expect(described_class.rps_mask(16)).to eq("ffff")
      expect(described_class.rps_mask(32)).to eq("ffffffff")
      expect(described_class.rps_mask(48)).to eq("ffff,ffffffff")
      expect(described_class.rps_mask(64)).to eq("ffffffff,ffffffff")
    end
  end

  describe ".ena_nics" do
    it "returns only interfaces bound to the ena driver" do
      stub_ena_nics(["ens36", "ens35"])
      expect(described_class.ena_nics).to eq(["ens35", "ens36"])
    end
  end
end
