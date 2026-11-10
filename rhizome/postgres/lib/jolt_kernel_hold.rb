# frozen_string_literal: true

require_relative "../../common/lib/util"

# dm-jolt requires a matching kernel to replay its cache after reboot.
# Hold installed kernel packages to prevent an incompatible boot.
module JoltKernelHold
  KERNEL_PACKAGE = /\Alinux-(image|headers|modules|tools|generic|virtual|aws|gcp|kvm|cloud-tools)(-|\z)/

  def self.apply(jolt_module)
    packages = r("dpkg-query", "-W", "-f", '${db:Status-Abbrev} ${Package}\n', "linux-*").lines.filter_map { |line|
      status, name = line.split
      # The second character is 'i' for installed packages, including held ones.
      name if status[1] == "i" && KERNEL_PACKAGE.match?(name)
    }
    r "sudo", "apt-mark", "hold", *packages

    # An upgrade before the hold may already have installed a newer kernel.
    newest = packages.filter_map { |name| name[/\Alinux-image-(?:unsigned-)?(\d.*)\z/, 1] }.max_by { |version| version.scan(/\d+/).map(&:to_i) }
    built_for = r("modinfo", "-F", "vermagic", jolt_module).split.first
    fail "dm-jolt is built for kernel #{built_for}, but #{newest} would boot next" unless newest == built_for
    running = r("uname", "-r").strip
    fail "dm-jolt is built for kernel #{built_for}, but #{running} is running" unless running == built_for
  end
end
