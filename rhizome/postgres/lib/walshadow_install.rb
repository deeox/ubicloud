# frozen_string_literal: true

require "fileutils"
require "time"
require "tmpdir"
require_relative "../../common/lib/util"

class WalshadowInstall
  # walshadow-run, the unit's ExecStart, is the image's and is not replaced here
  BIN = "/usr/local/bin/walshadow-stream"
  BUILD_INFO = "/usr/local/share/walshadow/build-info"
  TARGETS = {"x64" => "x86_64-unknown-linux-gnu", "arm64" => "aarch64-unknown-linux-gnu"}.freeze
  # must match the asset names built by flavors/walshadow/setup.sh in postgres-vm-images
  RELEASE_SUFFIXES = {"ubuntu-2204" => "", "ubuntu-2604" => "-ubuntu26.04"}.freeze

  def self.module_path(pg_version)
    File.join(r("/usr/lib/postgresql/#{pg_version}/bin/pg_config", "--pkglibdir").strip, "walshadow.so")
  end

  # the pair the previous install replaced; a destination with no .prev was
  # created by that install and has nothing to go back to
  def self.revert(pg_version)
    [BIN, module_path(pg_version), BUILD_INFO].each do |to|
      r "mv", "#{to}.prev", to if File.exist?("#{to}.prev")
    end
  end

  def initialize(base_url, version, arch, pg_version, archive_sha256, module_archive_sha256, family)
    @base_url = base_url.chomp("/")
    @version = version
    @target = TARGETS.fetch(arch)
    @suffix = RELEASE_SUFFIXES.fetch(family)
    @pg_version = pg_version
    @digests = {bin_archive => archive_sha256, module_archive => module_archive_sha256}
  end

  def run
    Dir.mktmpdir("walshadow-release") do |dir|
      bin = extract(dir, bin_archive, "walshadow-stream")
      ext = extract(dir, module_archive, "walshadow.so")
      install_pair(bin => [BIN, "755"], ext => [module_path, "644"])
    end
    write_build_info
  end

  def install_pair(pairs)
    undo = []
    pairs.each do |from, (to, mode)|
      replaced = backup(to)
      undo << [to, replaced]
      r "install", "-m", mode, from, to
    end
  rescue => e
    undo.reverse_each do |to, replaced|
      replaced ? r("mv", "#{to}.prev", to) : FileUtils.rm_f(to)
    rescue CommandFail, SystemCallError => revert_error
      warn "walshadow install: could not revert #{to}: #{revert_error.message}"
    end
    raise e
  end

  def backup(to)
    return false unless File.exist?(to)

    r "cp", "-a", to, "#{to}.prev"
    true
  end

  def release_version
    @version.delete_prefix("v")
  end

  def bin_archive
    "walshadow-#{release_version}-#{@target}#{@suffix}.tar.gz"
  end

  def module_archive
    "walshadow-pgext-#{release_version}-pg#{@pg_version}-#{@target}#{@suffix}.tar.gz"
  end

  def module_path
    @module_path ||= self.class.module_path(@pg_version)
  end

  def fetch(dir, asset)
    path = File.join(dir, asset)
    digest = curl_file("#{@base_url}/#{asset}", path)
    fail "Invalid SHA-256 digest for #{asset}" unless digest == @digests.fetch(asset)

    path
  end

  def extract(dir, asset, member)
    archive = fetch(dir, asset)
    r "tar", "-xzf", archive, "-C", dir, "--strip-components", "1", "--wildcards", "*/#{member}"
    File.join(dir, member)
  end

  # backed up like the pair, so a revert cannot leave this claiming a version
  # that is no longer installed
  def write_build_info
    FileUtils.mkdir_p(File.dirname(BUILD_INFO))
    backup(BUILD_INFO)
    File.write(BUILD_INFO, <<~INFO)
      WALSHADOW_VERSION=#{@version}
      WALSHADOW_INSTALLED_AT=#{Time.now.utc.iso8601}
      WALSHADOW_INSTALLED_IN_PLACE=1
      PG_EXT_VERSIONS=#{@pg_version}
    INFO
    File.chmod(0o644, BUILD_INFO)
  end
end
