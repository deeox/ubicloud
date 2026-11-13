# frozen_string_literal: true

require "tmpdir"
require "fileutils"
require "open3"

# cache-assemble lays out the instance store and hands the cache to mkjolt,
# which dm-jolt ships and tests (test/mkjolt-test.sh). mkjolt is a stub
# here that logs its arguments and writes a record on create, so the /dat
# mount can be ordered against it.
# rubocop:disable RSpec/DescribeClass
RSpec.describe "cache-assemble for jolt" do
  # rubocop:enable RSpec/DescribeClass
  let(:script) { File.expand_path("../bin/cache-assemble", __dir__) }
  let(:tmpdir) { File.realpath(Dir.mktmpdir) }
  let(:bin) { File.join(tmpdir, "bin") }
  let(:dev) { File.join(tmpdir, "dev") }
  let(:byid) { File.join(dev, "disk", "by-id") }
  let(:calls) { File.join(tmpdir, "calls") }
  let(:glob) { "#{byid}/nvme-Amazon_EC2_NVMe_Instance_Storage*" }
  let(:size_dir) { File.join(tmpdir, "sizes") }
  let(:jolt_module) { "/usr/local/lib/jolt/dm-jolt-n32.ko" }
  let(:data) { "#{byid}/nvme-Amazon_Elastic_Block_Store_vol0abc" }
  let(:datas) { [data] }

  def stub(name, body)
    path = File.join(bin, name)
    File.write(path, "#!/bin/sh\n#{body}\n")
    File.chmod(0o755, path)
  end

  # blockdev reads each disk's size from a file named after the disk.
  def make_disk(name, bytes)
    path = File.join(dev, name)
    FileUtils.touch(path)
    File.write(File.join(size_dir, name), bytes.to_s)
    path
  end

  def link(alias_name, target)
    path = File.join(byid, alias_name)
    File.symlink(target, path)
    path
  end

  def stub_mkjolt(exit_code: 0)
    stub("mkjolt", <<~SH)
      echo "mkjolt $*" >> "#{calls}"
      [ "$1" = create ] && echo "jolt-record 1" > "#{cache_ready}"
      exit #{exit_code}
    SH
  end

  before do
    [bin, byid, size_dir].each { |d| FileUtils.mkdir_p(d) }
    FileUtils.touch(calls)
    %w[udevadm wipefs mkfs.ext4 parted].each { |c| stub(c, %(echo "#{c} $*" >> "#{calls}")) }
    stub("sleep", "exit 0")
    stub("blockdev", <<~SH)
      bytes=$(cat "#{size_dir}/$(basename "$2")" 2>/dev/null || echo 0)
      if [ "$1" = "--getsz" ]; then echo $((bytes / 512)); else echo "$bytes"; fi
    SH
    stub("mountpoint", "exit 1")
    stub("mount", %(echo "mount $* record=$([ -e "#{cache_ready}" ] && echo yes || echo no)" >> "#{calls}"))
    stub("blkid", %(echo "blkid $*" >> "#{calls}"; exit 2)) # no existing WAL label
    stub_mkjolt
  end

  after { FileUtils.rm_rf(tmpdir) }

  # Return the parent disk for partitions and an empty string for whole disks.
  def stub_lsblk(pkname_for = {})
    body = pkname_for.map { |part, parent| %(  #{part}) + ") echo #{File.basename(parent)} ;;" }.join("\n")
    stub("lsblk", "case \"$3\" in\n#{body}\n  *) echo ;;\nesac")
  end

  def run
    env = {
      "PATH" => "#{bin}:#{ENV["PATH"]}",
      "MKJOLT" => File.join(bin, "mkjolt"),
      "WAL_MNT" => File.join(tmpdir, "wal"), "DAT_MNT" => File.join(tmpdir, "dat"),
      "MD_DEV" => File.join(dev, "md0"), "IS_DEV" => "-e", "DEV_DIR" => dev,
    }
    env_file = File.join(tmpdir, "jolt.env")
    File.write(env_file, "CACHE_KIND=jolt\nDATA_DEVICES=\"#{datas.join(" ")}\"\nCACHE_GLOB=#{glob}\nJOLT_MODULE=#{jolt_module}\nJOLT_PROFILE=writeback-unordered\n")
    Open3.capture3(env, "bash", script, env_file)
  end

  def call_log = File.read(calls)

  def cache_ready = File.join(tmpdir, "wal", "jolt-cache-ready")

  def mkjolt_call(verb, *caches)
    "mkjolt #{verb} --name jolt-dat --record #{cache_ready} --cache #{caches.join(" ")} #{datas.map { |d| "--backing #{d}" }.join(" ")} " \
      "--profile writeback-unordered --module #{jolt_module} --array #{File.join(dev, "md0")}"
  end

  def expect_clean(result)
    _out, err, status = result
    # Some runners emit locale warnings on stderr.
    expect([status.exitstatus, err.lines.grep_v(/setlocale/).join]).to eq([0, ""])
  end

  describe "with one local NVMe beside the network volume" do
    let(:local) { make_disk("nvme1n1", 110 * 1024**3) }
    let(:wal_part) { make_disk("nvme1n1p1", 27 * 1024**3) }
    let(:local_link) { link("nvme-Amazon_EC2_NVMe_Instance_Storage_AWS111", local) }

    before do
      local_link
      link("nvme-Amazon_EC2_NVMe_Instance_Storage_AWS111_1", local) # provider alias for the same disk
      link("nvme-Amazon_EC2_NVMe_Instance_Storage_AWS111-part1", wal_part)
      stub_lsblk(wal_part => local)
    end

    it "creates the cache on the rest of the local disk, named once by its stable link, skipping aliases and partition links" do
      expect_clean(run)
      expect(call_log).to include(mkjolt_call("create", "#{local_link}-part2"))
    end

    context "with striped network volumes" do
      let(:datas) { %w[vol0abc vol0def vol0123].map { |v| "#{byid}/nvme-Amazon_Elastic_Block_Store_#{v}" } }

      it "hands mkjolt every network volume, in slot order" do
        expect_clean(run)
        expect(call_log).to include(mkjolt_call("create", "#{local_link}-part2"))
      end
    end

    it "keeps WAL on its own partition, sized at a quarter of local storage" do
      run
      # 110 GiB / 4 = 27.5 GiB, above the 16 GiB floor.
      expect(call_log).to match(/parted .*mkpart wal 1MiB (2816[0-9]|281[0-9]{2})MiB/)
      expect(call_log).to include("mkfs.ext4 -q -m 0 -L ubi-wal #{wal_part}")
    end

    it "creates the cache afresh when an earlier setup stopped before arming it" do
      stub("blkid", %(echo "#{wal_part}")) # WAL was formatted
      expect_clean(run)
      expect(call_log).not_to include("mkfs.ext4")
      expect(call_log).to include(mkjolt_call("create", "#{local_link}-part2"))
    end

    it "reassembles the recorded cache after a reboot, so the journal can replay it" do
      stub("blkid", %(echo "#{wal_part}"))
      FileUtils.mkdir_p(File.dirname(cache_ready))
      File.write(cache_ready, "jolt-record 1\n")
      expect_clean(run)
      expect(call_log).not_to include("parted")
      expect(call_log).to include(mkjolt_call("assemble", "#{local_link}-part2"))
    end

    it "mounts /dat only once mkjolt has recorded the cache" do
      expect_clean(run)
      expect(call_log).to include("mount #{File.join(tmpdir, "dat")} record=yes")
    end

    it "fails with mkjolt's exit code and leaves /dat unmounted when mkjolt refuses" do
      stub_mkjolt(exit_code: 7)
      _out, _err, status = run
      expect(status.exitstatus).to eq(7)
      expect(call_log).not_to include("mount #{File.join(tmpdir, "dat")}")
    end
  end

  describe "when the WAL would fill the first local disk" do
    # A quarter of 116 GiB is 29 GiB, more than the 16 GiB first disk holds.
    let(:first) { make_disk("nvme1n1", 16 * 1024**3) }
    let(:second) { make_disk("nvme2n1", 100 * 1024**3) }

    it "gives WAL the whole first disk and caches on the second" do
      link("nvme-Amazon_EC2_NVMe_Instance_Storage_AWS111", first)
      second_link = link("nvme-Amazon_EC2_NVMe_Instance_Storage_AWS222", second)
      stub_lsblk
      expect_clean(run)
      expect(call_log).to include("mkfs.ext4 -q -m 0 -L ubi-wal #{first}")
      expect(call_log).to include(mkjolt_call("create", second_link))
    end
  end

  describe "with several local NVMe left for the cache" do
    let(:first) { make_disk("nvme1n1", 20 * 1024**3) }
    let(:second) { make_disk("nvme2n1", 100 * 1024**3) }
    let(:third) { make_disk("nvme3n1", 100 * 1024**3) }

    it "hands mkjolt every disk WAL does not take, to stripe into one cache" do
      link("nvme-Amazon_EC2_NVMe_Instance_Storage_AWS111", first)
      second_link = link("nvme-Amazon_EC2_NVMe_Instance_Storage_AWS222", second)
      third_link = link("nvme-Amazon_EC2_NVMe_Instance_Storage_AWS333", third)
      stub_lsblk
      expect_clean(run)
      expect(call_log).to include(mkjolt_call("create", second_link, third_link))
    end
  end

  describe "with a partitioned WAL disk and more local NVMe" do
    # A quarter of 300 GiB is 75 GiB, which leaves room on the 200 GiB first disk.
    let(:first) { make_disk("nvme1n1", 200 * 1024**3) }
    let(:wal_part) { make_disk("nvme1n1p1", 75 * 1024**3) }
    let(:second) { make_disk("nvme2n1", 100 * 1024**3) }
    let(:first_link) { link("nvme-Amazon_EC2_NVMe_Instance_Storage_AWS111", first) }
    let(:second_link) { link("nvme-Amazon_EC2_NVMe_Instance_Storage_AWS222", second) }

    before do
      [first_link, second_link]
      stub_lsblk(wal_part => first)
    end

    it "hands mkjolt the first disk's cache partition, then the other disks" do
      expect_clean(run)
      expect(call_log).to include(mkjolt_call("create", "#{first_link}-part2", second_link))
    end

    it "reassembles the same devices, in the same order, after a reboot" do
      stub("blkid", %(echo "#{wal_part}"))
      FileUtils.mkdir_p(File.dirname(cache_ready))
      File.write(cache_ready, "jolt-record 1\n")
      expect_clean(run)
      expect(call_log).to include(mkjolt_call("assemble", "#{first_link}-part2", second_link))
    end
  end

  it "waits for local disks whose links udev has not made yet" do
    first = make_disk("nvme1n1", 16 * 1024**3)
    second = make_disk("nvme2n1", 100 * 1024**3)
    first_link = File.join(byid, "nvme-Amazon_EC2_NVMe_Instance_Storage_AWS111")
    second_link = File.join(byid, "nvme-Amazon_EC2_NVMe_Instance_Storage_AWS222")
    # udev makes the links on its first settle.
    stub("udevadm", %([ -e "#{second_link}" ] || { ln -s "#{first}" "#{first_link}"; ln -s "#{second}" "#{second_link}"; }))
    stub_lsblk
    expect_clean(run)
    expect(call_log).to include(mkjolt_call("create", second_link))
  end

  it "refuses a cache kind it does not assemble" do
    env_file = File.join(tmpdir, "other.env")
    File.write(env_file, "CACHE_KIND=lvmcache\nDATA_DEVICE=#{data}\nCACHE_GLOB=#{glob}\n")
    _out, err, status = Open3.capture3({"PATH" => "#{bin}:#{ENV["PATH"]}"}, "bash", script, env_file)
    # Some runners emit locale warnings on stderr.
    expect([status.exitstatus, err.lines.grep_v(/setlocale/).join]).to eq([2, "unknown CACHE_KIND 'lvmcache'\n"])
  end

  it "fails without any local NVMe" do
    _out, err, status = run
    expect([status.exitstatus, err.lines.grep_v(/setlocale/).join]).to eq([1, "no local NVMe found\n"])
  end
end
