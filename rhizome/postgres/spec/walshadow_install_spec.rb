# frozen_string_literal: true

require "tmpdir"
require_relative "../lib/walshadow_install"

RSpec.describe WalshadowInstall do
  subject(:install) { described_class.new("https://rel.example/v1.2.3/", "v1.2.3", "arm64", "17", "archive-digest", "module-digest", "ubuntu-2204") }

  let(:pkglibdir) { "/usr/lib/postgresql/17/lib" }
  let(:bin_archive) { "walshadow-1.2.3-aarch64-unknown-linux-gnu.tar.gz" }
  let(:module_archive) { "walshadow-pgext-1.2.3-pg17-aarch64-unknown-linux-gnu.tar.gz" }

  describe "#initialize" do
    it "refuses an arch with no release target" do
      expect { described_class.new("https://rel.example", "v1.2.3", "riscv", "17", "a", "b", "ubuntu-2204") }
        .to raise_error(KeyError)
    end

    it "refuses an image family with no release suffix" do
      expect { described_class.new("https://rel.example", "v1.2.3", "arm64", "17", "a", "b", "ubuntu-3004") }
        .to raise_error(KeyError)
    end
  end

  describe "#bin_archive, #module_archive and #module_path" do
    it "names the archives by version, PG major and target triple" do
      expect(described_class).to receive(:_run_command).with("/usr/lib/postgresql/17/bin/pg_config", "--pkglibdir").and_return("#{pkglibdir}\n")
      expect(install.bin_archive).to eq bin_archive
      expect(install.module_archive).to eq module_archive
      expect(install.module_path).to eq "#{pkglibdir}/walshadow.so"
    end

    it "suffixes the archives built for ubuntu 26.04" do
      install = described_class.new("https://rel.example", "v1.2.3", "arm64", "17", "a", "b", "ubuntu-2604")
      expect(install.bin_archive).to eq "walshadow-1.2.3-aarch64-unknown-linux-gnu-ubuntu26.04.tar.gz"
      expect(install.module_archive).to eq "walshadow-pgext-1.2.3-pg17-aarch64-unknown-linux-gnu-ubuntu26.04.tar.gz"
    end
  end

  describe "#fetch" do
    it "returns the staged path when the digest matches the pinned one" do
      Dir.mktmpdir do |dir|
        expect(install).to receive(:curl_file)
          .with("https://rel.example/v1.2.3/#{bin_archive}", File.join(dir, bin_archive))
          .and_return("archive-digest")
        expect(install.fetch(dir, bin_archive)).to eq File.join(dir, bin_archive)
      end
    end

    it "fails before installing anything when the digest does not match" do
      Dir.mktmpdir do |dir|
        expect(install).to receive(:curl_file).and_return("tampered")
        expect { install.fetch(dir, bin_archive) }
          .to raise_error(/Invalid SHA-256 digest for #{Regexp.escape(bin_archive)}/)
      end
    end

    it "has no digest for an archive it was not told about" do
      Dir.mktmpdir do |dir|
        expect(install).to receive(:curl_file).and_return("archive-digest")
        expect { install.fetch(dir, "walshadow-1.2.3-x86_64-unknown-linux-gnu.tar.gz") }.to raise_error(KeyError)
      end
    end
  end

  describe "#extract" do
    it "verifies the digest against the pinned one, then takes the member it installs" do
      Dir.mktmpdir do |dir|
        archive = File.join(dir, bin_archive)
        expect(install).to receive(:curl_file).with("https://rel.example/v1.2.3/#{bin_archive}", archive).and_return("archive-digest")
        expect(install).to receive(:_run_command)
          .with("tar", "-xzf", archive, "-C", dir, "--strip-components", "1", "--wildcards", "*/walshadow-stream")
        expect(install.extract(dir, bin_archive, "walshadow-stream")).to eq File.join(dir, "walshadow-stream")
      end
    end

    it "does not extract an archive whose digest does not match" do
      Dir.mktmpdir do |dir|
        expect(install).to receive(:curl_file).and_return("tampered")
        expect(install).not_to receive(:_run_command)
        expect { install.extract(dir, bin_archive, "walshadow-stream") }.to raise_error(/Invalid SHA-256 digest/)
      end
    end
  end

  describe "#install_pair" do
    it "reverts the half-written destination, not just the ones that finished" do
      Dir.mktmpdir do |dir|
        bin, ext = File.join(dir, "bin"), File.join(dir, "ext")
        FileUtils.touch([bin, ext])

        expect(install).to receive(:_run_command).with("cp", "-a", bin, "#{bin}.prev")
        expect(install).to receive(:_run_command).with("install", "-m", "755", "/new-bin", bin)
        expect(install).to receive(:_run_command).with("cp", "-a", ext, "#{ext}.prev")
        expect(install).to receive(:_run_command).with("install", "-m", "644", "/new-ext", ext).and_raise(CommandFail.new("no space left on device", "", ""))
        expect(install).to receive(:_run_command).with("mv", "#{ext}.prev", ext)
        expect(install).to receive(:_run_command).with("mv", "#{bin}.prev", bin)

        expect { install.install_pair("/new-bin" => [bin, "755"], "/new-ext" => [ext, "644"]) }
          .to raise_error(/no space left/)
      end
    end

    it "removes what it newly created when there was nothing to put back" do
      Dir.mktmpdir do |dir|
        bin, ext = File.join(dir, "bin"), File.join(dir, "ext")

        expect(install).to receive(:_run_command).with("install", "-m", "755", "/new-bin", bin) { FileUtils.touch(bin) }
        expect(install).to receive(:_run_command).with("install", "-m", "644", "/new-ext", ext).and_raise(CommandFail.new("boom", "", ""))
        expect(install).not_to receive(:_run_command).with("mv", any_args)

        expect { install.install_pair("/new-bin" => [bin, "755"], "/new-ext" => [ext, "644"]) }
          .to raise_error(/boom/)
        expect(File.exist?(bin)).to be false
      end
    end

    it "lets a failing backup stop the install before the destination is touched" do
      Dir.mktmpdir do |dir|
        bin = File.join(dir, "bin")
        File.write(bin, "the-working-binary")

        expect(install).to receive(:_run_command).with("cp", "-a", bin, "#{bin}.prev").and_raise(CommandFail.new("cp: permission denied", "", ""))
        expect(install).not_to receive(:_run_command).with("install", any_args)
        expect(install).not_to receive(:_run_command).with("mv", any_args)

        expect { install.install_pair("/new-bin" => [bin, "755"]) }.to raise_error(/permission denied/)
        expect(File.read(bin)).to eq "the-working-binary"
      end
    end

    it "keeps reverting, and reports the install's error, when a revert also fails" do
      Dir.mktmpdir do |dir|
        bin, ext = File.join(dir, "bin"), File.join(dir, "ext")
        FileUtils.touch([bin, ext])

        expect(install).to receive(:_run_command).with("cp", "-a", bin, "#{bin}.prev")
        expect(install).to receive(:_run_command).with("install", "-m", "755", "/new-bin", bin)
        expect(install).to receive(:_run_command).with("cp", "-a", ext, "#{ext}.prev")
        expect(install).to receive(:_run_command).with("install", "-m", "644", "/new-ext", ext).and_raise(CommandFail.new("no space left on device", "", ""))
        expect(install).to receive(:_run_command).with("mv", "#{ext}.prev", ext).and_raise(CommandFail.new("read-only file system", "", ""))
        expect(install).to receive(:_run_command).with("mv", "#{bin}.prev", bin)
        expect(install).to receive(:warn).with(/could not revert #{Regexp.escape(ext)}: read-only file system/)

        expect { install.install_pair("/new-bin" => [bin, "755"], "/new-ext" => [ext, "644"]) }
          .to raise_error(/no space left/)
      end
    end
  end

  describe ".revert" do
    it "puts the pair and the build info the install replaced back" do
      Dir.mktmpdir do |dir|
        bin, ext, info = File.join(dir, "bin"), File.join(dir, "walshadow.so"), File.join(dir, "build-info")
        FileUtils.touch(["#{bin}.prev", "#{ext}.prev", "#{info}.prev"])
        stub_const("WalshadowInstall::BIN", bin)
        stub_const("WalshadowInstall::BUILD_INFO", info)

        expect(described_class).to receive(:_run_command).with("/usr/lib/postgresql/17/bin/pg_config", "--pkglibdir").and_return("#{dir}\n")
        expect(described_class).to receive(:_run_command).with("mv", "#{bin}.prev", bin)
        expect(described_class).to receive(:_run_command).with("mv", "#{ext}.prev", ext)
        expect(described_class).to receive(:_run_command).with("mv", "#{info}.prev", info)
        described_class.revert("17")
      end
    end

    it "leaves a destination the previous install created alone" do
      Dir.mktmpdir do |dir|
        bin, ext = File.join(dir, "bin"), File.join(dir, "walshadow.so")
        FileUtils.touch("#{bin}.prev")
        stub_const("WalshadowInstall::BIN", bin)
        stub_const("WalshadowInstall::BUILD_INFO", File.join(dir, "build-info"))

        expect(described_class).to receive(:_run_command).with("/usr/lib/postgresql/17/bin/pg_config", "--pkglibdir").and_return("#{dir}\n")
        expect(described_class).to receive(:_run_command).with("mv", "#{bin}.prev", bin)
        expect(described_class).not_to receive(:_run_command).with("mv", "#{ext}.prev", ext)
        described_class.revert("17")
      end
    end
  end

  describe "#write_build_info" do
    it "records the installed version and marks it as in-place" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "build-info")
        stub_const("WalshadowInstall::BUILD_INFO", path)
        install.write_build_info
        info = File.read(path)
        expect(info).to include "WALSHADOW_VERSION=v1.2.3"
        expect(info).to include "WALSHADOW_INSTALLED_IN_PLACE=1"
        expect(info).to include "PG_EXT_VERSIONS=17"
        expect(File.stat(path).mode & 0o777).to eq 0o644
      end
    end

    it "keeps the build info it replaced, so a revert can restore it" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "build-info")
        File.write(path, "WALSHADOW_COMMIT=891e9c0\n")
        stub_const("WalshadowInstall::BUILD_INFO", path)
        expect(install).to receive(:_run_command).with("cp", "-a", path, "#{path}.prev") { FileUtils.cp(path, "#{path}.prev") }
        install.write_build_info
        expect(File.read("#{path}.prev")).to eq "WALSHADOW_COMMIT=891e9c0\n"
        expect(File.read(path)).to include "WALSHADOW_VERSION=v1.2.3"
      end
    end
  end

  describe "#run" do
    it "fetches, verifies and installs both artifacts, then records the build info" do
      Dir.mktmpdir do |dir|
        bin = File.join(dir, "walshadow-stream")
        lib = File.join(dir, "lib")
        FileUtils.mkdir_p(lib)
        FileUtils.touch(bin)
        stub_const("WalshadowInstall::BIN", bin)
        stub_const("WalshadowInstall::BUILD_INFO", File.join(dir, "build-info"))

        expect(install).to receive(:curl_file).with("https://rel.example/v1.2.3/#{bin_archive}", /#{Regexp.escape(bin_archive)}\z/).and_return("archive-digest")
        expect(install).to receive(:curl_file).with("https://rel.example/v1.2.3/#{module_archive}", /#{Regexp.escape(module_archive)}\z/).and_return("module-digest")
        expect(install).to receive(:_run_command).with("tar", "-xzf", /#{Regexp.escape(bin_archive)}\z/, "-C", instance_of(String), "--strip-components", "1", "--wildcards", "*/walshadow-stream")
        expect(install).to receive(:_run_command).with("tar", "-xzf", /#{Regexp.escape(module_archive)}\z/, "-C", instance_of(String), "--strip-components", "1", "--wildcards", "*/walshadow.so")
        expect(described_class).to receive(:_run_command).with("/usr/lib/postgresql/17/bin/pg_config", "--pkglibdir").and_return("#{lib}\n")
        expect(install).to receive(:_run_command).with("cp", "-a", bin, "#{bin}.prev")
        expect(install).to receive(:_run_command).with("install", "-m", "755", %r{/walshadow-release.*/walshadow-stream\z}, bin)
        expect(install).to receive(:_run_command).with("install", "-m", "644", /walshadow\.so\z/, "#{lib}/walshadow.so")

        install.run

        expect(File.read(File.join(dir, "build-info"))).to include "WALSHADOW_VERSION=v1.2.3"
      end
    end
  end
end
