# frozen_string_literal: true

require_relative "../../common/lib/util"

# Marks preloaded superuser-only extensions as trusted, so any user with
# CREATE on a database can install them. The flag is never removed, since
# these extensions only work when preloaded.
class PostgresTrustedExtensions
  ALLOWLIST = %w[pg_cron pg_stat_statements pgaudit timescaledb].freeze

  ACTIVE_TRUSTED = /\A\s*trusted\s*=/
  COMMENTED_TRUSTED = /\A\s*#\s*trusted\s*=/

  def self.apply(extension_dir, configure_hash)
    # conf.d/099-user.conf is read after 001-service.conf, so a customer value wins.
    preload = configure_hash["user_config"]["shared_preload_libraries"] || configure_hash["configs"]["shared_preload_libraries"]
    (ALLOWLIST & library_file_names(preload)).each do |name|
      control_file_paths(extension_dir, name).each do |path|
        content = File.read(path)
        updated = mark_trusted(content)
        safe_write_to_file(path, updated, perm: 0o644) unless updated == content
      end
    end
  end

  def self.library_file_names(shared_preload_libraries)
    shared_preload_libraries.to_s.delete("'\"").split(",").map { File.basename(_1.strip, ".so") }
  end

  # Control files whose trusted flag applies to the extension: the primary
  # one, plus any version-specific one that sets trusted or superuser.
  def self.control_file_paths(extension_dir, extension_name)
    primary = File.join(extension_dir, "#{extension_name}.control")
    versioned = Dir.glob(File.join(extension_dir, "#{extension_name}--*.control")).sort.select { File.read(_1).match?(/^\s*(trusted|superuser)\s*=/) }
    (File.exist?(primary) ? [primary] : []) + versioned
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
