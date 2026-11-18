# frozen_string_literal: true

# A guest whose data volume is network-backed fronts it with a local-NVMe
# bcache and puts WAL on its own filesystem at /wal. Cluster creation and
# backup restore both have to place pg_wal there, and leave the
# single-filesystem layout alone when /wal is not mounted.
class PostgresSetup
  module PrependMethods
    def setup_data_directory
      super
      return unless wal_mounted?
      r "rm", "-rf", "/wal/#{@version}"
      r "install", "-d", "-o", "postgres", "/wal/#{@version}"
    end

    def create_cluster
      return super unless wal_mounted?
      # --waldir is an initdb option and must follow the -- separator.
      waldir = "--waldir=/wal/#{@version}/pg_wal"
      if @version.to_i >= 17
        r "pg_createcluster", @version.to_s, "main", "--port=5432", "--", "--locale-provider=builtin", "--builtin-locale=C.UTF-8", waldir
      else
        r "pg_createcluster", @version.to_s, "main", "--port=5432", "--locale=C.UTF8", "--", waldir
      end
    end

    # A restore brings pg_wal as a directory from a single-filesystem backup,
    # and none from one whose WAL lived on /wal. With /wal mounted, PostgreSQL
    # needs a symlink to it there.
    def after_backup_fetch
      super
      pg_wal = "/dat/#{@version}/data/pg_wal"
      unless wal_mounted?
        # Without /wal, PostgreSQL needs pg_wal in the data directory.
        if !File.exist?(pg_wal) && !File.symlink?(pg_wal)
          r "sudo", "-u", "postgres", "install", "-d", "-m", "0700", pg_wal
        elsif !File.directory?(pg_wal)
          fail "#{pg_wal} is not a directory"
        end
        return
      end

      if File.directory?(pg_wal) && !File.symlink?(pg_wal)
        r "sudo", "-u", "postgres", "mv", pg_wal, "/wal/#{@version}/pg_wal"
      else
        r "sudo", "-u", "postgres", "rm", "-f", pg_wal
        r "sudo", "-u", "postgres", "install", "-d", "/wal/#{@version}/pg_wal"
      end
      r "sudo", "-u", "postgres", "ln", "-s", "/wal/#{@version}/pg_wal", pg_wal
    end

    def wal_mounted?
      File.foreach("/proc/mounts").any? { |line| line.split[1] == "/wal" }
    rescue Errno::ENOENT
      false
    end
  end

  prepend PrependMethods
end

require_relative "vercel_config"
