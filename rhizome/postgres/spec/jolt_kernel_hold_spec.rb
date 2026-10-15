# frozen_string_literal: true

require_relative "../lib/jolt_kernel_hold"

RSpec.describe JoltKernelHold do
  let(:jolt_module) { "/usr/local/lib/jolt/dm-jolt-n32.ko" }
  let(:dpkg_args) { ["dpkg-query", "-W", "-f", '${db:Status-Abbrev} ${Package}\n', "linux-*"] }
  let(:installed) {
    <<~DPKG
      ii  linux-base
      ii  linux-firmware
      hi  linux-generic
      ii  linux-headers-7.0.0-9-generic
      ii  linux-image-7.0.0-9-generic
      ii  linux-image-7.0.0-42-generic
      rc  linux-image-7.0.0-8-generic
      ii  linux-modules-7.0.0-42-generic
      ii  linux-tools-common
    DPKG
  }
  let(:held) {
    %w[linux-generic linux-headers-7.0.0-9-generic linux-image-7.0.0-9-generic
      linux-image-7.0.0-42-generic linux-modules-7.0.0-42-generic linux-tools-common]
  }

  def expect_hold(vermagic)
    expect(described_class).to receive(:_run_command).with(*dpkg_args).and_return(installed)
    expect(described_class).to receive(:_run_command).with("sudo", "apt-mark", "hold", *held)
    expect(described_class).to receive(:_run_command).with("modinfo", "-F", "vermagic", jolt_module).and_return("#{vermagic} SMP preempt mod_unload modversions\n")
  end

  it "holds installed kernel packages when the module matches the newest and running kernels" do
    expect_hold("7.0.0-42-generic")
    expect(described_class).to receive(:_run_command).with("uname", "-r").and_return("7.0.0-42-generic\n")
    described_class.apply(jolt_module)
  end

  it "refuses when the running kernel is not the module's" do
    expect_hold("7.0.0-42-generic")
    expect(described_class).to receive(:_run_command).with("uname", "-r").and_return("7.0.0-9-generic\n")
    expect { described_class.apply(jolt_module) }.to raise_error(RuntimeError, "dm-jolt is built for kernel 7.0.0-42-generic, but 7.0.0-9-generic is running")
  end

  it "finds the kernels it already held when setup runs again" do
    expect(described_class).to receive(:_run_command).with(*dpkg_args).and_return(installed.gsub(/^ii/, "hi"))
    expect(described_class).to receive(:_run_command).with("sudo", "apt-mark", "hold", *held)
    expect(described_class).to receive(:_run_command).with("modinfo", "-F", "vermagic", jolt_module).and_return("7.0.0-42-generic SMP\n")
    expect(described_class).to receive(:_run_command).with("uname", "-r").and_return("7.0.0-42-generic\n")
    described_class.apply(jolt_module)
  end

  it "counts an unsigned image as a kernel that would boot next" do
    expect(described_class).to receive(:_run_command).with(*dpkg_args).and_return("ii  linux-image-7.0.0-9-generic\nii  linux-image-unsigned-7.0.0-42-generic\n")
    expect(described_class).to receive(:_run_command).with("sudo", "apt-mark", "hold", "linux-image-7.0.0-9-generic", "linux-image-unsigned-7.0.0-42-generic")
    expect(described_class).to receive(:_run_command).with("modinfo", "-F", "vermagic", jolt_module).and_return("7.0.0-9-generic SMP\n")
    expect { described_class.apply(jolt_module) }.to raise_error(RuntimeError, "dm-jolt is built for kernel 7.0.0-9-generic, but 7.0.0-42-generic would boot next")
  end

  it "refuses when a newer kernel than the module's would boot next" do
    expect_hold("7.0.0-9-generic")
    expect { described_class.apply(jolt_module) }.to raise_error(RuntimeError, "dm-jolt is built for kernel 7.0.0-9-generic, but 7.0.0-42-generic would boot next")
  end
end
