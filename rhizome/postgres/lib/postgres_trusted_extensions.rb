# frozen_string_literal: true

require_relative "../../common/lib/util"

# Superuser-only extensions a non-superuser with CREATE on a database may
# install once the extension is preloaded. The flag is never reverted: these
# extensions are unusable unless they are in shared_preload_libraries.
class PostgresTrustedExtensions
  ALLOWLIST = %w[pg_cron pg_stat_statements pgaudit timescaledb].freeze

  ACTIVE_TRUSTED = /\A\s*trusted\s*=/
  COMMENTED_TRUSTED = /\A\s*#\s*trusted\s*=/

  def self.apply(extension_dir, configure_hash)
    # conf.d/099-user.conf is read after 001-service.conf, so a customer value wins.
    preload = configure_hash["user_config"]["shared_preload_libraries"] || configure_hash["configs"]["shared_preload_libraries"]
    (ALLOWLIST & preloaded_libraries(preload)).each do |name|
      control_files(extension_dir, name).each do |path|
        content = File.read(path)
        updated = mark_trusted(content)
        safe_write_to_file(path, updated, perm: 0o644) unless updated == content
      end
    end
  end

  def self.preloaded_libraries(value)
    value.to_s.delete("'\"").split(",").map { File.basename(_1.strip, ".so") }
  end

  # A version-specific control file overrides the primary one only for the
  # keys it sets, so it needs the flag only when it sets trusted or superuser.
  def self.control_files(extension_dir, name)
    primary = File.join(extension_dir, "#{name}.control")
    secondary = Dir.glob(File.join(extension_dir, "#{name}--*.control")).sort.select { File.read(_1).match?(/^\s*(trusted|superuser)\s*=/) }
    (File.exist?(primary) ? [primary] : []) + secondary
  end

  def self.mark_trusted(content)
    lines = content.lines
    index = lines.index { ACTIVE_TRUSTED.match?(_1) } || lines.index { COMMENTED_TRUSTED.match?(_1) }
    if index
      lines[index] = "trusted = true\n"
      lines = lines.reject.with_index { |line, i| i != index && ACTIVE_TRUSTED.match?(line) }
    else
      lines[-1] += "\n" unless lines.empty? || lines.last.end_with?("\n")
      lines << "trusted = true\n"
    end
    lines.join
  end
end
